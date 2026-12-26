import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';
import '../camera/camera_quality.dart';
import '../models/vault_item.dart';
import '../recorder/overwrite.dart';
import '../recorder/vault_recorder.dart';
import '../services/export_pin.dart';
import '../services/export_store.dart';
import '../services/vault_service.dart';
import '../sync/sealed_mode.dart';
import '../vault/vault_container.dart';
import '../vault/vault_index.dart' show IndexEntry;
import '../viewers/file_kind.dart';
import '../viewers/vault_media_server.dart';
import '../viewers/video_sound.dart';

/// Thrown when a file is too large to decrypt into memory for preview.
class PreviewTooLargeException implements Exception {
  final int bytes;
  PreviewTooLargeException(this.bytes);
}

/// Recordings that wait for room in the vault: how many, and their size.
class WaitingForRoom {
  final int count;
  final int bytes;

  /// The phone's storage is what they (or one of them) lack: more storage
  /// pieces would not help.
  final bool forPhone;
  const WaitingForRoom(this.count, this.bytes, {this.forPhone = false});
  static const none = WaitingForRoom(0, 0);
}

/// How an export of several items is getting on.
class ExportProgress {
  /// Which of them it is at: 1 for the first.
  final int number;
  final int of;
  final VaultItem item;

  /// How much of all of it has been written (0..1).
  final double done;

  /// This one is written, and being read back.
  final bool checking;
  const ExportProgress({required this.number, required this.of, required this.item, required this.done, required this.checking});
}

/// What became of one item of an export of several.
class ExportResult {
  final VaultItem item;

  /// Null: exported, and the copy is the same.
  final Object? error;

  /// The copy failed and could not be deleted: it is still listed.
  final bool left;
  const ExportResult(this.item, {this.error, this.left = false});

  bool get ok => error == null;
}

/// Passes a copy on and says how much of it has been written.
class _Counted implements ExportSink {
  final ExportSink _to;
  final void Function(int written) _report;
  int _written = 0;
  _Counted(this._to, this._report);

  @override
  Future<void> open() => _to.open();
  @override
  Future<void> write(Uint8List bytes) async {
    final n = bytes.length; // the sink may wipe them
    await _to.write(bytes);
    _report(_written += n);
  }

  @override
  Future<void> close() => _to.close();
  @override
  Future<void> discard() => _to.discard();
}

/// Reactive view over the unlocked vault session.
class VaultProvider extends ChangeNotifier {
  final VaultService _vault;
  final Uuid _uuid;
  StreamSubscription<void>? _lockedSub;
  StreamSubscription<int>? _commitSub;
  bool _disposed = false;

  /// Files above this are exported rather than decrypted into RAM.
  static const int maxPreviewBytes = 64 * 1024 * 1024;

  List<VaultItem> _allItems = [];
  List<VaultItem> get allItems => _allItems;

  bool _isLoading = false;
  bool get isLoading => _isLoading;

  /// Progress of the current import (0..1), or null when idle.
  double? _importProgress;
  double? get importProgress => _importProgress;

  String _searchQuery = '';
  String get searchQuery => _searchQuery;

  ItemKind? _selectedCategory;
  ItemKind? get selectedCategory => _selectedCategory;

  /// The backup, for what is overwritten when everything is full.
  final BackupOfItems? _backupOfItems;

  VaultProvider({required VaultService vaultService, Uuid? uuid, BackupOfItems? backupOfItems})
    : _vault = vaultService,
      _backupOfItems = backupOfItems,
      _uuid = uuid ?? const Uuid() {
    _lockedSub = _vault.onLocked.listen((_) => clearVaultSession());
    // Sealed mode: a backup in the background seals items away (see
    // VaultSync._releaseSealed); the list must stop showing them then.
    _commitSub = _vault.commits.listen((_) {
      _refreshIfSealedChanged();
      roomMade();
    });
  }

  void _refreshIfSealedChanged() {
    final s = _vault.session;
    if (_disposed || s == null || !s.isOpen) return;
    final sealed = SealedSettings.sealedItems(s);
    if (sealed.isEmpty && _sealedCount == 0) return;
    final n = s.entries.where((e) => e.isReleased && sealed.contains(e.item.id)).length;
    if (n != _sealedCount) _refreshFromSession();
  }

  VaultSession get _session {
    final s = _vault.session;
    if (s == null) throw StateError(Tx.vaultIsLocked);
    return s;
  }

  // ─── Filtered Getters ───────────────────────────────────

  List<VaultItem> get filteredItems {
    var list = _allItems;
    if (_selectedCategory != null) {
      list = list.where((item) => item.category == _selectedCategory).toList();
    }
    if (_searchQuery.trim().isNotEmpty) {
      final q = _searchQuery.toLowerCase();
      list = list.where((item) {
        final matchTitle = item.title.toLowerCase().contains(q);
        final matchContent = item.content?.toLowerCase().contains(q) ?? false;
        final matchTags = item.tags.any((t) => t.toLowerCase().contains(q));
        return matchTitle || matchContent || matchTags;
      }).toList();
    }
    return list;
  }

  List<VaultItem> get documents =>
      _allItems.where((i) => i.category == ItemKind.document).toList();

  List<VaultItem> get media => _allItems
      .where(
        (i) =>
            i.category == ItemKind.image ||
            i.category == ItemKind.video,
      )
      .toList();

  List<VaultItem> get notes =>
      _allItems.where((i) => i.category == ItemKind.note).toList();

  List<VaultItem> get keySecrets =>
      _allItems.where((i) => i.category == ItemKind.keySecret).toList();

  // ─── Session ────────────────────────────────────────────

  Future<void> loadVault() async {
    _refreshFromSession();
    if (_vault.session case final s?) _showReplaced(s);
    // The recorder is taken over (or switched off) first; then recordings
    // made while the vault was locked move in.
    unawaited(claimRecorder().then((_) => importRecordings()).catchError((Object _) => 0));
  }

  /// Called at every unlock: **the hidden recorder belongs to the vault
  /// that was open last.**
  ///
  /// Armed (or recording) for another vault, it is switched off, so that
  /// once a vault has been opened nothing is left running for a different
  /// one. A vault that wants it armed arms it again here, by itself.
  ///
  /// Recordings waiting for another vault are left where they are: they
  /// can't be read here, and deleting them would destroy what someone
  /// recorded. (Until Stage 4d a duress PIN opened a decoy, which shredded
  /// the destroyed vault's recordings here; it now erases everything.)
  Future<void> claimRecorder() async {
    final session = _vault.session;
    if (session == null || !VaultRecorder.isAvailable) return;
    try {
      final st = await VaultRecorder.status();
      final mine = await RecordingKeys.id(session);
      final armedHere = st.armed && mine != null && st.armedKey == mine;
      if (st.recording && (mine == null || st.recordingKey != mine)) await VaultRecorder.stop();
      if (st.armed && !armedHere) await VaultRecorder.disarm();
      if (!session.isOpen) return;
      if (armedHere && !RecordingKeys.wantsArmed(session)) {
        // Armed by a version that didn't keep note of it.
        await session.putExtra(RecordingKeys.armedKey, true);
      } else if (!armedHere && RecordingKeys.wantsArmed(session)) {
        await VaultRecorder.arm(
          await RecordingKeys.publicKey(session),
          vibrate: RecordingKeys.vibrate(session),
          trigger: TriggerSettings.of(session),
          quality: CameraQuality.of(session),
        );
      }
    } catch (e) {
      debugPrint('recorder not claimed: $e');
    }
  }

  Future<int>? _importing;
  VaultSession? _importingFor;
  bool _importingAll = false;

  /// This vault's recordings that wait, encrypted, because it had no room
  /// for them when it last looked. They move in when it has ([roomMade]),
  /// or at the next unlock.
  final ValueNotifier<WaitingForRoom> waitingForRoom = ValueNotifier(WaitingForRoom.none);
  Map<String, int> _waiting = const {};

  /// Those of them that would fit if the phone had more storage free.
  final Set<String> _forPhone = {};

  /// Every staged file seen since the vault was opened: whether the open
  /// vault recorded it. One that arrived while it was locked still did so
  /// when it moves in later, for want of room now.
  Map<String, bool> _startedHere = {};
  VaultSession? _startedHereFor;
  bool _roomAsked = false;

  Map<String, bool> _startedHereIn(VaultSession session) {
    if (!identical(_startedHereFor, session)) {
      _startedHereFor = session;
      _startedHere = {};
    }
    return _startedHere;
  }

  void _setWaiting(Map<String, int> waiting) {
    _waiting = waiting;
    _forPhone.retainWhere(waiting.containsKey);
    waitingForRoom.value =
        WaitingForRoom(waiting.length, waiting.values.fold(0, (a, b) => a + b), forPhone: _forPhone.isNotEmpty);
  }

  /// How many of the staged files [ids] wait for room in the open vault.
  int waitingOf(Iterable<String> ids) => ids.where(_waiting.containsKey).length;

  /// What the open vault can still take, and the phone's free storage (null:
  /// not known); null if no vault is open.
  Future<({VaultRoom room, int? phoneFree})?> roomNow() async {
    final session = _vault.session;
    if (session == null) return null;
    return (room: await session.room(), phoneFree: await phoneFree());
  }

  /// The phone's free storage, in bytes (null: not known).
  Future<int?> phoneFree() async => _vault.crypto.phoneFree?.call();

  /// Whether a photo of up to [bytes] can be kept, looked at before it is
  /// taken: by the phone, where it can wait in any case, or else by the
  /// vault, in the room it has. The phone is asked first, as that takes no
  /// time. If it can't be told, the photo is taken.
  ///
  /// [overwriting]: older recordings may give way to it.
  Future<bool> hasRoomForPhoto(int bytes, {Overwriting? overwriting}) async {
    try {
      final free = await phoneFree();
      if (free == null || free >= bytes) return true;
      final now = await roomNow();
      if (now == null || now.room.fits(bytes, now.phoneFree)) return true;
      return overwriting != null && await mayReplace(overwriting, bytes);
    } catch (e) {
      debugPrint('room for a photo not known: $e');
      return true;
    }
  }

  // ─── When everything is full ─────────────────────────────────────

  /// What gave way to new recordings and hasn't been looked at yet.
  final ValueNotifier<List<Replaced>> replaced = ValueNotifier(const []);

  /// What waits is being moved in by [moveInReplacing] just now.
  bool _replacing = false;

  void _showReplaced(VaultSession s) {
    if (s.isOpen && identical(_vault.session, s)) replaced.value = Overwrite.log(s);
  }

  /// [shown] have been looked at.
  Future<void> replacedSeen(List<Replaced> shown) async {
    final s = _vault.session;
    if (s == null) return;
    await Overwrite.seen(s, shown);
    _showReplaced(s);
  }

  /// Whether the open vault is set to replacing, and has enough that may
  /// give way to [bytes].
  Future<bool> mayReplace(Overwriting o, int bytes) async {
    final s = _vault.session;
    if (s == null || !Overwrite.isOn(s)) return false;
    return await Overwrite.wouldGo(s, bytes, o, backup: _backupOfItems) != null;
  }

  /// Moves the files [o] names into the open vault, the smallest first;
  /// where one finds no room, the oldest recordings give way to it. Used
  /// only once the phone is full as well, so the vault doesn't grow by it.
  /// [one]: only the smallest, which gives the phone room soonest; while a
  /// video runs that needs it. How many moved in, and whether one of them
  /// didn't as there is nothing left that may go.
  Future<({int moved, bool stuck})> moveInReplacing(Overwriting o, {bool one = false}) async {
    final s = _vault.session;
    if (s == null || !Overwrite.isOn(s)) return (moved: 0, stuck: true);
    final now = Overwriting(o.since, only: o.only)..ids.addAll(o.ids);
    if (one) {
      final there = [for (final p in await VaultRecorder.pending()) if (o.ids.contains(p.id)) p]..sort((a, b) => a.size.compareTo(b.size));
      now.ids.retainAll({if (there.isNotEmpty) there.first.id});
    }
    final moved = await _import(startedHere: true, overwriting: now);
    return (moved: moved, stuck: s.isOpen && waitingOf(now.ids) > 0);
  }

  /// What would go if everything that waits moved in now, the first to go
  /// first; null: there isn't enough that may, the vault isn't set to it, or
  /// the phone isn't full, so that storage can be added instead. Of what came
  /// in while the vault was locked its owner is asked.
  Future<List<WouldGo>?> wouldGoForWaiting() async {
    final s = _vault.session;
    if (s == null || !Overwrite.isOn(s) || !await _phoneFullForWaiting()) return null;
    final went = await Overwrite.wouldGo(s, _waitingBytes, Overwriting(await _firstWaiting()), backup: _backupOfItems);
    if (went == null || went.isEmpty) return null;
    return [for (final x in went) (item: x.entry.item, stays: x.backup == Elsewhere.had)];
  }

  int get _waitingBytes => _waiting.values.fold(0, (a, b) => a + b);
  Future<bool> _phoneFullForWaiting() async => _waiting.isNotEmpty && Overwrite.phoneFull(await phoneFree(), _waitingBytes);

  /// Its owner was shown [items], from [wouldGoForWaiting], and has said yes:
  /// these may go, as was said there, and no others. If they turn out not to
  /// be enough (one is a favourite now, or the backup hasn't got it after
  /// all), what still waits is asked about once more. If the phone has
  /// storage again, none goes.
  Future<void> replaceForWaiting(List<WouldGo> items) async {
    if (!await _phoneFullForWaiting()) return roomMade();
    await moveInReplacing(
        Overwriting(await _firstWaiting(), only: {for (final x in items) x.item.id: x.stays})..ids.addAll(_waiting.keys));
  }

  /// When the first of what waits was finished: nothing newer gives way.
  Future<DateTime> _firstWaiting() async {
    var first = DateTime.now();
    for (final p in await VaultRecorder.pending()) {
      if (_waiting.containsKey(p.id) && p.modified.isBefore(first)) first = p.modified;
    }
    return first;
  }

  /// The vault may have more room now: what waits for it tries again. By
  /// itself after every change in the vault (something was deleted, or is
  /// now only in the backup); called when storage was added.
  void roomMade() {
    if (_replacing || _roomAsked || (_waiting.isEmpty && _importing == null)) return;
    _roomAsked = true;
    unawaited(_import(onlyWaiting: true).catchError((Object _) => 0));
  }

  /// Moves finished recordings that belong to the open vault into it: each
  /// is decrypted in memory with the vault's private key, stored as a vault
  /// file, and its encrypted staging copy is shredded. Recordings belonging
  /// to the other vault are left alone. Returns how many moved in.
  ///
  /// [startedHere]: the open vault started the capture itself just now (its
  /// own recorder or camera screen). Anything else arrived while the vault
  /// was locked, and says so in its name: the staging area takes files
  /// sealed to a public key, so while locked it is the phone, not the vault,
  /// that vouches for what lands there.
  Future<int> importRecordings({bool startedHere = false}) => _import(startedHere: startedHere);

  Future<int> _import({bool startedHere = false, bool onlyWaiting = false, Overwriting? overwriting}) async {
    final session = _vault.session;
    // One run at a time. (A run for another, now locked vault doesn't count
    // for this one.) What was just recorded, or room just made, may be
    // newer than what the present run has looked at: another one follows.
    while (_importing != null && identical(_importingFor, session)) {
      if (!startedHere && !onlyWaiting && _importingAll) return _importing!;
      try {
        await _importing;
      } catch (_) {}
      if (!identical(_vault.session, session)) {
        if (onlyWaiting) _roomAsked = false;
        return 0;
      }
    }
    if (onlyWaiting) _roomAsked = false;
    _importingFor = session;
    _importingAll = !onlyWaiting && overwriting == null;
    _replacing = overwriting != null;
    final run = _importRecordings(session, startedHere, overwriting?.ids.toSet() ?? (onlyWaiting ? _waiting.keys.toSet() : null), overwriting);
    _importing = run;
    return run.whenComplete(() {
      if (overwriting != null) _replacing = false;
      if (identical(_importing, run)) {
        _importing = null;
        _importingFor = null;
      }
    });
  }

  /// How much is missing of the sound recordings that came in last, and that
  /// the open vault made itself.
  Duration soundMissing = Duration.zero;

  /// In the name of what came in while the vault was locked, if sound is
  /// missing. Of what it records while open, that is said at its end.
  static String _silent(Duration missing, bool startedHere) {
    final s = startedHere ? null : secondsMissing(missing);
    return s == null ? '' : ' (${Tx.xOfSoundMissing(s)})';
  }

  /// In the name of everything that came in while the vault was locked.
  static const String whileLocked = ' (while locked)';
  static const String whileLockedTag = 'while-locked';

  /// [only]: look at these files, and no others. [overwriting]: what is in
  /// the vault may give way to them.
  Future<int> _importRecordings(VaultSession? session, bool startedNow, Set<String>? only, Overwriting? overwriting) async {
    if (session == null || !VaultRecorder.isAvailable || (only != null && only.isEmpty)) return 0;
    final keys = RecordingKeys.all(session);
    if (keys.isEmpty) return 0; // this vault has never recorded
    var moved = 0;
    soundMissing = Duration.zero;
    final seen = _startedHereIn(session);
    final waitedBefore = _waiting.keys.toSet();
    final waiting = <String, int>{};
    final waitingKeys = <String>{};
    try {
      final list = await VaultRecorder.pending();
      // The phone is full: what is soonest done gives it room soonest.
      if (overwriting != null) list.sort((a, b) => a.size.compareTo(b.size));
      for (final p in list) {
        if (!session.isOpen) break;
        if (only != null && !only.contains(p.id)) continue;
        final startedHere = seen.putIfAbsent(p.id, () => startedNow);
        final mark = startedHere ? '' : whileLocked;
        // The pairs it may still need, if it stays where it is.
        var needs = const <RecordingKeyPair>[];
        // Opening a video reads all of it, gigabytes: not if it can't fit.
        // (In the vault it may be a little smaller than it is here.) Nothing
        // goes for it yet.
        Future<bool> fits() async {
          final room = await session.room(), atLeast = max(0, p.size - p.size ~/ 16 - (1 << 20));
          if (overwriting != null && await Overwrite.wouldGo(session, atLeast, overwriting, backup: _backupOfItems) != null) return true;
          if (room.fits(atLeast, await phoneFree())) return true;
          if (room.fits(atLeast, null)) _forPhone.add(p.id);
          return false;
        }

        // [put] stores it, in [bytes]: it has been opened and is this
        // vault's, so only now may something go for it. (If not enough may,
        // [put] finds no room, and it waits.)
        Future<void> store(int bytes, Future<void> Function() put) => _vault.whileBusy(() => overwriting == null
            ? put()
            : Overwrite.inPlaceOfOlder(session, overwriting, backup: _backupOfItems, (makeRoom) async {
                await makeRoom(bytes);
                await put();
              }));

        _forPhone.remove(p.id);
        // One bad file must not hold up the rest.
        try {
          final tag = 'src:${p.id}';
          if (session.entries.any((e) => e.item.tags.contains(tag))) {
            // Moved in before, but the app stopped before the staging copy
            // was removed: don't import it twice.
            await VaultRecorder.discard(p.id);
            continue;
          }
          if (only != null && !await fits()) {
            waiting[p.id] = p.size;
            continue;
          }
          OpenedRecording? found;
          final mine = needs = await VaultRecorder.candidates(p.id, keys);
          for (final k in mine) {
            found = await VaultRecorder.open(p.id, k);
            if (found != null) {
              needs = [k];
              break;
            }
          }
          if (found == null) {
            needs = const [];
            continue; // another vault's
          }
          final r = found;
          if (r.video) {
            if (!await fits()) {
              waiting[p.id] = p.size;
              continue;
            }
            if (await _importVideo(session, p.id, mine, tag, startedHere, store)) moved++;
            needs = const [];
            continue;
          }
          if (r.empty) {
            await VaultRecorder.discard(p.id);
            needs = const [];
            continue;
          }
          if (r.photo) {
            // From the capture keys. Its own date is the moment it was taken.
            final name = 'Photo ${_stamp(r.startedAt)}$mark.jpg';
            await store(
              r.data.length,
              () => session.importBytes(
                r.data,
                VaultItem(
                  id: _uuid.v4(),
                  title: name,
                  category: ItemKind.image,
                  mimeType: 'image/jpeg',
                  fileSizeBytes: r.data.length,
                  createdAt: r.startedAt,
                  updatedAt: DateTime.now(),
                  tags: ['camera', tag, if (!startedHere) whileLockedTag],
                ),
              ),
            );
            await VaultRecorder.discard(p.id);
            needs = const [];
            moved++;
            continue;
          }
          if (startedHere) soundMissing += r.soundMissing;
          final title = 'Recording ${_stamp(r.startedAt)}${r.complete ? '' : ' (cut short)'}${_silent(r.soundMissing, startedHere)}$mark.${r.ext}';
          await store(
            r.data.length,
            () => session.importBytes(
              r.data,
              VaultItem(
                id: _uuid.v4(),
                title: title,
                category: ItemKind.document,
                mimeType: mimeForName(title),
                fileSizeBytes: r.data.length,
                createdAt: r.startedAt,
                updatedAt: DateTime.now(),
                tags: ['recording', tag, if (!startedHere) whileLockedTag],
              ),
            ),
          );
          await VaultRecorder.discard(p.id);
          needs = const [];
          moved++;
        } on NeedsMoreShellsException {
          waiting[p.id] = p.size;
        } catch (e) {
          if (phoneIsFull(e)) {
            waiting[p.id] = p.size;
            _forPhone.add(p.id);
          }
          debugPrint('recording ${p.id} not imported: $e');
        } finally {
          waitingKeys.addAll([for (final k in needs) base64.encode(k.pub)]);
        }
      }
      if (session.isOpen && identical(_vault.session, session)) {
        // A photo may have come to wait meanwhile: it stays on the list.
        _setWaiting({
          for (final e in _waiting.entries)
            if (!waitedBefore.contains(e.key) || (only != null && !only.contains(e.key))) e.key: e.value,
          ...waiting,
        });
      }
    } finally {
      for (final k in keys) {
        k.wipe();
      }
    }
    if (overwriting != null) _showReplaced(session);
    if ((moved > 0 || overwriting != null) && identical(_vault.session, session)) _refreshFromSession();
    if (session.isOpen && only == null) {
      try {
        await RecordingKeys.rotateIfDue(
          session,
          status: await VaultRecorder.status(),
          waiting: waitingKeys,
          rearm: (pub) => VaultRecorder.arm(
            pub,
            vibrate: RecordingKeys.vibrate(session),
            trigger: TriggerSettings.of(session),
            quality: CameraQuality.of(session),
          ),
        );
      } catch (e) {
        debugPrint('recording key not rotated: $e');
      }
    }
    return moved;
  }

  /// Keeps [q] for this vault's camera, and hands it to the capture keys if
  /// they are armed for this vault, so they use it at once.
  Future<void> setCameraQuality(CameraQuality q) async {
    final session = _vault.session;
    if (session == null) return;
    await q.save(session);
    if (!VaultRecorder.isAvailable || !RecordingKeys.wantsArmed(session)) return;
    final st = await VaultRecorder.status();
    if (!session.isOpen || !st.armed || st.armedKey != await RecordingKeys.id(session)) return;
    await VaultRecorder.arm(
      await RecordingKeys.publicKey(session),
      vibrate: RecordingKeys.vibrate(session),
      trigger: TriggerSettings.of(session),
      quality: q,
    );
  }

  /// Progress of a video moving into the vault (0..1), null when none is.
  final ValueNotifier<double?> videoProgress = ValueNotifier(null);

  /// Streams one staged camera video into the vault as an MP4, or a raw
  /// photo as a DNG: decrypted and packed on the fly, never whole in memory
  /// or on disk. [store]: see [_importRecordings].
  Future<bool> _importVideo(VaultSession session, String id, List<RecordingKeyPair> keys, String tag, bool startedHere,
      Future<void> Function(int bytes, Future<void> Function() put) store) async {
    StagedVideo? v;
    for (final k in keys) {
      v = await VaultRecorder.openVideo(id, k);
      if (v != null) break;
    }
    final video = v;
    if (video == null) return false;
    if (video.isEmpty) {
      await VaultRecorder.discard(id);
      return false;
    }
    try {
      final cut = video.complete ? '' : ' (cut short)';
      final part = video.part > 1 ? ' (part ${video.part})' : '';
      final mark = startedHere ? '' : whileLocked;
      final title = video.raw
          ? 'Photo ${_stamp(video.startedAt)}$mark.dng'
          : 'Video ${_stamp(video.startedAt)}$part$cut${_silent(video.soundMissing, startedHere)}$mark.mp4';
      videoProgress.value = 0;
      await store(
        video.length,
        () => session.importStream(
          video.length,
          VaultItem(
            id: _uuid.v4(),
            title: title,
            category: video.raw ? ItemKind.image : ItemKind.video,
            mimeType: video.raw ? 'image/x-adobe-dng' : 'video/mp4',
            fileSizeBytes: video.length,
            createdAt: video.startedAt,
            updatedAt: DateTime.now(),
            tags: ['camera', tag, if (!startedHere) whileLockedTag],
          ),
          video.read,
          onProgress: (f) => videoProgress.value = f,
        ),
      );
    } finally {
      videoProgress.value = null;
      await video.close();
    }
    await VaultRecorder.discard(id);
    return true;
  }

  /// Stores a photo from the in-vault camera, metadata and all. Null: the
  /// vault has no room for it, and it waits like a recording
  /// ([waitingForRoom]) rather than be lost. Throws if that isn't possible
  /// either: then it is lost ([hasRoomForPhoto] is asked before).
  ///
  /// [takenIn] and [key]: the vault that was open when it was taken, and its
  /// public recording key. If that one has locked since, the photo is kept
  /// encrypted to it, and moves in at its next unlock.
  ///
  /// [overwriting]: older recordings may give way to it, if the phone is
  /// full as well.
  Future<VaultItem?> importPhoto(Uint8List jpeg, {VaultSession? takenIn, Uint8List? key, Overwriting? overwriting}) async {
    final session = takenIn ?? _vault.session;
    if (session == null) return null;
    final now = DateTime.now();
    final item = VaultItem(
      id: _uuid.v4(),
      title: 'Photo ${_stamp(now)}.jpg',
      category: ItemKind.image,
      mimeType: 'image/jpeg',
      fileSizeBytes: jpeg.length,
      createdAt: now,
      updatedAt: now,
      tags: const ['camera'],
    );
    try {
      if (!session.isOpen) throw StateError('locked');
      await _vault.whileBusy(() async {
        Future<void> put() => session.importBytes(jpeg, item);
        if (overwriting == null || !Overwrite.isOn(session)) return put();
        await Overwrite.inPlaceOfOlder(session, overwriting, backup: _backupOfItems, (makeRoom) async {
          try {
            return await put();
          } catch (e) {
            if (!session.isOpen || (e is! NeedsMoreShellsException && !phoneIsFull(e))) rethrow;
            if (!Overwrite.phoneFull(await phoneFree(), jpeg.length)) rethrow;
            if (!await makeRoom(jpeg.length)) rethrow;
          }
          _showReplaced(session);
          await put();
        });
      });
    } catch (e) {
      if (!session.isOpen) {
        if (key == null) rethrow;
        await VaultRecorder.keepPhoto(key, jpeg, now);
        return null;
      }
      // The vault is full, or the phone has too little storage for the vault
      // to grow by a step. The photo alone may still fit there.
      if (e is! NeedsMoreShellsException && !phoneIsFull(e)) rethrow;
      final id = await VaultRecorder.keepPhoto(await RecordingKeys.publicKey(session), jpeg, now);
      if (identical(_vault.session, session)) {
        _startedHereIn(session)[id] = true;
        overwriting?.ids.add(id);
        if (phoneIsFull(e)) _forPhone.add(id);
        _setWaiting({..._waiting, id: jpeg.length});
      }
      return null;
    }
    if (identical(_vault.session, session)) _refreshFromSession();
    return item;
  }

  static String _stamp(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}.${two(t.minute)}.${two(t.second)}';
  }

  /// What is listed in the open vault, with the bytes each takes on the
  /// phone (of one whose full size is in the backup, its small copy), the
  /// largest first.
  List<({String id, String title, int bytes, bool released})> largestFirst() {
    final s = _vault.session;
    if (s == null) return const [];
    return [
      for (final i in _allItems)
        if (s.entryById(i.id) case final e?) (id: i.id, title: i.title, bytes: e.byteLength, released: e.isReleased),
    ]..sort((a, b) => b.bytes.compareTo(a.bytes));
  }

  /// Whether [item]'s full size is only in the backup (a small copy is
  /// what the phone has).
  bool isReleased(VaultItem item) => _vault.session?.entryById(item.id)?.isReleased ?? false;

  /// Whether nothing of [item] is on the phone that could be shown or played.
  bool nothingHere(VaultItem item) {
    final r = _vault.session?.entryById(item.id)?.released;
    return r != null && r.previewKey == null;
  }

  /// Of an item that is only in the backup because it gave way to new
  /// recordings: what is known of it there.
  There? gaveWay(VaultItem item) => switch (_vault.session) { final s? => Overwrite.there(s, item.id), _ => null };

  /// After something changed the vault outside this provider (a fetch).
  void refresh() => _refreshFromSession();

  /// Sealed mode: items released while sealed. They are not listed (the
  /// phone holds nothing of them to show); only their number is.
  int _sealedCount = 0;
  int get sealedCount => _sealedCount;

  void _refreshFromSession() {
    final s = _vault.session;
    final sealed = s == null ? const <String>{} : SealedSettings.sealedItems(s);
    final all = s == null ? const <IndexEntry>[] : s.entries;
    _allItems = [for (final e in all) if (!(e.isReleased && sealed.contains(e.item.id))) e.item];
    _sealedCount = all.length - _allItems.length;
    _allItems.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    notifyListeners();
  }

  void clearVaultSession() {
    _allItems = [];
    _sealedCount = 0;
    _searchQuery = '';
    _selectedCategory = null;
    _isLoading = false;
    _importProgress = null;
    _startedHereFor = null;
    _startedHere = {};
    _setWaiting(const {});
    replaced.value = const [];
    notifyListeners();
  }

  // ─── Files ──────────────────────────────────────────────

  /// Streams the file into the vault. If [deleteOriginal] is set, the
  /// plaintext original is removed only after the vault has committed it.
  Future<VaultItem> importFile({
    required File sourceFile,
    required String title,
    required ItemKind category,
    required String mimeType,
    bool deleteOriginal = false,
    List<String> tags = const [],
  }) async {
    final now = DateTime.now();
    final meta = VaultItem(
      id: _uuid.v4(),
      title: title,
      category: category,
      mimeType: mimeType,
      fileSizeBytes: 0,
      createdAt: now,
      updatedAt: now,
      tags: tags,
    );
    _importProgress = 0;
    notifyListeners();
    try {
      final session = _session;
      final entry = await _vault.whileBusy(
        () => session.importFile(
          sourceFile,
          meta,
          onProgress: (p) {
            _importProgress = p;
            notifyListeners();
          },
        ),
      );
      if (deleteOriginal) {
        try {
          await sourceFile.delete();
        } catch (_) {}
      }
      _refreshFromSession();
      return entry.item;
    } finally {
      _importProgress = null;
      notifyListeners();
    }
  }

  /// Decrypts a file into memory for in-app viewing. Throws
  /// [PreviewTooLargeException] for big files (export those instead), and
  /// `TamperedDataException` if the ciphertext was modified.
  Future<Uint8List?> readDecryptedBytes(VaultItem item) async {
    final entry = _session.entryById(item.id);
    if (entry == null) return null;
    if (entry.isReleased) {
      // Only the kept copy is on the phone: that is what is shown.
      if (entry.released!.previewKey == null) return null;
      final out = BytesBuilder(copy: false);
      await for (final part in _session.readPreview(entry)) {
        out.add(part);
      }
      return out.takeBytes();
    }
    if (entry.fileKey == null) return null;
    if (entry.byteLength > maxPreviewBytes) {
      throw PreviewTooLargeException(entry.byteLength);
    }
    return _session.readAll(entry);
  }

  /// Starts a private loopback stream of [item] for the media player (see
  /// [VaultMediaServer]). Unlike [readDecryptedBytes] there is no size limit:
  /// only the chunks the player asks for are decrypted, as it asks.
  Future<VaultMediaServer?> openMediaStream(
    VaultItem item, {
    void Function(Object error)? onReadError,
    void Function(int bytes)? onServed,
  }) async {
    final session = _session;
    final entry = session.entryById(item.id);
    if (entry == null) return null;
    final rl = entry.released;
    if (rl != null) {
      // Only the kept copy is on the phone: it plays in its place.
      if (rl.previewKey == null) return null;
      return VaultMediaServer.start(
        length: rl.previewLength,
        contentType: rl.previewMime ?? item.mimeType,
        extension: (rl.previewMime ?? '').startsWith('audio/') ? 'm4a' : 'mp4',
        read: (offset, length) => session.readPreviewRange(entry, offset, length),
        onReadError: onReadError,
      );
    }
    if (entry.fileKey == null) return null;
    final dot = item.title.lastIndexOf('.');
    // Items imported by older versions were often stored as octet-stream.
    final mime = item.mimeType.startsWith('audio/') || item.mimeType.startsWith('video/')
        ? item.mimeType
        : mimeForName(item.title);
    return VaultMediaServer.start(
      length: entry.byteLength,
      contentType: mime,
      extension: dot < 0 ? 'bin' : item.title.substring(dot + 1).toLowerCase(),
      read: (offset, length) {
        onServed?.call(length);
        return session.readRange(entry, offset, length);
      },
      onReadError: onReadError,
    );
  }

  /// "Save only the audio": puts the sound of [video] in the vault as an
  /// item of its own (see [VideoSound]); the video is not touched. Says
  /// whether the sound was [copied] as it is, or had to be converted.
  ///
  /// The new item has the video's date and its name, with what the name
  /// says of the video ([whileLocked]); it carries [whileLockedTag] on too:
  /// the vault can vouch for the sound no more than for the video.
  ///
  /// A lock, or [stop] completing ([SoundStopped]), ends it at once with
  /// nothing added, unless the new item is already in the vault.
  Future<({VaultItem item, bool copied})> saveSound(
    VaultItem video, {
    void Function(double progress)? onProgress,
    Future<void>? stop,
  }) async {
    final session = _session;
    final entry = session.entryById(video.id);
    if (entry == null || entry.fileKey == null) throw NoFileDataException(video.id);
    final tag = _uuid.v4();
    Object? ended; // why it was ended from here
    void end(Object why) {
      if (ended != null) return;
      ended = why;
      unawaited(VideoSound.stop(tag).catchError((Object _) {}));
    }

    unawaited(stop?.then((_) => end(const SoundStopped())));
    final locked = _vault.onLocked.listen((_) => end(VaultSession.lockedDuring('import')));
    VaultMediaServer? server;
    VideoSound? sound;
    try {
      return await _vault.whileBusy(() async {
        // Most of the work is reading the video through.
        var served = 0;
        server = await openMediaStream(entry.item, onReadError: end, onServed: (n) {
          served += n;
          onProgress?.call(min(1, served / entry.byteLength) * 0.9);
        });
        if (ended != null) throw ended!;
        final s = sound = await VideoSound.take(server!.uri, tag);
        await server!.close();
        final now = DateTime.now();
        final saved = await session.importStream(
          s.length,
          VaultItem(
            id: _uuid.v4(),
            title: _soundTitle(entry.item.title),
            category: ItemKind.document, // as recordings are
            mimeType: 'audio/mp4',
            fileSizeBytes: s.length,
            createdAt: entry.item.createdAt,
            updatedAt: now,
            tags: [if (entry.item.tags.contains(whileLockedTag)) whileLockedTag],
          ),
          (max) {
            if (ended != null) throw ended!;
            return s.read(max);
          },
          onProgress: (p) => onProgress?.call(0.9 + p * 0.1),
        );
        if (identical(_vault.session, session)) _refreshFromSession();
        return (item: saved.item, copied: s.copied);
      });
    } catch (_) {
      // What went wrong because it was ended is not the reason.
      if (ended != null) throw ended!;
      rethrow;
    } finally {
      await locked.cancel();
      await server?.close();
      await sound?.close();
    }
  }

  /// The video's name with the ending of a sound file.
  static String _soundTitle(String video) {
    final base = mimeForName(video).startsWith('video/') ? video.substring(0, video.lastIndexOf('.')) : video;
    return '${base.trim().isEmpty ? 'Audio' : base}.m4a';
  }

  /// Saves new content for a file item (an edited text file). The old copy
  /// is shredded once the new one is committed.
  Future<VaultItem> saveFileContent(VaultItem item, Uint8List content) async {
    final entry = await _vault.whileBusy(
      () => _session.replaceContent(item.id, content, item.copyWith(updatedAt: DateTime.now())),
    );
    _refreshFromSession();
    return entry.item;
  }

  /// Writes a decrypted copy into [destination] (a document the user picked
  /// at [location]). This deliberately leaves plaintext outside the vault, so
  /// only call it on explicit user request.
  ///
  /// The copy is listed in the vault ("What I exported", see [ExportLog])
  /// before a byte is written, so no copy exists that the vault doesn't
  /// know of; on failure, or if the vault locks meanwhile, the half-written
  /// copy is deleted and the entry removed, before the lock completes.
  Future<bool> exportFile(VaultItem item, ExportSink destination, ExportLeave leave, {required String location}) async {
    final session = _session;
    leave.take(session);
    final entry = session.entryById(item.id);
    if (entry == null || entry.fileKey == null) return false;
    final record = ExportRecord(
      id: _uuid.v4(),
      location: location,
      title: item.title,
      at: DateTime.now(),
      size: entry.byteLength,
      item: item.id,
    );
    await _vault.whileBusy(() => session.exportTo(
          entry,
          destination,
          before: () => ExportLog.add(session, record),
          onFailed: () => ExportLog.remove(session, record.id),
        ));
    return true;
  }

  /// Writes a decrypted copy of each of [items] into [folder], one after
  /// another, each exactly as it is stored, and checks it by reading it
  /// back. Only call it on explicit user request, as [exportFile].
  ///
  /// Each copy is listed (see [ExportLog]) before its first byte. One that
  /// fails, or turns out not to be the same, is deleted and taken off the
  /// list; if it can't be deleted it stays listed, and [ExportResult.left]
  /// says so. The rest go on.
  ///
  /// A lock, or [stop] completing, ends it at once: the copy being written
  /// is deleted (before the lock completes), those finished stay and are
  /// listed. Items without their full size on this phone, and notes, are
  /// refused one by one with [NoFileDataException].
  Future<List<ExportResult>> exportFiles(
    List<VaultItem> items,
    ExportFolder folder,
    ExportLeave leave, {
    void Function(ExportProgress progress)? onProgress,
    Future<void>? stop,
  }) async {
    final session = _session;
    leave.take(session);
    final results = <ExportResult>[];
    FolderCopy? running;
    var ended = false;
    void end() {
      ended = true;
      running?.stop();
    }

    unawaited(stop?.then((_) => end()));
    final locked = _vault.onLocked.listen((_) => end());
    var total = 0, before = 0;
    for (final i in items) {
      total += session.entryById(i.id)?.byteLength ?? 0;
    }
    try {
      await _vault.whileBusy(() async {
        final taken = {for (final n in await folder.names()) n.toLowerCase()};
        for (final (n, item) in items.indexed) {
          if (ended) break;
          final entry = session.entryById(item.id);
          if (entry == null || entry.fileKey == null) {
            results.add(ExportResult(item, error: NoFileDataException(item.id)));
            continue;
          }
          void report(int written) => onProgress?.call(ExportProgress(
                number: n + 1,
                of: items.length,
                item: item,
                done: total == 0 ? 0 : (before + written) / total,
                checking: written == entry.byteLength,
              ));
          report(0);
          final copy = running = folder.copy(ExportNames.free(item.title, taken));
          final id = _uuid.v4();
          try {
            await session.exportTo(
              entry,
              _Counted(copy, report),
              before: () async {
                await copy.create();
                try {
                  await ExportLog.add(
                    session,
                    ExportRecord(
                      id: id,
                      location: copy.made!.location,
                      title: copy.made!.name,
                      at: DateTime.now(),
                      size: entry.byteLength,
                      item: item.id,
                    ),
                  );
                } catch (_) {
                  await copy.discard(); // still empty
                  rethrow;
                }
              },
              // Not deleted: then it must stay on the list.
              onFailed: () async {
                if (copy.removed) await ExportLog.remove(session, id);
              },
            );
            results.add(ExportResult(item));
          } catch (e) {
            final left = copy.made != null && !copy.removed;
            if (!ended || left) results.add(ExportResult(item, error: e, left: left));
          }
          before += entry.byteLength;
        }
      });
    } finally {
      await locked.cancel();
    }
    // Nothing of this vault's is in it: the app needn't keep the folder.
    if (session.isOpen && !ExportLog.records(session).any((r) => r.location.startsWith('${folder.location}/'))) {
      try {
        await folder.release();
      } catch (_) {}
    }
    return results;
  }

  Future<void> deleteItem(VaultItem item) async {
    await _session.delete(item.id);
    _refreshFromSession();
  }

  Future<void> toggleFavorite(VaultItem item) async {
    await _session.upsertItem(item.copyWith(isFavorite: !item.isFavorite));
    _refreshFromSession();
  }

  Future<void> renameItem(VaultItem item, String newTitle) async {
    await _session.upsertItem(
      item.copyWith(title: newTitle, updatedAt: DateTime.now()),
    );
    _refreshFromSession();
  }

  // ─── Notes ──────────────────────────────────────────────

  Future<void> saveNote({
    String? id,
    required String title,
    required String content,
    ItemKind category = ItemKind.note,
    List<String> tags = const [],
  }) async {
    final now = DateTime.now();
    final existing = id == null ? null : _session.entryById(id)?.item;
    final item = VaultItem(
      id: id ?? _uuid.v4(),
      title: title.trim().isEmpty ? 'Untitled note' : title.trim(),
      category: category,
      content: content,
      mimeType: 'text/plain',
      fileSizeBytes: content.length,
      createdAt: existing?.createdAt ?? now,
      updatedAt: now,
      tags: tags,
      isFavorite: existing?.isFavorite ?? false,
    );
    await _session.upsertItem(item);
    _refreshFromSession();
  }

  // ─── Search & Category Filter ───────────────────────────

  void setSearchQuery(String query) {
    _searchQuery = query;
    notifyListeners();
  }

  void setCategoryFilter(ItemKind? category) {
    _selectedCategory = category;
    notifyListeners();
  }

  void clearFilters() {
    _searchQuery = '';
    _selectedCategory = null;
    notifyListeners();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _lockedSub?.cancel();
    _commitSub?.cancel();
    super.dispose();
  }
}
