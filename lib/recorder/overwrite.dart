import 'dart:convert';

import '../models/vault_item.dart';
import '../vault/vault_container.dart';
import '../vault/vault_index.dart';

/// What the backup has of an item, as far as the phone knows.
enum Elsewhere {
  /// All of it, when the phone last heard from the backup.
  had,

  /// Nothing, or not all of it.
  never,

  /// It can't be told: such an item never gives way.
  unsure,
}

/// The open vault's backup, for [Overwrite].
abstract class BackupOfItems {
  /// What it has of the open vault's items, from what the phone noted when
  /// it backed them up: this asks no server.
  Future<Elsewhere Function(IndexEntry e)> look(VaultSession s);

  /// Asks the backup whether it has all of [e]; if it can't be asked, when
  /// the phone last knew. Throws if it says it hasn't, or [e] can't be left
  /// there.
  Future<There> ask(VaultSession s, IndexEntry e);

  /// Then takes [e] off the phone, so that it is only in the backup and
  /// stays in the vault's list. Throws, and changes nothing, if it can't.
  /// [note]: what to save in the same commit, given the name [e] keeps in
  /// the vault.
  Future<void> leaveThere(VaultSession s, IndexEntry e, Map<String, Object?> Function(String title) note);
}

/// What is known of an item that gave way and is only in the backup now. Its
/// own words, and never those of "Free up space": that reads back what the
/// server holds before anything leaves the phone. This didn't.
class There {
  /// [asked]: when the backup said it has all of it. Otherwise it couldn't be
  /// asked, and this is when it was last seen there.
  final DateTime on;
  final bool asked;

  /// Since when it is known that the backup doesn't hand it over whole.
  final DateTime? failed;
  const There(this.on, {required this.asked, this.failed});

  Map<String, Object?> toJson() =>
      {'on': on.millisecondsSinceEpoch, 'asked': asked, if (failed case final f?) 'failed': f.millisecondsSinceEpoch};

  static There? of(Object? j) => j is! Map || j['on'] is! num
      ? null
      : There(
          DateTime.fromMillisecondsSinceEpoch((j['on'] as num).toInt()),
          asked: j['asked'] == true,
          failed: switch (j['failed']) { final num f => DateTime.fromMillisecondsSinceEpoch(f.toInt()), _ => null },
        );
}

/// What became of an item that gave way: still in the backup ([There.asked]
/// or not), or gone for good. The names are saved with it, and can be read
/// in the app file: no telling word in them.
enum Kept { elsewhere, elsewhereUnchecked, gone }

/// An item that gave way to a new recording.
class Replaced {
  final String title;
  final DateTime recorded;
  final int bytes;
  final Kept kept;

  /// If it is in the backup: see [There.on].
  final DateTime? on;
  const Replaced(this.title, this.recorded, this.bytes, this.kept, [this.on]);

  Map<String, Object?> toJson() => {
        't': title,
        'd': recorded.millisecondsSinceEpoch,
        'b': bytes,
        'k': kept.name,
        if (on case final on?) 'on': on.millisecondsSinceEpoch,
      };

  static Replaced? of(Object? j) => j is! Map
      ? null
      : Replaced(
          '${j['t']}',
          DateTime.fromMillisecondsSinceEpoch((j['d'] as num?)?.toInt() ?? 0),
          (j['b'] as num?)?.toInt() ?? 0,
          Kept.values.asNameMap()[j['k']] ?? Kept.gone,
          switch (j['on']) { final num on => DateTime.fromMillisecondsSinceEpoch(on.toInt()), _ => null },
        );
}

/// One use of the camera, whose recordings may push older ones out. Made
/// when it opens, by a vault that is set to it ([Overwrite.isOn]).
class Overwriting {
  Overwriting(this.since, {this.only});

  /// When the camera was opened: nothing recorded since gives way.
  final DateTime since;

  /// If its owner was asked: the ids of the items shown, and whether each was
  /// said to stay in the backup. Nothing else gives way, and none of those is
  /// gone for good.
  final Map<String, bool>? only;

  /// The staged files that may do so. Whatever else waits for room has to
  /// be asked about.
  final Set<String> ids = {};
}

/// "When everything is full, new recordings replace the oldest": which of a
/// vault's items may give way, and in which order. Off unless its owner
/// switched it on. See docs/CAMERA_DESIGN.md.
class Overwrite {
  static const String extraKey = 'overwrite.full';

  /// What gave way and hasn't been looked at yet.
  static const String logKey = 'overwrite.log';

  /// The ids of all that is gone for good. The backup sends no deletion for
  /// these: whatever it has of them stays there.
  static const String goneKey = 'overwrite.gone';

  /// Of each item that gave way to the backup: what is known of it there.
  static const String thereKey = 'overwrite.there';

  static bool isOn(VaultSession s) => s.extras[extraKey] == true;

  /// For whoever knows the PIN: the caller asks for it.
  static Future<void> setReplacing(VaultSession s, bool on) => s.putExtra(extraKey, on ? true : null);

  static List<Replaced> log(VaultSession s) => switch (s.extras[logKey]) {
        final List<dynamic> l => [for (final j in l) ?Replaced.of(j)],
        _ => const [],
      };

  /// [shown] have been looked at. What gave way since then has not.
  static Future<void> seen(VaultSession s, List<Replaced> shown) => s.changeExtras(() {
        final looked = [for (final r in shown) jsonEncode(r.toJson())];
        final rest = [for (final r in log(s)) if (!looked.remove(jsonEncode(r.toJson()))) r.toJson()];
        return {logKey: rest.isEmpty ? null : rest};
      });

  static Set<String> gone(VaultSession s) =>
      switch (s.extras[goneKey]) { final List<dynamic> l => l.whereType<String>().toSet(), _ => {} };

  static Map<String, dynamic> _there(VaultSession s) =>
      switch (s.extras[thereKey]) { final Map<dynamic, dynamic> m => m.cast<String, dynamic>(), _ => const {} };

  /// Null if item [id] didn't give way, or is on the phone again.
  static There? there(VaultSession s, String id) =>
      s.entryById(id)?.isReleased == true ? There.of(_there(s)[id]) : null;

  /// [thereKey] as it is with [t] for [id] (null: without it), and without
  /// what is no longer only in the backup.
  static Map<String, Object?> withThere(VaultSession s, String id, There? t) => {
        for (final MapEntry(:key, :value) in _there(s).entries)
          if (key != id && s.entryById(key)?.isReleased == true) key: value,
        if (t != null) id: t.toJson(),
      };

  /// The backup didn't hand item [id] over whole, at [now]. True if that is
  /// new; false too if the item didn't give way.
  static Future<bool> notWhole(VaultSession s, String id, DateTime now) async {
    var isNew = false;
    if (there(s, id) == null) return false;
    await s.changeExtras(() {
      final t = there(s, id);
      if (t == null) return const {};
      isNew = t.failed == null;
      return {thereKey: withThere(s, id, There(t.on, asked: t.asked, failed: now))};
    });
    return isNew;
  }

  /// Set by the app's own camera, sound recorder and capture keys, and by
  /// nothing else.
  static const Set<String> _recorded = {'camera', 'recording'};

  /// The phone counts as full once less than this would be left: what the
  /// recorder leaves free as well (RecordingRoom in CameraPlan.kt).
  static const int spareBytes = 300 * 1024 * 1024;

  /// Whether the phone has no room for [bytes] more (null: not known).
  static bool phoneFull(int? free, int bytes) => free != null && free - bytes < spareBytes;

  /// The free storage with which a video can begin that goes on by
  /// replacing: its first part, and what is recorded while that moves in
  /// (RecordingRoom.whenFull).
  static int toBegin(int rate) => spareBytes + leastPart + 2 * leastPart * rate ~/ movedASecond;
  static int get leastPart => debugLeastPart ?? 64 * 1024 * 1024;

  /// The device test's, whose videos are short (PhoneStorage.pretend there).
  static int? debugLeastPart;
  static const int movedASecond = 5000000;

  /// Whether [e] may ever give way: something this app recorded before
  /// [since], that is on the phone in full. Never a favourite, a note, an
  /// imported file, nor what is only in the backup already: that would take
  /// nothing off the phone, and the last trace of it out of the vault.
  static bool mayGo(IndexEntry e, {required DateTime since}) =>
      e.isFile &&
      !e.missingFileData &&
      !e.item.isFavorite &&
      e.item.tags.any(_recorded.contains) &&
      e.item.createdAt.isBefore(since);

  /// Which of [entries] go so that [bytes] become free, in this order: what
  /// the backup has, then what exists nowhere else; the oldest first in
  /// each. No more than it takes. Null if all of them together are not
  /// enough: then none goes, and the recording ends as in a vault without
  /// the switch.
  static List<({IndexEntry entry, Elsewhere backup})>? pick(
    Iterable<IndexEntry> entries, {
    required int bytes,
    required DateTime since,
    required Elsewhere Function(IndexEntry e) backup,
  }) {
    final may = [
      for (final e in entries)
        if (mayGo(e, since: since))
          if (backup(e) case final b when b != Elsewhere.unsure) (entry: e, backup: b),
    ]..sort((a, b) {
        final byBackup = a.backup.index.compareTo(b.backup.index);
        if (byBackup != 0) return byBackup;
        final byAge = a.entry.item.createdAt.compareTo(b.entry.item.createdAt);
        return byAge != 0 ? byAge : a.entry.item.id.compareTo(b.entry.item.id);
      });
    var free = 0, n = 0;
    while (free < bytes && n < may.length) {
      free += may[n++].entry.byteLength;
    }
    return free < bytes ? null : may.sublist(0, n);
  }

  /// Without a [backup] that can be asked: a vault that never had one has
  /// nothing there; of any other it can't be told.
  static Future<Elsewhere Function(IndexEntry e)> _look(VaultSession s, BackupOfItems? backup) async {
    if (backup != null) return backup.look(s);
    final set = s.extras.containsKey('sync.config') || s.extras.containsKey('sync.journal');
    return (_) => set ? Elsewhere.unsure : Elsewhere.never;
  }

  /// What may give way in [s] for [o], and by which way: what [_look] says,
  /// but nothing is lost of which its owner was told that it stays in the
  /// backup.
  static Elsewhere Function(IndexEntry e) _wayFor(Overwriting o, Elsewhere Function(IndexEntry e) look) => (e) {
        final only = o.only;
        if (only != null && !only.containsKey(e.item.id)) return Elsewhere.unsure;
        final now = look(e);
        return only?[e.item.id] == true && now == Elsewhere.never ? Elsewhere.unsure : now;
      };

  /// What would go so that a file of [bytes] moves into [s] without the
  /// phone's help, and what the backup has of each; empty: nothing has to.
  /// Null: there isn't enough that may.
  static Future<List<({IndexEntry entry, Elsewhere backup})>?> wouldGo(VaultSession s, int bytes, Overwriting o,
      {BackupOfItems? backup}) async {
    if (s.rolledBack) return null;
    final room = await s.room();
    if (room.fits(bytes, 0)) return const [];
    return pick(s.entries, bytes: bytes - room.free, since: o.since, backup: _wayFor(o, await _look(s, backup)));
  }

  static final Expando<Future<void>> _last = Expando();

  /// Runs [store], which puts new files into [s] where older ones may have to
  /// give way: what it is handed makes room for a file of so many bytes
  /// ([_makeRoom]). To be called when that file is there and known to be
  /// good, never ahead of it.
  ///
  /// One at a time in each vault, with the storing: a photo during a video
  /// would otherwise take the place just made for a part of it, and both
  /// would count on the same recordings.
  static Future<T> inPlaceOfOlder<T>(
    VaultSession s,
    Overwriting o,
    Future<T> Function(Future<bool> Function(int bytes) makeRoom) store, {
    BackupOfItems? backup,
  }) {
    final run = (_last[s] ?? Future<void>.value()).then((_) => store((bytes) => _makeRoom(s, bytes, o, backup)));
    _last[s] = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  /// Makes room in [s] for a file of [bytes]: takes away what [wouldGo]
  /// says and notes it, in the same commit as it goes. False if that isn't
  /// possible; nothing is gone then, or only from the phone, to the backup.
  ///
  /// Of a vault file that was found rolled back nothing is given up, as
  /// with [VaultSession.release].
  static Future<bool> _makeRoom(VaultSession s, int bytes, Overwriting o, BackupOfItems? backup) async {
    if (s.rolledBack) return false;
    final way = _wayFor(o, await _look(s, backup));
    final refused = <String>{};
    // (Called inside the commit: with what is noted by then.)
    List<Object?> logWith(Iterable<Replaced> more) => [for (final r in [...log(s), ...more]) r.toJson()];
    while (true) {
      final room = await s.room();
      if (room.fits(bytes, 0)) return true;
      final list = pick(
        s.entries,
        bytes: bytes - room.free,
        since: o.since,
        backup: (e) => refused.contains(e.item.id) ? Elsewhere.unsure : way(e),
      );
      if (list == null) return false;
      final there = list.where((x) => x.backup == Elsewhere.had).firstOrNull?.entry;
      if (there == null) {
        await s.deleteAll(
          {for (final x in list) x.entry.item.id},
          still: (e) => mayGo(e, since: o.since),
          extras: (went) => {
            logKey: logWith([for (final e in went) Replaced(e.item.title, e.item.createdAt, e.byteLength, Kept.gone)]),
            goneKey: [...gone(s), for (final e in went) e.item.id],
          },
        );
        continue;
      }
      final id = there.item.id, recorded = there.item.createdAt;
      try {
        final known = await backup!.ask(s, there);
        await backup.leaveThere(
          s,
          there,
          (title) => {
            thereKey: withThere(s, id, known),
            logKey: logWith([
              Replaced(title, recorded, there.byteLength, known.asked ? Kept.elsewhere : Kept.elsewhereUnchecked, known.on),
            ]),
          },
        );
      } catch (_) {
        if (!s.isOpen) rethrow;
        refused.add(id);
      }
    }
  }
}

/// An item that would give way, and whether it stays in the backup.
typedef WouldGo = ({VaultItem item, bool stays});
