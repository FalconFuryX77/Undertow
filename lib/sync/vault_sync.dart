import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:http/http.dart' as http;
import 'package:sync_core/sync_core.dart';
import 'package:uuid/uuid.dart';

import '../models/vault_item.dart';
import '../recorder/overwrite.dart';
import '../services/export_store.dart';
import '../vault/crypto_primitives.dart' show TamperedDataException;
import '../vault/vault_container.dart';
import '../vault/vault_index.dart';
import 'auto_backup.dart';
import 'keep_less.dart';
import 'outbox.dart';
import 'previews.dart';
import 'sealed_mode.dart';

/// Reads one vault item for the sync engine, decrypting only in memory.
/// Nothing is written to disk in the clear in order to be backed up.
class VaultEntrySource implements SyncSource {
  final VaultSession session;
  final IndexEntry entry;
  VaultEntrySource(this.session, this.entry);

  @override
  Stream<Uint8List> openRead() => session.read(entry);

  @override
  Future<Uint8List> readRange(int offset, int length) => session.readRange(entry, offset, length);
}

/// The engine's progress journal, kept inside the vault's encrypted index.
class VaultJournalStore implements JournalStore {
  static const String key = 'sync.journal';
  final VaultSession session;
  VaultJournalStore(this.session);

  @override
  Future<Map<String, dynamic>> load() async =>
      Map<String, dynamic>.from((session.extras[key] as Map?) ?? const {});

  @override
  Future<void> save(Map<String, dynamic> journal) => session.putExtra(key, journal);
}

class SyncStatus {
  final String? server;
  final String? account;
  final DateTime? lastBackup;
  final int lastItemCount;
  const SyncStatus({this.server, this.account, this.lastBackup, this.lastItemCount = 0});
  bool get isConnected => server != null && account != null;
}

class BackupSummary {
  final int total;
  final int uploaded;
  final int unchanged;
  final int removed;
  final int payloadBytes;
  final int wireBytes;
  final int retries;
  final Duration elapsed;

  /// Small copies sent ahead of their originals.
  final int previews;

  /// Originals held back until the phone is on Wi-Fi.
  final int waitingForWifi;

  /// Items sealed into the upload queue because there was no connection;
  /// the phone sends them when a network appears, even while locked.
  final int queued;

  /// There was no connection and the queue had no room for the rest.
  final bool queueFull;

  /// Changed or new items whose content can't be read on this phone (a
  /// file entry whose key is missing): not sent, so the backup never gets
  /// an empty file in their place. They stay unsent until that is fixed.
  final int noData;

  /// Originals released from the phone after this backup (the backup
  /// holds them; a small copy stays), and how many bytes of the vault
  /// they had taken (now free for new items; the vault file keeps its
  /// size).
  final int released;
  final int releasedBytes;

  /// Released items whose originals were brought back to the phone by
  /// this backup (favourites, and items another phone changed).
  final int fetchedBack;
  const BackupSummary({
    required this.total,
    required this.uploaded,
    required this.unchanged,
    required this.removed,
    required this.payloadBytes,
    required this.wireBytes,
    required this.retries,
    required this.elapsed,
    this.previews = 0,
    this.waitingForWifi = 0,
    this.queued = 0,
    this.queueFull = false,
    this.noData = 0,
    this.released = 0,
    this.releasedBytes = 0,
    this.fetchedBack = 0,
  });

  BackupSummary _withKeep(({int released, int bytes, int fetched}) k) => BackupSummary(
        total: total,
        uploaded: uploaded,
        unchanged: unchanged,
        removed: removed,
        payloadBytes: payloadBytes,
        wireBytes: wireBytes,
        retries: retries,
        elapsed: elapsed,
        previews: previews,
        waitingForWifi: waitingForWifi,
        queued: queued,
        queueFull: queueFull,
        noData: noData,
        released: k.released,
        releasedBytes: k.bytes,
        fetchedBack: k.fetched,
      );
}

/// What [VaultSync.startOver] did.
class StartOverSummary {
  final BackupSummary backup;

  /// Files that were only in the old backup, brought back into the vault
  /// before it was closed.
  final int broughtBack;

  /// False if the old backup's history failed its checks, so nothing was
  /// brought back from it (what the vault held still moved), as the user
  /// chose.
  final bool oldHistoryChecked;

  /// Files only the old backup held, written by revoked phones, that the
  /// user chose to leave: they went with the old account.
  final int leftBehind;
  const StartOverSummary(this.backup, this.broughtBack, this.oldHistoryChecked, {this.leftBehind = 0});
}

/// "Start over" stopped before changing anything: the old backup holds
/// [count] files, written by phones that are now revoked, that are not in
/// the vault. Closing the old account would delete them. The caller must
/// decide ([VaultSync.startOver]'s `revokedFiles`). Files already brought
/// back stay in the vault.
class StartOverLeavesFiles implements Exception {
  final int count;
  const StartOverLeavesFiles(this.count);
  @override
  String toString() => 'StartOverLeavesFiles($count)';
}

/// "Start over" stopped before changing anything: the old backup's history
/// fails its checks, so nothing could be brought back from it, and anything
/// only it holds would be deleted with it. The caller must decide
/// ([VaultSync.startOver]'s `withoutOldHistory`).
class StartOverOldHistoryUnchecked implements Exception {
  final Object cause;
  const StartOverOldHistoryUnchecked(this.cause);
  @override
  String toString() => 'StartOverOldHistoryUnchecked($cause)';
}

/// "Start over" checked everything and needs the new recovery code now
/// (show it, have it confirmed, call again with it). Nothing was changed
/// apart from files brought back into the vault.
class StartOverNeedsNewCode implements Exception {
  const StartOverNeedsNewCode();
}

/// What to do with files only the old backup holds that revoked phones
/// wrote (see [StartOverLeavesFiles]).
enum RevokedFiles { bringBack, leave }

class RestoreSummary {
  final int restored;
  final int alreadyHere;
  final List<String> failed;

  /// Records in the backup's log that could not be read and were left out.
  /// Whatever one of them said (a file saved, or deleted) is not reflected
  /// in what was restored.
  final int unreadable;

  /// Files edited on two phones at once (see SYNC_DESIGN §12): the newer
  /// edit was restored, the other is in Version history.
  final int conflicts;

  /// Sealed mode: files in the backup sealed to the reader key. The phone
  /// can't open them; only the reader can (docs/SEALED_DESIGN.md).
  final int sealed;
  const RestoreSummary(this.restored, this.alreadyHere, this.failed,
      {this.unreadable = 0, this.conflicts = 0, this.sealed = 0});
}

/// A device of the backup account, for the Backup screen.
class BackupDevice {
  final String id;
  final DateTime added;
  final DateTime? revoked;
  final bool isThisPhone;

  /// Stage 4d: being revoked once it has sent what it holds; [revokeBy]
  /// is the day at the latest.
  final bool restricted;
  final DateTime? revokeBy;

  /// The day it last sent something to the backup (null: never, or a
  /// server older than Stage 4d).
  final DateTime? lastSent;

  /// Whether the server can revoke it "after it has sent what it holds"
  /// (servers before Stage 4d can only revoke at once).
  final bool canRestrict;

  /// Stage 4d: the latest erase order for it, as the server lists it.
  final ServerOrder? order;

  /// Its erase-receipt public key, from its own records in the backup log
  /// (null: it never published one: it can't be erased remotely).
  final Uint8List? receiptKey;

  /// Whether the server takes erase orders.
  final bool serverErases;

  /// What [order]'s receipt says, checked against [receiptKey].
  final OrderStatus eraseStatus;

  /// Sealed mode: the reader program on a computer (it published a reader
  /// key the recovery code signed), not a phone. Offered none of the
  /// choices meant for phones.
  final bool isReader;

  const BackupDevice(
    this.id,
    this.added,
    this.revoked,
    this.isThisPhone, {
    this.restricted = false,
    this.revokeBy,
    this.lastSent,
    this.canRestrict = false,
    this.order,
    this.receiptKey,
    this.serverErases = false,
    this.eraseStatus = OrderStatus.none,
    this.isReader = false,
  });

  /// Neither revoked nor being revoked.
  bool get isActive => revoked == null && !restricted;

  /// Whether it can be ordered erased: it published a receipt key (so it
  /// holds the recovery public key and listens), and the server takes orders.
  bool get erasable => receiptKey != null && serverErases;
}

/// Where an erase order for another phone stands, as this phone can tell.
enum OrderStatus {
  none,

  /// Ordered; not yet handed to that phone.
  ordered,

  /// Handed to that phone at its check-in; no receipt yet.
  delivered,

  /// That phone confirmed the erase: a receipt signed with its key, for
  /// this order.
  confirmed,

  /// A receipt that does not check out with that phone's key.
  badReceipt,

  /// Cancelled before it was handed out.
  cancelled,
}

/// What to do about another phone of the backup account (Stage 4d).
enum PhoneChoice {
  /// It goes on backing up as before.
  keep,

  /// The server refuses it from now on.
  revokeNow,

  /// From now on it can't read or change the backup; it may finish
  /// sending what its locked queue holds, until that login expires (at
  /// most 14 days) or its queue is empty; then it is revoked.
  revokeAfterSending,
}

/// One version of a backed-up file (see [VaultSync.history]).
class BackupVersionInfo {
  final String version;
  final String manifestId;

  /// When it was backed up, and when it stopped being current (replaced by
  /// a newer version, or deleted). The phone's clock wrote both.
  final DateTime time;
  final DateTime? retired;
  final bool deleted;

  /// Still on the server: not removed when space was freed.
  final bool available;

  /// Edited at the same time as a newer version on another phone: not
  /// current, but kept (see SYNC_DESIGN §12).
  final bool conflict;

  const BackupVersionInfo(this.version, this.manifestId, this.time, this.retired, this.deleted, this.available,
      {this.conflict = false});

  bool get current => retired == null && !conflict;
}

/// A file the backup has seen, with its versions newest first.
class BackupFileHistory {
  final String fileId;
  final String title;

  /// The vault still holds this file.
  final bool inVault;
  final List<BackupVersionInfo> versions;
  const BackupFileHistory(this.fileId, this.title, this.inVault, this.versions);

  /// No version of it is current in the backup (nor a conflict copy).
  bool get deleted => versions.every((v) => v.retired != null);
  DateTime get lastChange => versions.first.retired ?? versions.first.time;
}

/// Some items' originals are only in the backup ([count] of them), so
/// [what] can't be done until they are fetched back
/// (VaultSync.fetchAllBack).
class ReleasedItemsException extends SyncSetupException {
  final int count;
  ReleasedItemsException(this.count, String what)
      : super(Tx.xXFullSizeOnlyIn2(count, count == 1 ? 'item has its' : 'items have their', what));
}

/// Sealed mode: what was asked needs content that is sealed to the reader
/// key, which this phone doesn't hold.
class SealedItemsException extends SyncSetupException {
  SealedItemsException(super.message);
}

/// A fetch was stopped by the user; nothing changed.
class FetchCancelled implements Exception {
  const FetchCancelled();
}

class SyncSetupException implements Exception {
  final String message;

  /// The underlying error, for logs and tests. Not shown to the user.
  final Object? cause;
  SyncSetupException(this.message, [this.cause]);
  @override
  String toString() => message;
}

/// Stage 4d: the backup account no longer lets this phone in (revoked), or
/// lets it only finish sending what its queue holds ([restricted]). Both
/// were chosen with the recovery code; trying again changes nothing, so
/// automatic backup stops trying until the next unlock.
class PhoneRefusedException extends SyncSetupException {
  final bool restricted;
  PhoneRefusedException(this.restricted, [Object? cause])
      : super(BackupAlarm(restricted ? 'restricted' : 'revoked', 1, DateTime.now()).message, cause);
}

/// What the backup checks found wrong with the server, kept with the vault
/// until the user has seen it (see [VaultSync.alarms]).
class BackupAlarm {
  /// `rollback`: the server showed an older or altered history.
  /// `junk`: it held something else than this phone sent under some piece
  /// names; those were sent again. `untrusted`: it held something else and
  /// would not take the real piece, so a file is not backed up.
  /// `pin`: the server answered with a key that is not the pinned one.
  /// `cert`: the locked phone's sender refused the server's certificate.
  /// `orbot`: Tor was not used, because the Orbot app is not the one seen
  /// when Tor was turned on.
  /// `unserved`: the server said it held a piece of a file as this phone
  /// sealed it, and then did not hand it over as that.
  /// `gave-way`: the same, of an item that left the phone on the server's
  /// word when everything was full ([Overwrite]).
  /// `changed`: a file whose original was released from this phone was
  /// changed or deleted in the backup by another phone.
  /// `revoked`, `restricted` (Stage 4d): the backup account no longer lets
  /// this phone in, or lets it only finish sending what it holds.
  final String kind;
  final int count;
  final DateTime at;
  const BackupAlarm(this.kind, this.count, this.at);

  String get message => switch (kind) {
        'rollback' => Tx.theBackupServerIsShowingAn,
        'junk' => Tx.theServerHeldSomethingOtherThan(count, count == 1 ? 'piece' : 'pieces', count == 1 ? 'piece' : 'pieces'),
        'pin' => pinMessage,
        'cert' => 'While the phone was locked, a server answered with a certificate the phone does not accept '
            '(not valid, or not for this address), as a Wi-Fi login page does. Nothing was sent to it. The phone '
            'kept trying, and sends only to the real server.',
        final k when k == Tx.orbot => orbotMessage,
        'unserved' => Tx.theBackupServerSaidItHeld(count, count == 1 ? 'piece' : 'pieces', count == 1 ? 'it' : 'them', count == 1 ? 'it' : 'them'),
        'gave-way' => Tx.theBackupDidNotKeep(count, count == 1 ? 'recording' : 'recordings', count == 1 ? 'it' : 'them', count == 1 ? 'It is' : 'They are'),
        'revoked' => revokedMessage,
        'restricted' => restrictedMessage,
        'order-refused' => Tx.theBackupServerHandedThisPhone,
        final k when k == Tx.eraseOrdered => Tx.anEraseWasOrderedForAnother,
        'changed' => Tx.xXWhoseFullSizeWas(count, count == 1 ? 'file' : 'files', count == 1 ? 'was' : 'were'),
        _ => Tx.theServerHoldsSomethingOtherThan(count, count == 1 ? 'piece' : 'pieces'),
      };

  static final String revokedMessage = Tx.thisPhoneWasRevokedFromThe;

  static final String restrictedMessage = Tx.thisPhoneIsBeingRevokedFrom;

  static final String pinMessage = Tx.theBackupServerAnsweredWithA;

  static final String certMessage = Tx.theBackupServerPresentedACertificate;

  static final String orbotMessage = Tx.nothingWasSentThroughTorThe;

  Map<String, dynamic> toJson() => {'kind': kind, 'n': count, 'at': at.toIso8601String()};
  static BackupAlarm? fromJson(Object? j) => j is Map
      ? BackupAlarm(j['kind'] as String, (j['n'] as num).toInt(), DateTime.tryParse(j['at'] as String? ?? '') ?? DateTime.now())
      : null;
}

/// True for "the network isn't working" errors, as opposed to bugs, and to
/// a certificate refused ([isCertificateError]), which is not a network
/// problem and must never look like one.
bool _isNetworkError(Object e) =>
    !isCertificateError(e) &&
    (e is SocketException || e is TimeoutException || e is HandshakeException || e is HttpException || e is http.ClientException);

/// The words for a certificate that was refused, or null if [e] isn't one.
SyncSetupException? _certificateProblem(Object e) {
  if (e is PinMismatchException) return SyncSetupException(BackupAlarm.pinMessage, e);
  if (isCertificateError(e)) return SyncSetupException(BackupAlarm.certMessage, e);
  return null;
}

/// What Orbot says about itself (see TorProxy.kt).
class OrbotInfo {
  final bool installed;

  /// SHA-256 of its signing certificate, hex.
  final String? signer;

  /// `use`, `notInstalled`, `notRunning` or `otherApp`.
  final String decision;
  final int? httpPort;

  /// Whether Orbot itself named [httpPort]. Current Orbot never answers
  /// other apps: then it is Orbot's default port, 8118, not confirmed.
  final bool confirmed;
  const OrbotInfo({
    this.installed = false,
    this.signer,
    this.decision = 'notInstalled',
    this.httpPort,
    this.confirmed = false,
  });
}

/// Asks Orbot where its tunnel is. The app's is [PlatformOrbotProbe];
/// tests use a stand-in.
abstract class OrbotProbe {
  /// [expectedSigner]: the signing certificate seen when Tor was turned on.
  Future<OrbotInfo> query({String? expectedSigner});
}

class PlatformOrbotProbe implements OrbotProbe {
  static const MethodChannel _ch = MethodChannel('app.media/sync');
  const PlatformOrbotProbe();

  @override
  Future<OrbotInfo> query({String? expectedSigner}) async {
    try {
      final m = await _ch.invokeMapMethod<String, Object?>(Tx.orbot, {'signer': expectedSigner}) ?? const {};
      return OrbotInfo(
        installed: m['installed'] == true,
        signer: m['signer'] as String?,
        decision: (m['decision'] as String?) ?? 'notRunning',
        httpPort: (m['httpPort'] as num?)?.toInt(),
        confirmed: m['confirmed'] == true,
      );
    } catch (_) {
      return const OrbotInfo(); // not an Android phone
    }
  }
}

/// A client for when Tor is on but Orbot's proxy isn't there: every request fails
/// as "no network" does, so nothing goes out directly, and what would have
/// been sent waits in the queue.
class _NoTorClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      throw const SocketException('Tor is not running: nothing listens on the proxy port');
}

/// Backs a vault up to a sync server the user chooses.
///
/// Everything is encrypted on the phone with keys the server never sees.
/// The account, device key and progress journal live inside the vault's
/// encrypted index, so they exist only while that vault is unlocked, and a
/// decoy vault knows nothing about the real vault's backup.
class VaultSync implements BackupOfItems {
  static const String _configKey = 'sync.config';
  static const String _lastKey = 'sync.last';
  static const String _previewsKey = 'sync.previews';
  static const String _wifiKey = 'sync.wifiOriginals';

  /// Makes the small copies sent first (see [previewsFirst]).
  final PreviewMaker previews;

  /// The queue that uploads while the vault is locked (see [lockedUpload]).
  final Outbox outbox;

  /// How hard to retry over a bad connection before giving up for now.
  final RetryPolicy retry;

  static const RetryPolicy defaultRetry =
      RetryPolicy(maxAttempts: 8, initialBackoff: Duration(milliseconds: 500), maxBackoff: Duration(seconds: 8));

  VaultSync({
    this.previews = const PlatformPreviewMaker(),
    this.outbox = const PlatformOutbox(),
    this.retry = defaultRetry,
  });

  // ─── Uploading while locked ───────────────────────────────────

  static const String _lockedKey = 'sync.locked';
  static Map<String, dynamic> _locked(VaultSession s) => Map<String, dynamic>.from((s.extras[_lockedKey] as Map?) ?? const {});

  /// Changes what is noted there now, not a copy read earlier: what was
  /// noted since stays. [also]: other entries set in the same save.
  static Future<void> _note(VaultSession s, void Function(Map<String, dynamic> c) change,
          {Map<String, Object?> also = const {}}) =>
      s.changeExtras(() {
        final c = _locked(s);
        change(c);
        return {_lockedKey: c.isEmpty ? null : c, ...also};
      });

  /// The phone has one queue, for every vault and every [VaultSync]. Whoever
  /// looks at it, changes it and notes that ([op]) has it to themselves
  /// meanwhile. Never around a request to the server: the Backup screen
  /// waits for its turn here. The stop code, "Clear cache" and an erase
  /// don't come this way; they wait for nobody.
  Future<T> _queueTurn<T>(Future<T> Function() op) async {
    final previous = _queueTurns[outbox];
    final done = Completer<void>();
    _queueTurns[outbox] = done;
    try {
      await previous?.future;
      return await op();
    } finally {
      done.complete();
      if (_queueTurns[outbox] == done) _queueTurns[outbox] = null;
    }
  }

  /// The last to ask for their turn, until it is over.
  static final Expando<Completer<void>> _queueTurns = Expando();

  /// Whether this vault keeps uploading while it's locked (on by default):
  /// when backup can't reach the server, what it would have sent is sealed
  /// into a queue that the phone sends when a network appears. The phone
  /// holds only a login that can add to the backup, never read or delete.
  ///
  /// The queue belongs to the vault that was open last ([claimQueue]). It is
  /// set up again by itself the next time its vault backs up with a
  /// connection, whatever cleared it: another vault being opened, the stop
  /// code, or "Clear cache".
  static bool lockedUpload(VaultSession s) => _locked(s)['on'] != false;

  /// Whether a stop code is set for this vault.
  static bool hasStopCode(VaultSession s) => _locked(s)['tag'] != null;

  Future<void> setLockedUpload(VaultSession s, bool on) => _queueTurn(() async {
        // Wiped now; the next backup sends what it held directly, and turns
        // the login it had off on the server.
        if (!on && await _queueIsMine(s)) await outbox.stop();
        await _note(s, (c) {
          c['on'] = on;
          c.remove('stopped'); // written by versions before 3.3
        });
      });

  /// Sets ([code]) or removes (null) the stop code: typed on the lock
  /// screen, it looks like a wrong PIN and wipes the upload queue and its
  /// login. It must open nothing (throws CredentialInUseException).
  ///
  /// Returns whether the code is in force now. It isn't until this vault's
  /// queue exists, which takes one backup with a connection.
  Future<bool> setStopCode(VaultSession s, Uint8List? code) async {
    final tag = code == null ? null : await s.stopTag(code);
    return _queueTurn(() async {
      final mine = await _queueIsMine(s);
      if (mine) await outbox.setStopTag(tag);
      await _note(s, (c) => tag == null ? c.remove('tag') : c['tag'] = base64Encode(tag));
      return mine && tag != null;
    });
  }

  /// What the queue holds for this vault (null if it isn't this vault's).
  Future<OutboxStatus?> queueStatus(VaultSession s) async {
    final st = await outbox.status();
    final arm = _locked(s)['arm'] as String?;
    return st.armed && arm != null && st.armId == arm ? st : null;
  }

  Future<bool> _queueIsMine(VaultSession s) async => await queueStatus(s) != null;

  /// Whether a new photo, video or recording goes up first as a small copy,
  /// then in full (on by default): on a bad connection the copy is what
  /// arrives. See SYNC_DESIGN §5.
  static bool previewsFirst(VaultSession s) => s.extras[_previewsKey] != false;
  Future<void> setPreviewsFirst(VaultSession s, bool on) => s.putExtra(_previewsKey, on ? null : false);

  /// Whether the full-size originals of those wait for Wi-Fi (off by default).
  static bool originalsOnWifiOnly(VaultSession s) => s.extras[_wifiKey] == true;
  Future<void> setOriginalsOnWifiOnly(VaultSession s, bool on) => s.putExtra(_wifiKey, on ? true : null);

  /// The backup's file id for [itemId]'s preview.
  static String previewId(String itemId) => '$itemId~p';
  static String? _previewOf(String fileId) => fileId.endsWith('~p') ? fileId.substring(0, fileId.length - 2) : null;

  // ── Keeping less on the phone ──

  /// This vault's "Keep on this phone" setting.
  static KeepSettings keepSettings(VaultSession s) {
    final k = KeepSettings.fromJson(s.extras[KeepSettings.key]);
    if (SealedSettings.isOn(s)) return k.forSealed();
    // "Nothing" is for sealed mode; out of it, it keeps previews.
    return k.mode == KeepMode.nothing ? KeepSettings(mode: KeepMode.previewsOnly, capBytes: k.capBytes, hold: k.hold) : k;
  }

  /// Chooses the setting. Choosing again is also how releasing is turned
  /// back on after an alarm stopped it ([KeepSettings.hold]).
  Future<void> setKeep(VaultSession s, KeepMode mode, {int? capBytes}) => s.putExtra(
        KeepSettings.key,
        mode == KeepMode.everything && capBytes == null ? null : KeepSettings(mode: mode, capBytes: capBytes).toJson(),
      );

  /// How many items' originals are only in the backup.
  static int releasedCount(VaultSession s) => s.entries.where((e) => e.isReleased).length;

  /// Sealed mode: items released while sealed (nothing of them is left
  /// here, and only the reader can open them).
  static int sealedCount(VaultSession s) {
    final ids = SealedSettings.sealedItems(s);
    return s.entries.where((e) => e.isReleased && ids.contains(e.item.id)).length;
  }

  /// Released items that can be fetched back (not sealed).
  static int fetchableCount(VaultSession s) => releasedCount(s) - sealedCount(s);

  /// Tests: replaces the random draw of the pieces checked before a
  /// release (see SyncEngine.verifyForRelease).
  List<int> Function(int n)? releasePick;

  /// The smallest original released ([KeepSettings.minBytes]); lowered
  /// only by the device test, whose video fixture is small.
  int releaseMinBytes = KeepSettings.minBytes;

  /// The alarms that say something about what the server holds or shows:
  /// each sets the hold, and while one stands nothing is released.
  static const Set<String> holdKinds = {'rollback', 'junk', 'untrusted', 'unserved', 'changed', 'gave-way'};

  /// Whether a release may go ahead now, checked before every item.
  bool _mayRelease(VaultSession s) =>
      s.isOpen &&
      status(s).isConnected &&
      keepSettings(s).mode != KeepMode.everything &&
      !keepSettings(s).hold &&
      !SealedSettings.needsStartOver(s) &&
      !alarms(s).any((a) => holdKinds.contains(a.kind)) &&
      !startOverPending(s) &&
      !s.rolledBack;

  /// After an online backup with the full login, in its lock: released
  /// items are kept in step with the backup, then originals are released
  /// as the setting says.
  ///
  /// 1. Each released item's proof is checked against the backup's
  ///    history: moved on if this phone made a newer version of the same
  ///    content; if another phone changed or deleted it, an alarm is
  ///    raised and the original fetched back while the backup still has
  ///    it (kept on the phone, never lost silently).
  /// 2. Released items renamed, made favourites or tagged since: a new
  ///    version with the same pieces (never through the locked queue).
  /// 3. Released favourites are fetched back (favourites stay full size).
  /// 4. Releasing, one item at a time, oldest first, every gate checked
  ///    again before each ([_mayRelease]); the backup must hold exactly
  ///    the item, checked now (SyncEngine.verifyForRelease), and the
  ///    container checks the content again under its lock.
  Future<({int released, int bytes, int fetched})> _keepLess(VaultSession s, SyncEngine engine, SyncKeys keys) async {
    var fetched = 0;
    final changed = <String>[];
    final sealedIds = SealedSettings.sealedItems(s);
    // 1.
    for (final e in s.entries.where((e) => e.isReleased).toList()) {
      if (!s.isOpen) return (released: 0, bytes: 0, fetched: fetched);
      final rl = e.released!;
      final held = ReleaseProof(rl.manifestId, rl.version, rl.mac, rl.size);
      final now = await engine.currentReleaseProof(e.item.id, held);
      if (now == null) {
        changed.add(e.item.id);
      } else if (now.version != held.version || now.manifestId != held.manifestId) {
        await s.replaceReleaseProof(e.item.id, manifestId: now.manifestId, version: now.version, mac: now.mac, size: now.size);
      }
    }
    // 2.
    final jobs = ((await VaultJournalStore(s).load())['jobs'] as Map?) ?? const {};
    for (final e in s.entries.where((e) => e.isReleased).toList()) {
      if (!s.isOpen || changed.contains(e.item.id)) continue;
      // Sealed: nothing about it is left here to change.
      if (sealedIds.contains(e.item.id)) continue;
      final meta = _metaFor(e);
      if (jsonEncode((jobs[e.item.id] as Map?)?['meta']) == jsonEncode(meta)) continue;
      try {
        final p = await engine.commitMetaOnly(e.item.id, meta);
        await s.replaceReleaseProof(e.item.id, manifestId: p.manifestId, version: p.version, mac: p.mac, size: p.size);
      } on MetaOnlyRefused catch (x) {
        switch (x.reason) {
          case MetaOnlyRefusal.moved:
            changed.add(e.item.id); // another phone replaced or deleted it
          case MetaOnlyRefusal.piecesMissing:
            // the server lost what it held
            if (Overwrite.there(s, e.item.id) == null) {
              await _raise(s, 'unserved', 1);
            } else if (await Overwrite.notWhole(s, e.item.id, DateTime.now())) {
              await _raise(s, 'gave-way', 1);
            }
          case MetaOnlyRefusal.notCommitted:
            break; // nothing to build on yet: a later backup
        }
      }
    }
    // 1, continued: tell the user, and bring back what can still be.
    if (changed.isNotEmpty) {
      final reported = ((s.extras[KeepSettings.reportedKey] as List?) ?? const []).cast<String>().toSet();
      final fresh = [for (final id in changed) if (!reported.contains(id)) id];
      for (final id in changed) {
        if (sealedIds.contains(id)) continue; // only the reader can open it
        try {
          await _fetchBackWith(s, engine, keys, id);
          fetched++;
        } on IntegrityException {
          // Gone from the backup: the preview is what is left.
        } on SealedException {
          // Sealed to the reader: it stays in the backup for the reader.
        } on ApiException catch (x) {
          if (x.status != 404) rethrow;
        }
      }
      if (fresh.isNotEmpty) {
        final still = {for (final e in s.entries) if (e.isReleased) e.item.id};
        await s.putExtra(KeepSettings.reportedKey, [for (final id in {...reported, ...fresh}) if (still.contains(id)) id]);
        await _raise(s, 'changed', fresh.length);
      }
    }
    // 3.
    for (final e in s.entries.where((e) => e.isReleased && e.item.isFavorite && !sealedIds.contains(e.item.id)).toList()) {
      if (!s.isOpen) break;
      final there = Overwrite.there(s, e.item.id);
      if (there?.failed != null) continue; // only when asked for again
      try {
        await _fetchBackWith(s, engine, keys, e.item.id);
        fetched++;
      } catch (x) {
        if (there == null || !s.isOpen || !_notHandedOver(x)) rethrow;
      }
    }
    // 4.
    var released = 0, bytes = 0;
    if (!_mayRelease(s)) return (released: released, bytes: bytes, fetched: fetched);
    final now = DateTime.now();
    final settings = keepSettings(s);
    final fetchedAt = Map<String, dynamic>.from((s.extras[KeepSettings.fetchedKey] as Map?) ?? const {});
    final noPreview = Map<String, dynamic>.from((s.extras[KeepSettings.noPreviewKey] as Map?) ?? const {});
    final sealed = SealedSettings.isOn(s);
    final chosen = settings.choose(
      s.entries,
      (e) => sealed
          ? KeepSettings.eligible(e, now: now, sealed: true)
          : previews.wants(e) &&
              KeepSettings.eligible(e, now: now, fetched: fetchedAt, noPreview: noPreview, atLeast: releaseMinBytes),
      now: now,
    );
    for (final c in chosen) {
      if (!_mayRelease(s)) break;
      final e = s.entryById(c.item.id);
      if (e == null || e.fileKey == null) continue;
      final check = await engine.verifyForRelease(e.item.id, VaultEntrySource(s, e), meta: _metaFor(e), pick: releasePick);
      if (!check.ok) {
        if (check.refusal == ReleaseRefusal.spotCheckFailed) {
          await _raise(s, 'unserved', 1);
          break;
        }
        if (check.serverMisbehaved) break; // junk: raised with the backup's own count
        continue;
      }
      if (sealed) {
        await _releaseSealed(s, e, check.proof!, keys, withPreview: settings.mode == KeepMode.previewsOnly);
        released++;
        bytes += e.byteLength;
        continue;
      }
      Preview? p;
      try {
        p = await previews.make(s, e);
      } catch (_) {
        if (!s.isOpen) rethrow;
        p = null;
      }
      if (p == null) {
        noPreview[e.item.id] = e.item.updatedAt.toIso8601String();
        await s.putExtra(KeepSettings.noPreviewKey, noPreview);
        continue;
      }
      try {
        final proof = check.proof!;
        final source = p.source;
        var at = 0;
        final kept = KeptCopy(p.length, p.mime, (max) async {
          final n = max < p!.length - at ? max : p.length - at;
          if (n <= 0) return Uint8List(0);
          final b = await source.readRange(at, n);
          at += b.length;
          return b;
        });
        await s.release(
          e.item.id,
          ReleasedRecord(manifestId: proof.manifestId, version: proof.version, mac: proof.mac, size: proof.size),
          macKey: keys.id,
          preview: kept,
        );
        released++;
        bytes += e.byteLength;
      } on ReleaseRefusedException {
        continue; // changed since it was checked, or the session may not
      } finally {
        await p.close();
      }
    }
    return (released: released, bytes: bytes, fetched: fetched);
  }

  /// Sealed mode: releases [e] (checked: [proof]) and leaves nothing
  /// readable of it on the phone: no copy (a preview only with
  /// [withPreview], for media), and its title, tags and thumbnail cleared
  /// in the vault and in the sync journal (which keeps every item's
  /// details otherwise). A refused release changes nothing.
  /// [extras]: see [VaultSession.release].
  Future<void> _releaseSealed(VaultSession s, IndexEntry e, ReleaseProof proof, SyncKeys keys,
      {required bool withPreview, Map<String, Object?> Function()? extras}) async {
    final id = e.item.id;
    Preview? p;
    if (withPreview && previews.wants(e)) {
      try {
        p = await previews.make(s, e);
      } catch (_) {
        if (!s.isOpen) rethrow;
        p = null; // released without one
      }
    }
    try {
      KeptCopy? kept;
      final pv = p;
      if (pv != null) {
        var at = 0;
        kept = KeptCopy(pv.length, pv.mime, (max) async {
          final n = max < pv.length - at ? max : pv.length - at;
          if (n <= 0) return Uint8List(0);
          final b = await pv.source.readRange(at, n);
          at += b.length;
          return b;
        });
      }
      try {
        await s.release(
          id,
          ReleasedRecord(manifestId: proof.manifestId, version: proof.version, mac: proof.mac, size: proof.size),
          macKey: keys.id,
          preview: kept,
          extras: extras,
        );
      } on ReleaseRefusedException {
        return;
      }
    } finally {
      await p?.close();
    }
    await s.putExtra(SealedSettings.itemsKey, [...SealedSettings.sealedItems(s), id]);
    final item = e.item;
    await ExportLog.retitle(s, item: id, oldTitle: item.title, size: e.byteLength, title: SealedSettings.placeholderTitle);
    await s.upsertItem(VaultItem(
      id: id,
      title: SealedSettings.placeholderTitle,
      category: item.category,
      mimeType: item.mimeType,
      fileSizeBytes: item.fileSizeBytes,
      createdAt: item.createdAt,
      updatedAt: item.updatedAt,
    ));
    final journal = VaultJournalStore(s);
    final j = await journal.load();
    final jobs = (j['jobs'] as Map?) ?? const {};
    for (final key in [id, previewId(id)]) {
      final job = jobs[key];
      if (job is Map) job['meta'] = {Tx.sealed2: true};
    }
    await journal.save(j);
  }

  // ─── When everything is full (recorder/overwrite.dart) ────────

  /// How long the server is waited for in all, each time something has to
  /// give way: a video may be running that needs the room.
  Duration askFor = const Duration(seconds: 10);
  Duration _asked = Duration.zero;

  @override
  Future<Elsewhere Function(IndexEntry e)> look(VaultSession s) {
    _asked = Duration.zero;
    return _noted(s);
  }

  /// By this phone's own notes. Only what the backup had whole, as it is
  /// now; what is half sent, renamed since, still in the queue or of a
  /// backup that isn't trusted just now can't be told.
  Future<Elsewhere Function(IndexEntry e)> _noted(VaultSession s) async {
    if (!status(s).isConnected) return (_) => Elsewhere.never;
    final j = await VaultJournalStore(s).load();
    final jobs = (j['jobs'] as Map?) ?? const {};
    final settling = {...((j['qpieces'] as Map?) ?? const {}).keys, ...((j['qdel'] as Map?) ?? const {}).keys};
    final keep = keepSettings(s);
    // The hold after an alarm ends when "Keep on this phone" is chosen
    // again: with nothing chosen there, the alarm alone counts.
    final trusted = !(keep.hold && keep.mode != KeepMode.everything) &&
        !SealedSettings.needsStartOver(s) &&
        !startOverPending(s) &&
        !_refused(s) &&
        !alarms(s).any((a) => holdKinds.contains(a.kind));
    return (e) {
      final job = jobs[e.item.id];
      if (job is! Map) return Elsewhere.never;
      final whole = trusted &&
          job['state'] == 'committed' &&
          job['queued'] != true &&
          job['manifest'] is String &&
          DateTime.tryParse('${job['at']}') != null &&
          !settling.contains(e.item.id) &&
          jsonEncode(job['meta']) == jsonEncode(_metaFor(e));
      return whole ? Elsewhere.had : Elsewhere.unsure;
    };
  }

  /// Whether the backup account lets this phone in no longer, or only to
  /// finish sending (Stage 4d): it could fetch nothing back from there. The
  /// phone hears of it once, and that stays true after the alarm was read.
  static bool _refused(VaultSession s) {
    final c = _locked(s), all = alarms(s);
    return _refusedKinds.any((k) => c['seen.$k'] == true || all.any((a) => a.kind == k));
  }

  static const Set<String> _refusedKinds = {'revoked', 'restricted'};

  /// Another account, or none, says nothing of that one. True if there was
  /// something to forget.
  static bool _forgetRefused(Map<String, dynamic> c) {
    final had = c.length;
    c.removeWhere((k, _) => _refusedKinds.any((r) => k == 'seen.$r'));
    return c.length < had;
  }

  @override
  Future<There> ask(VaultSession s, IndexEntry e) async {
    final (proof, sent) = await _provenBy(s, e);
    return switch (await _hasNow(s, e.item.id, proof)) {
      true => There(DateTime.now(), asked: true),
      null => There(sent, asked: false),
      false => throw StateError('no longer there'),
    };
  }

  /// What the phone noted when the backup had all of [e], and when.
  Future<(ReleaseProof, DateTime)> _provenBy(VaultSession s, IndexEntry e) async {
    if ((await _noted(s))(e) != Elsewhere.had) throw StateError('not whole there');
    final job = ((await VaultJournalStore(s).load())['jobs'] as Map)[e.item.id] as Map;
    return (
      ReleaseProof(job['manifest'] as String, job['version'] as String, job['mac'] as String, (job['size'] as num).toInt()),
      DateTime.parse(job['at'] as String).toLocal(),
    );
  }

  @override
  Future<void> leaveThere(VaultSession s, IndexEntry e, Map<String, Object?> Function(String title) note) async {
    final id = e.item.id;
    final (proof, _) = await _provenBy(s, e);
    final keys = await _identity(s).keys();
    if (SealedSettings.isOn(s)) {
      // It changes the journal, which a running backup is writing.
      if ((_operations[s] ?? 0) > 0) throw StateError('busy');
      await _releaseSealed(s, e, proof, keys, withPreview: false, extras: () => note(SealedSettings.placeholderTitle));
      if (s.entryById(id)?.isReleased != true) throw StateError('not released');
      return;
    }
    // A small copy of a photo is made at once. One of a video takes the
    // phone's encoder, which may be at work for the new one: none is kept.
    Preview? p;
    if (e.item.mimeType.startsWith('image/') && previews.wants(e)) {
      try {
        p = await previews.make(s, e);
      } catch (_) {
        if (!s.isOpen) rethrow;
      }
    }
    try {
      KeptCopy? kept;
      if (p case final p?) {
        var at = 0;
        kept = KeptCopy(p.length, p.mime, (max) async {
          final n = max < p.length - at ? max : p.length - at;
          if (n <= 0) return Uint8List(0);
          final b = await p.source.readRange(at, n);
          at += b.length;
          return b;
        });
      }
      Future<void> leave(KeptCopy? copy) => s.release(
            id,
            ReleasedRecord(manifestId: proof.manifestId, version: proof.version, mac: proof.mac, size: proof.size),
            macKey: keys.id,
            preview: copy,
            extras: () => note(e.item.title),
          );
      try {
        await leave(kept);
      } catch (e) {
        if (kept == null || !s.isOpen || (e is! NeedsMoreShellsException && !phoneIsFull(e))) rethrow;
        // Not even the small copy fits. Without one, rather than that
        // something the backup hasn't got is lost in its stead.
        await leave(null);
      }
    } finally {
      await p?.close();
    }
  }

  /// Whether the backup has all of [proof], asked now: its history is
  /// checked, that version is the only current one, its manifest says the
  /// same, and the server says it holds every piece. (Less than
  /// [SyncEngine.verifyForRelease], which reads the whole file again: so
  /// nowhere is this called checked, see [There].)
  /// Null: it couldn't be asked, for want of a connection or of time, or
  /// because another backup operation is running; nor is it asked if the
  /// vault is only backed up by hand.
  Future<bool?> _hasNow(VaultSession s, String id, ReleaseProof proof) async {
    final left = askFor - _asked;
    if (left <= Duration.zero || !AutoBackup.isEnabled(s) || (_operations[s] ?? 0) > 0) return null;
    final clock = Stopwatch()..start();
    final api = _api(_server(s), tor: usesTor(s), timeout: left);
    try {
      return await _untilLocked(s, api, () => _exclusive(s, () async {
            await _prepareTor(s);
            final engine = await _engine(api, _identity(s), s);
            final now = await engine.currentReleaseProof(id, proof);
            if (now == null || now.version != proof.version) return false;
            final m = await engine.manifestOf(proof.manifestId);
            if (m.size != proof.size || m.mac != proof.mac) return false;
            return (await api.missing([for (final p in m.pieces) p.$1])).isEmpty;
          })).timeout(left);
    } catch (e) {
      if (!s.isOpen) rethrow;
      // No connection: then what it had when last heard from counts. With
      // anything else (it refuses this phone, its history doesn't fit, its
      // certificate is another one) nothing is left to it.
      return e is TimeoutException || isTransient(e) ? null : false;
    } finally {
      api.close();
      _asked += clock.elapsed;
    }
  }

  /// Versions before this one didn't note an item's manifest, without which
  /// it can't be left in the backup ([look]). Filled in by the first backup
  /// with a connection after the vault was set to replacing.
  Future<void> _noteManifests(VaultSession s, SyncEngine engine, VaultJournalStore journal) async {
    if (!Overwrite.isOn(s)) return;
    bool lacks(Object? job) => job is Map && job['state'] == 'committed' && job['manifest'] is! String;
    if (!(((await journal.load())['jobs'] as Map?) ?? const {}).values.any(lacks)) return;
    final history = await engine.history();
    final j = await journal.load();
    var found = false;
    ((j['jobs'] as Map?) ?? const {}).forEach((id, job) {
      if (!lacks(job)) return;
      for (final v in history[id] ?? const <BackupVersion>[]) {
        if (v.version != (job as Map)['version']) continue;
        job['manifest'] = v.manifestId;
        job['at'] = DateTime.now().toUtc().toIso8601String();
        found = true;
      }
    });
    if (found) await journal.save(j);
  }

  /// Brings released item [id]'s original back from the backup into the
  /// vault, checked piece by piece and end to end, by its proof alone (no
  /// history needed: allowed while an alarm stands). The item then stays
  /// full size for [KeepSettings.fetchedDays].
  ///
  /// When [stop] completes, it ends at once, whatever the server or the
  /// line does ([FetchCancelled]), as it does at a lock; nothing changed.
  Future<void> fetchBack(
    VaultSession session,
    String id, {
    void Function(double)? onProgress,
    Future<void>? stop,
  }) async {
    if (SealedSettings.isSealedItem(session, id)) throw SealedItemsException(sealedFetchMessage);
    final identity = _identity(session);
    await _prepareTor(session);
    final api = _api(_server(session), tor: usesTor(session), timeout: const Duration(seconds: 30));
    var stopped = false, started = false;
    final unstarted = Completer<void>();
    stop?.then((_) {
      stopped = true;
      api.close();
      // Behind a running backup, there is nothing to end yet.
      if (!started) unstarted.completeError(const FetchCancelled());
    }).ignore();
    try {
      final fetch = _untilLocked(session, api, () => _exclusive(session, () async {
            started = true;
            if (stopped) throw const FetchCancelled();
            final engine = await _engine(api, identity, session);
            await _fetchBackWith(session, engine, await identity.keys(), id, onProgress: onProgress);
          }));
      await Future.any([fetch, unstarted.future]);
    } on ApiClosedException {
      throw const FetchCancelled();
    } on IntegrityException catch (e) {
      if (_gaveWay(session, id)) throw SyncSetupException(Tx.thereNotHandedOver, e); // noted where it was found
      await _raise(session, 'unserved', 1);
      throw SyncSetupException(BackupAlarm('unserved', 1, DateTime.now()).message, e);
    } catch (e) {
      if (_notHandedOver(e) && _gaveWay(session, id)) throw SyncSetupException(Tx.thereNotHandedOver, e);
      if (e is PinMismatchException) await _raise(session, 'pin', 1);
      final cert = _certificateProblem(e);
      if (cert != null) throw cert;
      if (_isNetworkError(e) || (e is ApiException && isTransient(e))) {
        final nothingHere = session.isOpen && session.entryById(id)?.released?.previewKey == null;
        throw SyncSetupException(nothingHere ? Tx.thereNotReached : Tx.onlyThePreviewIsOnThis, e);
      }
      rethrow;
    } finally {
      api.close();
    }
  }

  /// Fetches back every released item (before disconnecting or starting
  /// over). Returns how many came back.
  Future<int> fetchAllBack(VaultSession session, {void Function(int done, int total)? onProgress}) async {
    final sealedIds = SealedSettings.sealedItems(session);
    final ids = [for (final e in session.entries) if (e.isReleased && !sealedIds.contains(e.item.id)) e.item.id];
    for (var i = 0; i < ids.length; i++) {
      onProgress?.call(i, ids.length);
      await fetchBack(session, ids[i]);
    }
    onProgress?.call(ids.length, ids.length);
    return ids.length;
  }

  /// A piece that isn't there, or isn't what was sent.
  static bool _notHandedOver(Object e) =>
      e is IntegrityException || e is TamperedDataException || (e is ApiException && e.status == 404);
  static bool _gaveWay(VaultSession s, String id) => s.isOpen && Overwrite.there(s, id) != null;

  Future<void> _fetchBackWith(
    VaultSession s,
    SyncEngine engine,
    SyncKeys keys,
    String id, {
    void Function(double)? onProgress,
  }) async {
    final e = s.entryById(id);
    final rl = e?.released;
    if (rl == null) return; // not released (any more)
    final it = StreamIterator(engine.fetchReleased(ReleaseProof(rl.manifestId, rl.version, rl.mac, rl.size)));
    var pending = Uint8List(0);
    Future<Uint8List> read(int max) async {
      if (pending.isEmpty) {
        if (!await it.moveNext()) return Uint8List(0);
        pending = it.current;
      }
      final n = pending.length < max ? pending.length : max;
      final out = Uint8List.sublistView(pending, 0, n);
      pending = Uint8List.sublistView(pending, n);
      return out;
    }

    try {
      await s.rematerialize(id, length: rl.size, read: read, macKey: keys.id, onProgress: onProgress);
    } catch (e) {
      // It gave way on the backup's word alone: then the item says that the
      // backup didn't keep it, and so does an alarm.
      if (s.isOpen && _notHandedOver(e) && await Overwrite.notWhole(s, id, DateTime.now())) await _raise(s, 'gave-way', 1);
      rethrow;
    } finally {
      await it.cancel();
    }
    final fetchedAt = Map<String, dynamic>.from((s.extras[KeepSettings.fetchedKey] as Map?) ?? const {});
    final now = DateTime.now();
    fetchedAt.removeWhere((_, v) => now.difference(DateTime.tryParse(v as String? ?? '') ?? now) > const Duration(days: KeepSettings.fetchedDays));
    fetchedAt[id] = now.toIso8601String();
    await s.changeExtras(() => {
          KeepSettings.fetchedKey: fetchedAt,
          if (s.extras.containsKey(Overwrite.thereKey)) Overwrite.thereKey: Overwrite.withThere(s, id, null),
        });
  }

  // ── Alarms ──

  static const String _alarmKey = 'sync.alarm';

  /// Everything the backup checks found wrong with the server that the
  /// user has not yet marked as read, oldest first, one per kind (a kind
  /// raised again counts up and takes the newer time). Nothing clears an
  /// alarm by itself, not even a later backup that goes through: only
  /// [dismissAlarm].
  ///
  /// Kept as a list since Stage 4c. Before, there was one slot, and an
  /// alarm of another kind replaced the one there before it was seen (a
  /// rollback overwritten by a refused certificate, say). A single alarm
  /// stored that way is still read.
  static List<BackupAlarm> alarms(VaultSession s) {
    final raw = s.extras[_alarmKey];
    final list = raw is List ? raw : [raw];
    return [
      for (final j in list) ?BackupAlarm.fromJson(j),
    ]..sort((a, b) => a.at.compareTo(b.at));
  }

  /// The newest of [alarms], or null if there is none.
  static BackupAlarm? alarm(VaultSession s) {
    final all = alarms(s);
    return all.isEmpty ? null : all.last;
  }

  /// Marks the alarm of [kind] as read, or all of them without one.
  Future<void> dismissAlarm(VaultSession s, [String? kind]) => s.changeExtras(() {
        final rest = kind == null ? const <BackupAlarm>[] : [for (final a in alarms(s)) if (a.kind != kind) a];
        return {_alarmKey: rest.isEmpty ? null : [for (final a in rest) a.toJson()]};
      });

  Future<void> _raise(VaultSession s, String kind, int count) async {
    if (!s.isOpen) return;
    await s.changeExtras(() {
      final all = alarms(s);
      final old = all.where((a) => a.kind == kind).firstOrNull;
      all
        ..removeWhere((a) => a.kind == kind)
        ..add(BackupAlarm(kind, (old?.count ?? 0) + count, DateTime.now()));
      // An alarm about what the server holds or shows stops releasing
      // originals until the user chooses again (not merely until the alarm
      // is read). A refused pin or certificate, or the wrong Orbot, sent
      // nothing, and a release only ever follows a verified backup over the
      // right connection: those don't.
      final keep = keepSettings(s);
      return {
        _alarmKey: [for (final a in all) a.toJson()],
        if (holdKinds.contains(kind))
          KeepSettings.key: KeepSettings(mode: keep.mode, capBytes: keep.capBytes, hold: true).toJson(),
      };
    });
  }

  /// The server's answer to a phone being revoked after it has sent what it
  /// holds (Stage 4d): its full login is refused.
  static bool _restrictedAnswer(ApiException e) => e.status == 403 && e.body.contains('device restricted');

  /// Raises [kind] unless that alarm is already there (an alarm read and
  /// dismissed comes back only when it happens again after that).
  Future<void> _raiseOnce(VaultSession s, String kind) async {
    if (alarms(s).any((a) => a.kind == kind)) return;
    if (_locked(s)['seen.$kind'] == true) return;
    await _raise(s, kind, 1);
    await _note(s, (c) => c['seen.$kind'] = true);
  }

  /// Turns what the engine found into an alarm, and the error into words.
  Future<Never> _alarmFor(VaultSession s, Object e, StackTrace st) async {
    if (e is RollbackException) {
      await _raise(s, 'rollback', 1);
      throw SyncSetupException(BackupAlarm('rollback', 1, DateTime.now()).message, e);
    }
    if (e is UntrustedPieceException) {
      await _raise(s, 'untrusted', 1);
      throw SyncSetupException(BackupAlarm('untrusted', 1, DateTime.now()).message, e);
    }
    Error.throwWithStackTrace(e, st);
  }

  /// Plain http:// is refused in release builds, except to this phone's
  /// own loopback address (a server reached through a USB tunnel such as
  /// `adb reverse`), where nothing crosses a network. Debug builds allow it
  /// anywhere for testing. Android's network policy matches this.
  static const bool _allowHttp = !bool.fromEnvironment('dart.vm.product');

  static bool _isLoopback(String host) =>
      host == '127.0.0.1' || host == 'localhost' || host == '::1' || host == '[::1]';

  // ── Tor ──

  /// Orbot's HTTP proxy (CONNECT for https, absolute URLs for http). With
  /// it the server never sees the phone's address, and `.onion` servers work.
  ///
  /// Set by [findTor]: Orbot's fixed 8118 (current Orbot tells other apps
  /// nothing), or the port an older Orbot names; null while nothing listens
  /// there or the Orbot app is not the one seen before (Stage 4b).
  static String torProxyHost = '127.0.0.1';
  static int? torProxyPort;

  /// Whether Orbot itself named [torProxyPort] (only an older Orbot that
  /// answers does); otherwise it is the default 8118, as before Stage 4b.
  static bool torPortConfirmed = false;

  /// Asks Orbot where its tunnel is (tests replace it).
  static OrbotProbe orbot = const PlatformOrbotProbe();
  static const String _torKey = 'sync.tor';

  /// The signing certificate of the Orbot seen when Tor was turned on for
  /// this vault (SHA-256, hex): later, another app under Orbot's name is
  /// refused.
  static const String _torSignerKey = 'sync.torSigner';

  /// Whether this vault's backup goes through Tor: when the switch is on,
  /// and always for an onion address, which exists only inside Tor. Sent
  /// directly, an onion name would go to the network's own name lookup and,
  /// for an http:// address, the whole exchange would travel unencrypted.
  static bool usesTor(VaultSession s) {
    if (s.extras[_torKey] == true) return true;
    final server = (s.extras[_configKey] as Map?)?['server'];
    final uri = server is String ? Uri.tryParse(server) : null;
    return uri != null && isOnion(uri);
  }

  static bool isOnion(Uri server) => server.host.toLowerCase().endsWith('.onion');

  /// Whether a request to [server] is sent through Tor, given the switch.
  static bool goesThroughTor(Uri server, bool torSwitch) => torSwitch || isOnion(server);

  /// The queue's background sender follows at once: it must not go on
  /// sending directly after the switch was turned on.
  Future<void> setTor(VaultSession s, bool on) async {
    await s.putExtra(_torKey, on ? true : null);
    if (on && s.extras[_torSignerKey] == null) {
      final info = await orbot.query();
      if (info.signer != null) await s.putExtra(_torSignerKey, info.signer);
    }
    // In turn: a backup may be setting the queue up with the route from before.
    await _queueTurn(() async {
      if (await _queueIsMine(s)) await outbox.setTor(usesTor(s), torSigner: s.extras[_torSignerKey] as String?);
    });
  }

  /// Asks Orbot whether it is running and where its tunnel is, and takes
  /// that port. Null if Tor can be used; otherwise what is wrong, in words.
  /// [expectedSigner]: Orbot's signing certificate as seen before (see
  /// [_torSignerKey]).
  static Future<String?> findTor({String? expectedSigner}) async {
    final info = await orbot.query(expectedSigner: expectedSigner);
    final port = info.httpPort;
    if (info.decision == 'use' && port != null) {
      // Orbot named it, or it is Orbot's default: something must also be
      // listening there.
      try {
        final socket = await Socket.connect(torProxyHost, port, timeout: const Duration(seconds: 2));
        socket.destroy();
        torProxyPort = port;
        torPortConfirmed = info.confirmed;
        return null;
      } catch (_) {
        // below
      }
    }
    torProxyPort = null;
    torPortConfirmed = false;
    return switch (info.decision) {
      'notInstalled' => Tx.orbotTheTorAppIsnT,
      'otherApp' => BackupAlarm.orbotMessage,
      _ => Tx.orbotIsnTRunningStartOrbot,
    };
  }

  /// Whether Orbot's proxy is up (see [findTor]).
  static Future<bool> torAvailable() async => await findTor() == null;

  /// Before talking to the server: if this vault goes through Tor ([tor],
  /// or its switch), finds Orbot's port. Orbot not running: the requests
  /// then fail as with no network (and wait in the queue). Another app
  /// under Orbot's name: refused, with an alarm.
  Future<void> _prepareTor(VaultSession session, {bool? tor, Uri? server}) async {
    final target = server ?? (session.extras[_configKey] == null ? null : _server(session));
    final via = tor ?? usesTor(session);
    if (!(via || (target != null && isOnion(target)))) return;
    final expected = session.extras[_torSignerKey] as String?;
    final problem = await findTor(expectedSigner: expected);
    if (problem == BackupAlarm.orbotMessage) {
      await _raise(session, Tx.orbot, 1);
      throw SyncSetupException(problem!);
    }
    if (problem == null && expected == null && session.isOpen) {
      final info = await orbot.query();
      if (info.signer != null) await session.putExtra(_torSignerKey, info.signer);
    }
  }

  /// An API client for [server] (an address, maybe with its pins), through
  /// Tor if [tor]; Tor is slower, so it waits longer.
  static SyncApi _api(Uri server, {required bool tor, Duration timeout = const Duration(seconds: 30)}) {
    final address = ServerAddress.fromUri(server);
    if (!goesThroughTor(address.uri, tor)) return SyncApi.forAddress(address, timeout: timeout);
    final port = torProxyPort;
    if (port == null) return SyncApi(address.uri, client: _NoTorClient(), timeout: timeout);
    return SyncApi.forAddress(address, proxyHost: torProxyHost, proxyPort: port, timeout: timeout * 3);
  }

  /// Whether this vault's server address carries the server's key (a pin):
  /// then a server with any other key is refused, whatever certificate it
  /// shows. Without one, any valid certificate for the address is accepted.
  static bool isPinned(VaultSession s) {
    final server = (s.extras[_configKey] as Map?)?['server'];
    if (server is! String) return false;
    try {
      return ServerAddress.parse(server).pinned;
    } on FormatException {
      return false;
    }
  }

  /// The server address as shown: without its pins.
  static String displayAddress(String server) {
    try {
      return ServerAddress.parse(server).uri.toString();
    } on FormatException {
      return server.split('#').first;
    }
  }

  /// One backup operation at a time per vault (automatic and manual runs,
  /// restores, starting over): they share the vault's progress journal.
  static final Expando<Future<void>> _queue = Expando();

  /// The vault's [fingerprint] at its last complete backup.
  static final Expando<String> _clean = Expando();

  static Future<T> _exclusive<T>(VaultSession s, Future<T> Function() op) {
    final previous = _queue[s] ?? Future<void>.value();
    final done = Completer<void>();
    _queue[s] = done.future;
    _operations[s] = (_operations[s] ?? 0) + 1;
    return previous.then((_) => op()).whenComplete(() {
      _operations[s] = _operations[s]! - 1;
      done.complete();
    });
  }

  /// How many of them run or wait.
  static final Expando<int> _operations = Expando();

  /// Runs [op], which brings something from the server into the vault. The
  /// vault can't finish closing while a write of its own waits for the
  /// server, and until then its keys are in memory: so a lock closes [api]
  /// at once, whatever the server or the line does.
  static Future<T> _untilLocked<T>(VaultSession s, SyncApi api, Future<T> Function() op) async {
    var locked = false;
    final done = s.onClosing(() {
      locked = true;
      api.close();
    });
    try {
      return await op();
    } on ApiClosedException {
      if (locked) throw VaultSession.lockedDuring('import');
      rethrow;
    } finally {
      done();
    }
  }

  /// Items, sizes, titles and edit times: what a backup has to catch up on.
  /// (Saving backup progress doesn't change it.)
  static String fingerprint(VaultSession s) => [
        for (final e in s.entries)
          '${e.item.id}:${e.item.updatedAt.millisecondsSinceEpoch}:${e.byteLength}:${e.item.title}',
      ].join('|');

  /// Whether nothing changed since the last complete backup of [s].
  static bool isBackedUp(VaultSession s) => _clean[s] == fingerprint(s);

  SyncStatus status(VaultSession session) {
    final extras = session.extras;
    final cfg = extras[_configKey] as Map?;
    if (cfg == null) return const SyncStatus();
    final last = extras[_lastKey] as Map?;
    return SyncStatus(
      server: cfg['server'] as String?,
      account: (cfg['identity'] as Map?)?['account'] as String?,
      lastBackup: last == null ? null : DateTime.tryParse(last['at'] as String? ?? ''),
      lastItemCount: (last?['items'] as int?) ?? 0,
    );
  }

  /// Checks and tidies an address as the user pasted it. A pin after it
  /// (`#pin=...`, see [ServerAddress]) is kept, in one form: the vault
  /// then holds the server to that key. A pin on a plain http:// address
  /// is refused: there is no certificate to check, so it would only look
  /// safer than it is (this includes http to 127.0.0.1, which tests use).
  static Uri normalizeServer(String input, {bool allowHttp = _allowHttp}) {
    var text = input.trim();
    if (text.isEmpty) throw SyncSetupException('Enter the server address.');
    if (!text.contains('://')) text = 'https://$text';
    final parsed = Uri.tryParse(text);
    if (parsed == null || parsed.host.isEmpty) throw SyncSetupException('That address is not valid.');
    final ServerAddress address;
    try {
      address = ServerAddress.fromUri(parsed);
    } on FormatException catch (e) {
      if (parsed.scheme == 'http' && parsed.fragment.startsWith('pin')) {
        throw SyncSetupException('A server key (#pin=...) needs an https:// address.');
      }
      throw SyncSetupException(parsed.fragment.startsWith('pin')
          ? 'The server key after #pin= is not valid. Copy the whole address again.'
          : 'That address is not valid (${e.message}).');
    }
    final uri = address.uri;
    // An onion service is end-to-end encrypted by Tor itself.
    if (uri.scheme == 'http' && !allowHttp && !_isLoopback(uri.host) && !uri.host.endsWith('.onion')) {
      throw SyncSetupException('Use an https:// address. Plain http:// would expose who you are talking to.');
    }
    if (uri.scheme != 'https' && uri.scheme != 'http') {
      throw SyncSetupException('The address must start with https://');
    }
    final tidy = uri.replace(path: uri.path.isEmpty ? '/' : uri.path);
    return Uri.parse(ServerAddress(tidy, address.pins).toString());
  }

  /// Shows a 32-byte recovery secret as 16 groups of four characters.
  static String formatRecoverySecret(Uint8List secret) {
    final h = hex(secret);
    return [for (var i = 0; i < h.length; i += 4) h.substring(i, i + 4)].join(' ');
  }

  /// A new 32-byte recovery secret. Show it ([formatRecoverySecret]) and
  /// have the user confirm it *before* calling [connect] with it, so an
  /// account never exists without a recovery secret the user has.
  static Uint8List newRecoverySecret() => randomBytes(32);

  /// Creates an account on [server] for this vault, using [recoverySecret],
  /// and stores the device's identity inside the vault. The recovery secret
  /// is never stored on the phone. Returns it formatted.
  Future<String> connect(
    VaultSession session, {
    required String server,
    String? invite,
    required Uint8List recoverySecret,
    bool? tor,
  }) async {
    final uri = normalizeServer(server);
    final viaTor = tor ?? usesTor(session);
    await _prepareTor(session, tor: viaTor, server: uri);
    final api = _api(uri, tor: viaTor, timeout: const Duration(seconds: 20));
    final code = (invite ?? '').trim().isEmpty ? null : invite!.trim();
    try {
      final (identity, secret) = await createAccount(api, invite: code, recoverySecret: recoverySecret);
      await session.putExtras({
        // The invite code is kept (inside the vault) for "start over", which
        // makes a new account on the same server. The recovery public key
        // (Stage 4d) is what an erase order is checked against.
        _configKey: {
          'server': uri.toString(),
          'identity': identity.toJson(),
          'invite': ?code,
          'rpk': hex(await recoveryPublicKey(secret)),
        },
        _torKey: viaTor ? true : null,
      });
      return formatRecoverySecret(secret);
    } on ApiException catch (e) {
      if (e.status == 403) throw SyncSetupException('The server refused that invite code.');
      throw SyncSetupException('The server answered with an error (${e.status}).');
    } on SyncSetupException {
      rethrow;
    } catch (e) {
      final cert = _certificateProblem(e);
      if (cert != null) throw cert;
      if (_isNetworkError(e)) {
        throw SyncSetupException('Could not reach the server. Check the address and your connection.', e);
      }
      // Anything else is a fault on our side; don't dress it up as a network problem.
      throw SyncSetupException(Tx.backupCouldNotBeSetUp(e.runtimeType), e);
    } finally {
      api.close();
    }
  }

  /// Parses a recovery code as shown by [formatRecoverySecret] (spaces and
  /// case don't matter). Null if it isn't one.
  static Uint8List? parseRecoverySecret(String text) {
    final h = text.replaceAll(RegExp(r'[\s-]'), '').toLowerCase();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(h)) return null;
    return Uint8List.fromList([for (var i = 0; i < 64; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
  }

  SyncIdentity _identity(VaultSession session) {
    final cfg = session.extras[_configKey] as Map?;
    if (cfg == null) throw SyncSetupException(Tx.backupIsNotSetUpFor);
    return SyncIdentity.fromJson(Map<String, dynamic>.from(cfg['identity'] as Map));
  }

  Uri _server(VaultSession session) => Uri.parse((session.extras[_configKey] as Map)['server'] as String);

  Future<SyncEngine> _engine(SyncApi api, SyncIdentity identity, VaultSession session) async {
    await useIdentity(api, identity);
    return SyncEngine.create(
      api: api,
      keys: await identity.keys(),
      journal: VaultJournalStore(session),
      retry: retry,
      sealTo: SealedSettings.readerKey(session),
    );
  }

  /// New phone (or a reinstalled app): finds the backup account [recoverySecret]
  /// opens on [server], registers this phone as a device, and restores every
  /// file into [session], streaming each straight into the vault. From
  /// then on this vault backs up to that account.
  Future<RestoreSummary> recoverInto(
    VaultSession session, {
    required String server,
    required Uint8List recoverySecret,
    DateTime? asOf,
    bool tor = false,
    void Function(int done, int total, String title)? onProgress,
  }) async {
    final uri = normalizeServer(server);
    await _prepareTor(session, tor: tor, server: uri);
    final api = _api(uri, tor: tor);
    try {
      final accounts = await findAccounts(api, recoverySecret);
      if (accounts.isEmpty) {
        throw SyncSetupException(Tx.noBackupOnThatServerOpens);
      }
      // One code opens one account: "start over" makes a new code for the
      // new account (since Stage 4a). If the server offers several, it
      // would be the server choosing which one comes back (an old one it
      // kept, say), so nothing is restored.
      if (accounts.length > 1) {
        throw SyncSetupException(Tx.thisRecoveryCodeOpensXBackups(accounts.length));
      }
      final identity = await recoverAccess(api, accounts.single, recoverySecret);
      await session.putExtras({
        _configKey: {'server': uri.toString(), 'identity': identity.toJson(), 'rpk': hex(await recoveryPublicKey(recoverySecret))},
        _torKey: tor ? true : null,
      });
      return await _untilLocked(session, api,
          () => _exclusive(session, () => _restore(api, identity, session, asOf: asOf, onProgress: onProgress)));
    } on ApiException catch (e) {
      throw SyncSetupException('The server answered with an error (${e.status}).', e);
    } on SyncSetupException {
      rethrow;
    } catch (e) {
      final cert = _certificateProblem(e);
      if (cert != null) throw cert;
      if (_isNetworkError(e)) throw SyncSetupException('Could not reach the server. Check the address and your connection.', e);
      rethrow;
    } finally {
      api.close();
    }
  }

  /// Restores files from this vault's backup that aren't in the vault (for
  /// example deleted by mistake), optionally as the backup was at [asOf],
  /// or ignoring what [excludeDevices] wrote.
  ///
  /// [ignoreRevoked]: also ignore everything written by phones that have
  /// been revoked (a phone that was taken), as the server lists them now.
  Future<RestoreSummary> restoreMissing(
    VaultSession session, {
    DateTime? asOf,
    Set<String> excludeDevices = const {},
    bool ignoreRevoked = false,
    void Function(int done, int total, String title)? onProgress,
  }) async {
    final identity = _identity(session);
    await _prepareTor(session);
    final api = _api(_server(session), tor: usesTor(session), timeout: const Duration(seconds: 30));
    try {
      return await _untilLocked(session, api, () => _exclusive(session, () async {
            final exclude = {...excludeDevices, if (ignoreRevoked) ...await _revoked(api, identity)};
            return _restore(api, identity, session, asOf: asOf, excludeDevices: exclude, onProgress: onProgress);
          }));
    } on IntegrityException catch (e, st) {
      return _alarmFor(session, e, st);
    } finally {
      api.close();
    }
  }

  /// The account's revoked phones (never this one).
  static Future<Set<String>> _revoked(SyncApi api, SyncIdentity identity) async {
    await useIdentity(api, identity);
    return {
      for (final d in await api.devices())
        if (d.revoked != null && d.id != identity.device) d.id,
    };
  }

  static const String _unreadableKey = 'sync.unreadable';

  /// How many records the backup's log held at the last restore that could
  /// not be read (see [RestoreSummary.unreadable]).
  static int unreadableAtRestore(VaultSession s) => (s.extras[_unreadableKey] as num?)?.toInt() ?? 0;

  Future<RestoreSummary> _restore(
    SyncApi api,
    SyncIdentity identity,
    VaultSession session, {
    DateTime? asOf,
    Set<String> excludeDevices = const {},
    void Function(int done, int total, String title)? onProgress,
  }) async {
    final engine = await _engine(api, identity, session);
    final live = await engine.liveFiles(asOf: asOf, excludeDevices: excludeDevices);
    final conflicts = engine.conflictedFiles;
    // What is current in the backup as it stands. A file restored as it
    // was at an earlier time, or without what a revoked phone did, is not:
    // the next backup sends it again, as a newer version of what was
    // restored, so the backup holds what the vault now holds.
    final filtered = asOf != null || excludeDevices.isNotEmpty;
    final currentNow = filtered ? {for (final f in await engine.liveFiles()) f.fileId: f.version} : null;
    final have = {for (final e in session.entries) e.item.id};
    final liveIds = {for (final f in live) f.fileId};
    var restored = 0, already = 0, sealedFiles = 0;
    final failed = <String>[];
    for (var i = 0; i < live.length; i++) {
      final f = live[i];
      // A preview comes back only when its original can't.
      final of = _previewOf(f.fileId);
      if (have.contains(f.fileId) || (of != null && (liveIds.contains(of) || have.contains(of)))) {
        already++;
        continue;
      }
      try {
        final m = await engine.manifestOf(f.manifestId);
        if (m.isSealed) {
          // Only the reader can open it.
          sealedFiles++;
          continue;
        }
        final meta = Map<String, dynamic>.from(m.meta);
        final title = meta['title'] as String? ?? f.fileId;
        onProgress?.call(i, live.length, title);
        // Marked as backed up already, in the same commit. Were the app
        // killed between the two, the next backup would send the file as a
        // new one, in conflict with the version it came from.
        await _import(engine, session, m, VaultItem.fromMap({...meta, 'id': f.fileId, 'content': null}), (entry) {
          final job = {
            'version': f.version,
            'parent': null,
            'size': m.size,
            'mac': m.mac,
            'meta': currentNow == null || currentNow[f.fileId] == f.version ? _metaFor(entry) : {'_requeue': true},
            'state': 'committed',
          };
          final j = (session.extras[VaultJournalStore.key] as Map?) ?? const {};
          return {
            VaultJournalStore.key: {...j, 'jobs': {...?(j['jobs'] as Map?), f.fileId: job}},
          };
        });
        restored++;
      } catch (e) {
        if (!session.isOpen || e is ApiClosedException) rethrow;
        failed.add(f.fileId);
      }
    }
    onProgress?.call(live.length, live.length, '');
    // Kept with the vault: a restore onto a new phone opens the vault
    // straight away, and the warning must still be there to read.
    final unreadable = engine.unreadableRecords;
    if (session.isOpen && unreadableAtRestore(session) != unreadable) {
      await session.putExtra(_unreadableKey, unreadable == 0 ? null : unreadable);
    }
    return RestoreSummary(restored, already, failed, unreadable: unreadable, conflicts: conflicts, sealed: sealedFiles);
  }

  /// Streams [m]'s content into the vault as [base] (a note's text goes in
  /// the item itself), each piece checked on the way, and [extras] with it
  /// ([VaultSession.importStream]).
  Future<void> _import(SyncEngine engine, VaultSession session, Manifest m, VaultItem base,
      [Map<String, Object?> Function(IndexEntry entry)? extras]) async {
    if (m.meta['kind'] == 'note') {
      final bytes = BytesBuilder(copy: false);
      await for (final part in engine.contentOf(m)) {
        bytes.add(part);
      }
      return session.upsertItem(base.copyWith(content: utf8.decode(bytes.takeBytes())), extras: extras);
    }
    final it = StreamIterator(engine.contentOf(m));
    var pending = Uint8List(0);
    Future<Uint8List> read(int max) async {
      if (pending.isEmpty) {
        if (!await it.moveNext()) return Uint8List(0);
        pending = it.current;
      }
      final n = pending.length < max ? pending.length : max;
      final out = Uint8List.sublistView(pending, 0, n);
      pending = Uint8List.sublistView(pending, n);
      return out;
    }

    try {
      await session.importStream(m.size, base.copyWith(fileSizeBytes: m.size), read, extras: extras);
    } finally {
      await it.cancel();
    }
  }

  /// Every file this vault's backup has seen, with its versions: the
  /// current one, older ones, and deleted files, as long as the server
  /// keeps them (see [freeUpSpace]). Newest change first.
  Future<List<BackupFileHistory>> history(
    VaultSession session, {
    void Function(int done, int total, String title)? onProgress,
  }) async {
    final identity = _identity(session);
    await _prepareTor(session);
    final api = _api(_server(session), tor: usesTor(session), timeout: const Duration(seconds: 30));
    try {
      return await _exclusive(session, () async {
        final engine = await _engine(api, identity, session);
        final all = await engine.history();
        final gone = (await api.missing([
          for (final vs in all.values)
            for (final v in vs) v.manifestId,
        ])).toSet();
        final out = <BackupFileHistory>[];
        var i = 0;
        for (final MapEntry(key: fileId, value: versions) in all.entries) {
          final here = session.entryById(fileId);
          var title = here?.item.title;
          if (title == null) {
            // Gone from the vault: the newest manifest still on the server.
            for (final v in versions.reversed) {
              if (gone.contains(v.manifestId)) continue;
              try {
                final m = await engine.manifestOf(v.manifestId);
                title = m.isSealed ? SealedSettings.placeholderTitle : m.meta['title'] as String?;
              } catch (_) {}
              if (title != null) break;
            }
          }
          onProgress?.call(i++, all.length, title ?? '');
          out.add(BackupFileHistory(fileId, title ?? 'Removed from the server', here != null, [
            for (final v in versions.reversed)
              BackupVersionInfo(v.version, v.manifestId, v.time, v.retired, v.deleted, !gone.contains(v.manifestId),
                  conflict: v.conflict),
          ]));
        }
        onProgress?.call(all.length, all.length, '');
        out.sort((a, b) => b.lastChange.compareTo(a.lastChange));
        return out;
      });
    } on ApiException catch (e) {
      throw SyncSetupException('The server answered with an error (${e.status}).', e);
    } on RollbackException catch (e, st) {
      return _alarmFor(session, e, st);
    } finally {
      api.close();
    }
  }

  /// Brings [version] of [file] back into the vault as a new item next to
  /// whatever is there, titled with the version's date. Returns that title.
  Future<String> restoreVersion(VaultSession session, BackupFileHistory file, BackupVersionInfo version) async {
    final identity = _identity(session);
    await _prepareTor(session);
    final api = _api(_server(session), tor: usesTor(session), timeout: const Duration(seconds: 30));
    try {
      return await _untilLocked(session, api, () => _exclusive(session, () async {
            final engine = await _engine(api, identity, session);
            final m = await engine.manifestOf(version.manifestId);
            if (m.isSealed) throw SealedItemsException(sealedFetchMessage);
            final meta = Map<String, dynamic>.from(m.meta);
            final t = version.time.toLocal();
            String two(int n) => n.toString().padLeft(2, '0');
            final title = '${meta['title'] ?? file.title} '
                '(${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}.${two(t.minute)})';
            final now = DateTime.now().toIso8601String();
            await _import(engine, session, m, VaultItem.fromMap({
              ...meta,
              'id': const Uuid().v4(),
              'title': title,
              'createdAt': now,
              'updatedAt': now,
              'content': null,
            }));
            return title;
          }));
    } on ApiException catch (e) {
      if (e.status == 404) throw SyncSetupException('That version is no longer on the server.', e);
      throw SyncSetupException('The server answered with an error (${e.status}).', e);
    } on IntegrityException catch (e) {
      throw SyncSetupException("That version didn't pass its integrity check, so it wasn't restored.", e);
    } finally {
      api.close();
    }
  }

  static const String retentionKey = 'sync.retention';

  /// How long replaced and deleted versions stay on the server before
  /// [freeUpSpace] may remove them (default 30 days).
  static int retentionDays(VaultSession s) => (s.extras[retentionKey] as int?) ?? 30;
  Future<void> setRetentionDays(VaultSession s, int days) => s.putExtra(retentionKey, days == 30 ? null : days);

  /// Deletes from the server what only versions replaced or deleted more
  /// than [retentionDays] ago needed. Needs the recovery code: the server
  /// keeps everything otherwise, so a taken phone can't erase the backup.
  ///
  /// [now]: for tests. The server dates pieces and changes to the day
  /// boundary after they happened (Stage 4b), so a version replaced today
  /// can go only from the next day (UTC), whatever the retention.
  Future<PruneReport> freeUpSpace(VaultSession session, Uint8List recoverySecret, {DateTime? now}) async {
    final identity = _identity(session);
    await _prepareTor(session);
    final api = _api(_server(session), tor: usesTor(session), timeout: const Duration(seconds: 30));
    try {
      return await _exclusive(session, () async {
        final rk = await RecoveryKeys.fromSecret(recoverySecret);
        final slot = await recoverySlot(api, identity.account, rk);
        await _noteRecoveryKey(session, rk.publicKey);
        final engine = await _engine(api, identity, session);
        return engine.prune(retention: Duration(days: retentionDays(session)), recovery: rk.signing, keyIndex: slot, now: now);
      });
    } on ApiException catch (e) {
      if (e.status == 401) throw SyncSetupException(Tx.thatRecoveryCodeDoesnTMatch, e);
      throw SyncSetupException('The server answered with an error (${e.status}).', e);
    } on RollbackException catch (e, st) {
      return _alarmFor(session, e, st);
    } on IntegrityException catch (e) {
      if (e.message.contains(Tx.recovery)) throw SyncSetupException(Tx.thatRecoveryCodeDoesnTMatch, e);
      throw SyncSetupException(Tx.theBackupSHistoryDidnT, e);
    } finally {
      api.close();
    }
  }

  /// "Remove from the backup now", for a file deleted from the vault and
  /// in the backup: its pieces (and its preview's) are deleted from the
  /// server at once, not at the next [freeUpSpace]. Pieces another file
  /// shares stay. Needs the recovery code, like every deletion.
  ///
  /// What it can't do, and the screen says so: a server that kept copies
  /// (its own backups, or one that doesn't really delete) may still have
  /// the encrypted pieces; and the backup's log, which is never pruned,
  /// still shows that something was saved and deleted, and when.
  Future<({int versions, int piecesDeleted})> removeNow(
    VaultSession session,
    BackupFileHistory file,
    Uint8List recoverySecret,
  ) async {
    if (session.entryById(file.fileId) != null) {
      throw SyncSetupException(Tx.thisFileIsStillInThe);
    }
    final identity = _identity(session);
    await _prepareTor(session);
    final api = _api(_server(session), tor: usesTor(session), timeout: const Duration(seconds: 30));
    try {
      return await _exclusive(session, () async {
        final rk = await RecoveryKeys.fromSecret(recoverySecret);
        final slot = await recoverySlot(api, identity.account, rk);
        await _noteRecoveryKey(session, rk.publicKey);
        final engine = await _engine(api, identity, session);
        var versions = 0, pieces = 0;
        for (final id in [file.fileId, if (_previewOf(file.fileId) == null) previewId(file.fileId)]) {
          try {
            final r = await engine.removeFile(id, recovery: rk.signing, keyIndex: slot);
            versions += r.versions;
            pieces += r.piecesDeleted;
          } on StateError catch (e) {
            if (id != file.fileId) continue; // no preview, or not deleted: left alone
            if ('$e'.contains('still current')) {
              throw SyncSetupException(Tx.theBackupStillHasThisFile, e);
            }
            rethrow;
          }
        }
        return (versions: versions, piecesDeleted: pieces);
      });
    } on ApiException catch (e) {
      if (e.status == 401) throw SyncSetupException(Tx.thatRecoveryCodeDoesnTMatch, e);
      throw SyncSetupException('The server answered with an error (${e.status}).', e);
    } on RollbackException catch (e, st) {
      return _alarmFor(session, e, st);
    } on IntegrityException catch (e) {
      if (e.message.contains(Tx.recovery)) throw SyncSetupException(Tx.thatRecoveryCodeDoesnTMatch, e);
      throw SyncSetupException(Tx.theBackupSHistoryDidnT, e);
    } finally {
      api.close();
    }
  }

  /// The backup account's devices, this phone marked.
  Future<List<BackupDevice>> devices(VaultSession session) async {
    final identity = _identity(session);
    await _prepareTor(session);
    final api = _api(_server(session), tor: usesTor(session), timeout: const Duration(seconds: 20));
    try {
      await useIdentity(api, identity);
      final rows = await api.devices();
      // Each phone's receipt key, from its own checked records in the log.
      var keys = <String, Uint8List>{};
      final readers = <String>{};
      try {
        final engine = await _engine(api, identity, session);
        keys = await engine.receiptKeys();
        final rpk = recoveryPublicKeyOf(session);
        if (rpk != null) {
          for (final r in await engine.readerAnnouncements()) {
            if (await ReaderAnnouncement.verify(r.bytes, recoveryPublicKey: rpk, account: identity.account) != null) {
              readers.add(r.device);
            }
          }
        }
      } on IntegrityException {
        // A history that fails its checks: no key is trusted from it.
      }
      final out = <BackupDevice>[];
      for (final d in rows) {
        final key = keys[d.id];
        out.add(BackupDevice(
          d.id,
          d.created,
          d.revoked,
          d.id == identity.device,
          restricted: d.state == 'restricted',
          revokeBy: d.revokeBy,
          lastSent: d.lastSent,
          canRestrict: d.state != null,
          order: d.order,
          receiptKey: key,
          serverErases: d.state != null,
          eraseStatus: await _eraseStatus(identity.account, d.id, d.order, key),
          isReader: readers.contains(d.id) && d.id != identity.device,
        ));
      }
      return out;
    } finally {
      api.close();
    }
  }

  // ── Sealed mode (docs/SEALED_DESIGN.md) ──

  static final String sealedFetchMessage = Tx.thisItemIsSealedItsFull;

  /// At each online backup: the newest reader-key announcement in the log
  /// that the recovery public key this vault holds signed. One that would
  /// change what this vault does (a new key, or "off") is offered to the
  /// owner ([SealedSettings.offer]); nothing changes until confirmed
  /// ([acceptReaderKey]). Without the recovery public key nothing is read.
  Future<void> _noticeReaderKey(VaultSession s, SyncEngine engine, SyncIdentity identity) async {
    final rpk = recoveryPublicKeyOf(s);
    if (rpk == null) return;
    final cur = await engine.currentReaderKey(recoveryPublicKey: rpk, account: identity.account);
    if (cur == null) return;
    final a = cur.announcement;
    final mine = SealedSettings.config(s);
    final pubNow = mine?['pub'];
    final same = a.on ? pubNow == hex(a.publicKey) : mine == null;
    if (same) {
      if (SealedSettings.offer(s) != null) await s.putExtra(SealedSettings.offerKey, null);
      return;
    }
    final issued = a.issued.toIso8601String();
    if (s.extras[SealedSettings.declinedKey] == issued) return;
    final offer = {
      'on': a.on,
      if (a.on) 'pub': hex(a.publicKey),
      if (a.on) 'fp': await readerFingerprint(a.publicKey),
      'issued': issued,
      'device': cur.device,
    };
    if (jsonEncode(SealedSettings.offer(s)) == jsonEncode(offer)) return;
    await s.putExtra(SealedSettings.offerKey, offer);
  }

  /// The owner confirmed the offered reader key (they compared its
  /// fingerprint with the reader's). On: from now on everything is sealed
  /// to it; if this vault backed anything up before, "Start over" is still
  /// needed, and nothing is released until it is done (what the account
  /// holds now stays readable with this phone's keys). Off: new backups are
  /// readable by this phone's keys again; what was sealed stays sealed.
  Future<void> acceptReaderKey(VaultSession s) async {
    final o = SealedSettings.offer(s);
    if (o == null) return;
    if (o['on'] == true) {
      final jobs = (((await VaultJournalStore(s).load())['jobs'] as Map?) ?? const {});
      await s.putExtras({
        SealedSettings.configKey: {
          'pub': o['pub'],
          'fp': o['fp'],
          'since': DateTime.now().toUtc().toIso8601String(),
          if (jobs.isNotEmpty) 'startOver': true,
        },
        SealedSettings.offerKey: null,
      });
    } else {
      await s.putExtras({SealedSettings.configKey: null, SealedSettings.offerKey: null});
    }
  }

  /// The owner declined the offer: it is not offered again (a newer
  /// announcement is).
  Future<void> declineReaderKey(VaultSession s) async {
    final o = SealedSettings.offer(s);
    if (o == null) return;
    await s.putExtras({SealedSettings.declinedKey: o['issued'], SealedSettings.offerKey: null});
  }

  // ── Remote erase (Stage 4d) ──

  static Future<OrderStatus> _eraseStatus(String account, String device, ServerOrder? o, Uint8List? key) async {
    if (o == null) return OrderStatus.none;
    if (o.cancelled != null) return OrderStatus.cancelled;
    final r = o.receipt;
    if (r != null) {
      if (key == null) return OrderStatus.badReceipt;
      try {
        final ok = await EraseReceipt.parse(r).verify(receiptPublicKey: key, account: account, device: device, orderId: o.id);
        return ok ? OrderStatus.confirmed : OrderStatus.badReceipt;
      } on FormatException {
        return OrderStatus.badReceipt;
      }
    }
    return o.delivered != null ? OrderStatus.delivered : OrderStatus.ordered;
  }

  /// How long an order stays valid (the last day it can act is shown).
  static const int orderValidDays = 365;

  static final String _eraseKey = Tx.syncErase;
  static const String _receiptKey = 'sync.receipt';

  /// This phone's own remote-erase settings (kept in the vault, handed to
  /// the locked queue when it is armed).
  static EraseSettings eraseSettings(VaultSession s) => EraseSettings.fromJson(s.extras[_eraseKey]);
  Future<void> setEraseSettings(VaultSession s, EraseSettings e) => s.putExtra(_eraseKey, e.toJson());

  /// The recovery public key this phone checks erase orders against, or
  /// null: it is only ever taken while the phone holds the recovery code
  /// and the server has accepted it (connect, restore, start over, any
  /// code prompt), never from the server.
  static Uint8List? recoveryPublicKeyOf(VaultSession s) {
    final v = (s.extras[_configKey] as Map?)?['rpk'] as String?;
    return v == null ? null : unhex(v);
  }

  /// Whether this phone can be erased by an order: it holds the recovery
  /// public key, and "This phone cannot be erased remotely" is off.
  static bool erasable(VaultSession s) => recoveryPublicKeyOf(s) != null && !eraseSettings(s).notErasable;

  /// Whether to ask, once, inside the vault, for the recovery code, so
  /// that this phone can be erased remotely (backup set up before Stage
  /// 4d, or on another phone's code path that never typed it here).
  static bool recoveryKeyPromptDue(VaultSession s) =>
      s.extras[_configKey] is Map && recoveryPublicKeyOf(s) == null && eraseSettings(s).promptSeen != true;

  Future<void> recoveryKeyPromptSeen(VaultSession s) => setEraseSettings(s, eraseSettings(s).copyWith(promptSeen: true));

  Future<void> _noteRecoveryKey(VaultSession s, Uint8List pub) async {
    if (!s.isOpen) return;
    final cfg = Map<String, dynamic>.from((s.extras[_configKey] as Map?) ?? const {});
    if (cfg.isEmpty || cfg['rpk'] == hex(pub)) return;
    cfg['rpk'] = hex(pub);
    await s.putExtra(_configKey, cfg);
  }

  /// The "type your code once" prompt: checks [recoverySecret] against
  /// this vault's backup account on the server, and keeps its public key.
  Future<void> captureRecoveryKey(VaultSession session, Uint8List recoverySecret) async {
    final identity = _identity(session);
    await _prepareTor(session);
    final api = _api(_server(session), tor: usesTor(session), timeout: const Duration(seconds: 20));
    try {
      final rk = await RecoveryKeys.fromSecret(recoverySecret);
      await recoverySlot(api, identity.account, rk);
      await _noteRecoveryKey(session, rk.publicKey);
    } on ApiException catch (e) {
      if (e.status == 401) throw SyncSetupException(Tx.thatRecoveryCodeDoesnTMatch, e);
      rethrow;
    } on IntegrityException catch (e) {
      throw SyncSetupException(Tx.thatRecoveryCodeDoesnTMatch, e);
    } finally {
      api.close();
    }
  }

  /// This phone's erase-receipt key: made once, kept in the vault; its
  /// public key goes into the backup log once ([_publishReceiptKey]).
  Future<(Uint8List seed, Uint8List pub)> _receiptKeyOf(VaultSession s) async {
    final r = Map<String, dynamic>.from((s.extras[_receiptKey] as Map?) ?? const {});
    final seed = r['seed'] as String?;
    if (seed != null) return (unhex(seed), await ReceiptKey.publicKeyOf(unhex(seed)));
    final (newSeed, pub) = await ReceiptKey.generate();
    await s.putExtra(_receiptKey, {'seed': hex(newSeed)});
    return (newSeed, pub);
  }

  /// An erase order for another phone of the account, newer than any seen
  /// here: said inside the vault ([BackupAlarm] `erase-ordered`). Asked once
  /// per unlock.
  Future<void> _noticeOrders(VaultSession s, SyncApi api) async {
    if (_ordersChecked[s] == true) return;
    _ordersChecked[s] = true;
    final List<ServerDevice> rows;
    try {
      rows = await api.devices();
    } on ApiException catch (e) {
      // This phone revoked (or being revoked): the backup's own handling
      // (an order may wait for it). Anything else: next time.
      if (e.status == 410 || _restrictedAnswer(e)) rethrow;
      _ordersChecked[s] = false;
      return;
    }
    final me = _identity(s).device;
    final seen = Set<String>.from((s.extras['$_eraseKey.seen'] as List?) ?? const []);
    final fresh = [for (final d in rows) if (d.id != me && d.order != null && !seen.contains(d.order!.id)) d.order!.id];
    if (fresh.isEmpty) return;
    await _raise(s, Tx.eraseOrdered, fresh.length);
    await s.putExtra('$_eraseKey.seen', [...seen, ...fresh]);
  }

  final Expando<bool> _ordersChecked = Expando();

  /// Writes this phone's receipt public key into its log records, once; or,
  /// with "cannot be erased remotely" turned on after it was written, an
  /// empty one, so that the other phones see it can't be erased (and offer
  /// no order). Turned off again, the key is written again.
  Future<void> _publishReceiptKey(VaultSession s, SyncEngine engine) async {
    final had = Map<String, dynamic>.from((s.extras[_receiptKey] as Map?) ?? const {});
    if (!erasable(s)) {
      final was = had['published'] as String?;
      if (was == null || was.isEmpty) return;
      await engine.publishReceiptKey(Uint8List(0));
      await s.putExtra(_receiptKey, {...had, 'published': ''});
      return;
    }
    final (_, pub) = await _receiptKeyOf(s);
    final r = Map<String, dynamic>.from((s.extras[_receiptKey] as Map?) ?? const {});
    if (r['published'] == hex(pub)) return;
    await engine.publishReceiptKey(pub);
    await s.putExtra(_receiptKey, {...r, 'published': hex(pub)});
  }

  /// Stage 4d: carries out [choices] for other phones of the backup
  /// account (never this one) with the recovery code: revoked at once, or
  /// once they have sent what they hold. Keep changes nothing. A server
  /// older than Stage 4d can only revoke at once: then nothing is done and
  /// [RestrictUnsupported] is thrown, for the caller to offer that.
  ///
  /// [erase] (Stage 4d): the phones, among those revoked, also ordered
  /// erased: an order signed with the recovery code, valid
  /// [orderValidDays] days, that each receives at its next check-in once
  /// revoked.
  Future<void> applyChoices(VaultSession session, Uint8List recoverySecret, Map<String, PhoneChoice> choices,
      {Set<String> erase = const {}}) async {
    final identity = _identity(session);
    final ordered = {
      for (final e in choices.entries)
        if (erase.contains(e.key) && e.key != identity.device && e.value != PhoneChoice.keep) e.key: e.value,
    };
    final now = [
      for (final e in choices.entries)
        if (e.value == PhoneChoice.revokeNow && e.key != identity.device && !ordered.containsKey(e.key)) e.key,
    ];
    final later = [
      for (final e in choices.entries)
        if (e.value == PhoneChoice.revokeAfterSending && e.key != identity.device && !ordered.containsKey(e.key)) e.key,
    ];
    if (now.isEmpty && later.isEmpty && ordered.isEmpty) return;
    await _prepareTor(session);
    final api = _api(_server(session), tor: usesTor(session), timeout: const Duration(seconds: 20));
    try {
      for (final e in ordered.entries) {
        final EraseOrder made;
        try {
          made = await orderDevice(api, identity.account, recoverySecret, e.key,
              mode: e.value == PhoneChoice.revokeNow ? OrderMode.now : OrderMode.afterDrain, validDays: orderValidDays);
        } on ApiException catch (x) {
          if (x.status == 404 || x.status == 405) throw EraseUnsupported(x);
          rethrow;
        }
        // Made here: this phone is not warned about its own order.
        final seen = List<String>.from((session.extras['$_eraseKey.seen'] as List?) ?? const []);
        await session.putExtra('$_eraseKey.seen', [...seen, made.orderId]);
      }
      if (later.isNotEmpty) {
        try {
          await restrictDevices(api, identity.account, recoverySecret, later);
        } on ApiException catch (e) {
          if (e.status == 404 || e.status == 405) throw RestrictUnsupported(e);
          rethrow;
        }
      }
      if (now.isNotEmpty) await revokeDevices(api, identity.account, recoverySecret, now);
      await _noteRecoveryKey(session, await recoveryPublicKey(recoverySecret));
    } on ApiException catch (e) {
      if (e.status == 401) throw SyncSetupException(Tx.thatRecoveryCodeDoesnTMatch, e);
      rethrow;
    } on IntegrityException catch (e) {
      throw SyncSetupException(Tx.thatRecoveryCodeDoesnTMatch, e);
    } finally {
      api.close();
    }
  }

  /// Revokes [deviceIds] (never this phone) with the recovery code.
  Future<void> revoke(VaultSession session, Uint8List recoverySecret, Iterable<String> deviceIds) async {
    final identity = _identity(session);
    final others = deviceIds.where((d) => d != identity.device).toList();
    await _prepareTor(session);
    final api = _api(_server(session), tor: usesTor(session), timeout: const Duration(seconds: 20));
    try {
      await revokeDevices(api, identity.account, recoverySecret, others);
      await _noteRecoveryKey(session, await recoveryPublicKey(recoverySecret));
    } on ApiException catch (e) {
      if (e.status == 401) throw SyncSetupException(Tx.thatRecoveryCodeDoesnTMatch, e);
      rethrow;
    } on IntegrityException catch (e) {
      throw SyncSetupException(Tx.thatRecoveryCodeDoesnTMatch, e);
    } finally {
      api.close();
    }
  }

  /// After a phone was taken, or to replace a recovery code that may have
  /// leaked: real key rotation. A fresh account with keys the old phone
  /// and the old code never had (new sync keys, a new device key and the
  /// new recovery code [newSecret], which the user has written down and
  /// confirmed first), everything in the vault uploaded again under them,
  /// and the old account, which the taken phone could reach, closed and
  /// emptied with [oldSecret]. After it, the old code and the old keys open
  /// nothing on the server (if it really deletes; see THREAT_MODEL).
  ///
  /// In order, so that nothing is lost:
  /// 1. The old code is checked against the old account.
  /// 2. Files the backup holds that aren't in the vault are brought back
  ///    into the vault first, except what revoked phones wrote (a taken
  ///    phone's changes are not trusted). Files only the old backup holds
  ///    that revoked phones wrote would then be deleted with the old
  ///    account, so unless the caller decided ([revokedFiles]), this stops
  ///    with [StartOverLeavesFiles] before anything else changes. If the old
  ///    history fails its checks, nothing can be brought back from it, and
  ///    unless the caller passed [withoutOldHistory] this stops with
  ///    [StartOverOldHistoryUnchecked]. Then, without [newSecret], it stops
  ///    with [StartOverNeedsNewCode]. Decisions are kept with the run, so a
  ///    resumed run doesn't ask again.
  /// 3. The new account is made and everything uploaded, originals too
  ///    (none wait for Wi-Fi).
  /// 4. The new backup is checked complete: every item of the vault is
  ///    current there, at the version this phone sent, with its manifest
  ///    and all its pieces on the server. If not, the old account is kept
  ///    and this throws; running it again finishes.
  /// 5. Only then is the old account closed.
  ///
  /// An interrupted run is picked up where it stopped ([startOverPending]).
  /// Before Stage 4a a run interrupted after step 1 but before the new
  /// account existed went on to back up to the old account and then close
  /// it, emptying the only backup; and the new account kept the old code.
  Future<StartOverSummary> startOver(
    VaultSession session,
    Uint8List oldSecret, {
    Uint8List? newSecret,
    String? invite,
    RevokedFiles? revokedFiles,
    bool withoutOldHistory = false,
    void Function(int done, int total, String title)? onProgress,
  }) async {
    // The new account needs every original, and some are only in the old
    // one: they must be on the phone before it can be closed.
    final sealedNow = sealedCount(session);
    if (sealedNow > 0) {
      throw SealedItemsException(Tx.xXSealedOnlyTheReader(sealedNow, sealedNow == 1 ? 'item is' : 'items are', sealedNow == 1 ? 'it' : 'them', sealedNow == 1 ? 'it' : 'them'));
    }
    final released = releasedCount(session);
    if (released > 0) throw ReleasedItemsException(released, 'starting over');
    final server = _server(session);
    await _prepareTor(session);
    final api = _api(server, tor: usesTor(session), timeout: const Duration(seconds: 20));
    try {
      var old = (session.extras[_retireKey] as Map?)?['account'] as String?;
      final resuming = old != null;
      old ??= _identity(session).account;
      var oldClosed = false;
      try {
        // Check the code against the old account before anything changes.
        await recoverySlot(api, old, await RecoveryKeys.fromSecret(oldSecret));
      } on ApiException catch (e) {
        if (e.status == 401) throw SyncSetupException(Tx.thatRecoveryCodeDoesnTMatch, e);
        if (e.status != 404 || !resuming) rethrow;
        oldClosed = true; // closed by the earlier run, just before it stopped
      } on IntegrityException catch (e) {
        throw SyncSetupException(Tx.thatRecoveryCodeDoesnTMatch, e);
      }
      // Decisions an earlier run of this start over already took.
      final kept = Map<String, dynamic>.from((session.extras[_retireKey] as Map?) ?? const {});
      revokedFiles ??= switch (kept['revoked']) {
        'bring' => RevokedFiles.bringBack,
        'leave' => RevokedFiles.leave,
        _ => null,
      };
      withoutOldHistory = withoutOldHistory || kept['noHistory'] == true;
      var broughtBack = 0;
      var oldHistoryChecked = true;
      var leftBehind = 0;
      if (!oldClosed && status(session).account == old) {
        // Still on the old account (first run, or an earlier one stopped
        // before the new account existed).
        final cur = _identity(session);
        try {
          await _exclusive(session, () async {
            final exclude = revokedFiles == RevokedFiles.bringBack ? const <String>{} : await _revoked(api, cur);
            final r = await _restore(api, cur, session, excludeDevices: exclude);
            broughtBack = r.restored;
            if (r.failed.isNotEmpty) {
              throw SyncSetupException(Tx.xXInTheBackupCould(r.failed.length, r.failed.length == 1 ? 'file' : 'files'));
            }
            // What would go with the old account: files current in it, as
            // anyone wrote them, still not in the vault.
            leftBehind = await _onlyInBackup(api, cur, session);
          });
        } on IntegrityException catch (e) {
          // The old history fails its checks (rolled back, or altered):
          // nothing can be taken from it. Closing it loses whatever only it
          // holds, so that is the user's decision, asked before anything.
          if (!withoutOldHistory) throw StartOverOldHistoryUnchecked(e);
          oldHistoryChecked = false;
        }
        if (leftBehind > 0 && revokedFiles == null) throw StartOverLeavesFiles(leftBehind);
        if (newSecret == null) throw const StartOverNeedsNewCode();
        if (_sameBytes(newSecret, oldSecret)) {
          throw SyncSetupException(Tx.theNewRecoveryCodeMustBe);
        }
        await session.putExtra(_retireKey, {
          'account': old,
          if (revokedFiles != null) 'revoked': revokedFiles == RevokedFiles.bringBack ? 'bring' : 'leave',
          if (!oldHistoryChecked) 'noHistory': true,
          if (leftBehind > 0) 'leftBehind': leftBehind,
        });
      } else {
        leftBehind = (kept['leftBehind'] as int?) ?? 0;
        oldHistoryChecked = kept['noHistory'] != true;
      }
      if (status(session).account == old) {
        // The new account doesn't exist yet.
        if (newSecret == null) throw const StartOverNeedsNewCode();
        if (_sameBytes(newSecret, oldSecret)) {
          throw SyncSetupException(Tx.theNewRecoveryCodeMustBe);
        }
        // The upload queue and its login belong to the old account.
        await _queueTurn(() async {
          if (await _queueIsMine(session)) await outbox.stop();
          await _note(session, (c) {
            c
              ..remove('arm')
              ..remove('revoke');
            _forgetRefused(c);
          });
        });
        // The new account needs the server's invite code, if it asks for
        // one: the one given, or the one kept when this vault connected.
        // (Before v3.4 none was passed, so on a server that needs one,
        // starting over always failed here.)
        final keptInvite = (session.extras[_configKey] as Map?)?['invite'] as String?;
        try {
          await connect(session, server: server.toString(), invite: invite ?? keptInvite, recoverySecret: newSecret);
        } on SyncSetupException catch (e) {
          if (e.message.contains('invite')) {
            throw SyncSetupException(Tx.theServerNeedsAnInviteCode, e);
          }
          rethrow;
        }
        await session.putExtras({VaultJournalStore.key: null, _lastKey: null});
      }
      final summary = await backupAll(session, onProgress: onProgress, holdForWifi: false);
      final missing = await _incomplete(session);
      if (missing > 0) {
        throw SyncSetupException(Tx.theNewBackupIsStillMissing(missing, missing == 1 ? 'item' : 'items'));
      }
      if (!oldClosed) {
        try {
          await closeAccount(api, old, oldSecret);
        } on ApiException catch (e) {
          if (e.status != 404) rethrow; // 404: already closed
        }
      }
      await session.putExtra(_retireKey, null);
      // Sealed mode: the old account, readable with this phone's keys, is
      // closed; what is in the new one is sealed. Releasing may begin.
      final sc = SealedSettings.config(session);
      if (sc != null && sc['startOver'] == true) {
        sc.remove('startOver');
        await session.putExtra(SealedSettings.configKey, sc);
      }
      return StartOverSummary(summary, broughtBack, oldHistoryChecked, leftBehind: leftBehind);
    } finally {
      api.close();
    }
  }

  /// How many files are current in [identity]'s backup (whoever wrote
  /// them) but not in the vault. A preview counts only while neither its
  /// original nor the item it previews is there, as a restore would see it.
  Future<int> _onlyInBackup(SyncApi api, SyncIdentity identity, VaultSession session) async {
    final engine = await _engine(api, identity, session);
    final live = {for (final f in await engine.liveFiles()) f.fileId};
    final have = {for (final e in session.entries) e.item.id};
    var n = 0;
    for (final id in live) {
      if (have.contains(id)) continue;
      final of = _previewOf(id);
      if (of != null && (live.contains(of) || have.contains(of))) continue;
      n++;
    }
    return n;
  }

  /// How many of the vault's items the backup doesn't hold in full at the
  /// version this phone last sent: not current there, or a manifest or a
  /// piece missing on the server. Reads the log and every manifest. Each
  /// such item is marked to be sent again by the next backup.
  Future<int> _incomplete(VaultSession session) async {
    final identity = _identity(session);
    await _prepareTor(session);
    final api = _api(_server(session), tor: usesTor(session), timeout: const Duration(seconds: 30));
    try {
      return await _exclusive(session, () async {
        final engine = await _engine(api, identity, session);
        final live = {for (final f in await engine.liveFiles()) f.fileId: f};
        final journal = VaultJournalStore(session);
        final j = await journal.load();
        final jobs = ((j['jobs'] as Map?) ?? {}).cast<String, dynamic>();
        final incomplete = <String>[];
        for (final e in session.entries) {
          final f = live[e.item.id];
          final job = jobs[e.item.id] as Map?;
          if (f == null || job == null || job['state'] != 'committed' || job['version'] != f.version) {
            incomplete.add(e.item.id);
            continue;
          }
          try {
            final m = await engine.manifestOf(f.manifestId);
            if ((await api.missing([for (final p in m.pieces) p.$1])).isNotEmpty) incomplete.add(e.item.id);
          } on ApiException catch (x) {
            if (x.status != 404) rethrow;
            incomplete.add(e.item.id);
          } on IntegrityException {
            incomplete.add(e.item.id);
          }
        }
        for (final id in incomplete) {
          final job = jobs[id] as Map?;
          if (job != null && job['state'] == 'committed') job['meta'] = {'_requeue': true};
        }
        if (incomplete.isNotEmpty) await journal.save(j);
        return incomplete.length;
      });
    } finally {
      api.close();
    }
  }

  static bool _sameBytes(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a[i] ^ b[i];
    }
    return d == 0;
  }

  static const String _retireKey = 'sync.retire';

  /// An interrupted "start over" is waiting to finish (its old account
  /// still open).
  bool startOverPending(VaultSession session) => session.extras[_retireKey] != null;

  /// Whether this vault kept the server's invite code when it connected
  /// (since v3.4), so "start over" can make its new account without asking.
  static bool hasInvite(VaultSession s) => ((s.extras[_configKey] as Map?)?['invite'] as String?) != null;

  /// Whether [startOver] needs a new recovery code: always, unless an
  /// earlier attempt already made the new account.
  bool startOverNeedsNewCode(VaultSession session) {
    final old = (session.extras[_retireKey] as Map?)?['account'] as String?;
    return old == null || status(session).account == old;
  }

  /// Forgets the backup account on this phone. Nothing on the server is
  /// deleted.
  ///
  /// The upload queue and the login it kept go too: left behind, the phone
  /// would go on sending to an account this vault says it has forgotten.
  /// The login is also turned off on the server if it can be reached now;
  /// if not, it stays valid there until it expires, but nothing on this
  /// phone holds it any more.
  Future<void> disconnect(VaultSession session) async {
    // Forgetting the account would leave this phone no way to fetch the
    // originals only the backup holds (only the recovery code could).
    // Sealed items can't be fetched by this phone anyway: they stay listed
    // as sealed, and the reader can still open them.
    final released = fetchableCount(session);
    if (released > 0) throw ReleasedItemsException(released, 'disconnecting');
    Future<void> stopMine() async {
      if (await _queueIsMine(session)) await outbox.stop();
    }

    await _queueTurn(stopMine);
    final c = _locked(session);
    if (c['arm'] != null || c['revoke'] == true) {
      final cfg = session.extras[_configKey] as Map?;
      if (cfg != null) {
        try {
          await _prepareTor(session);
        } catch (_) {
          // Not through another app: the login just stays until it expires.
        }
        final api = _api(Uri.parse(cfg['server'] as String), tor: usesTor(session), timeout: const Duration(seconds: 8));
        try {
          await useIdentity(api, SyncIdentity.fromJson(Map<String, dynamic>.from(cfg['identity'] as Map)));
          await api.revokeUploadTokens();
          // Stage 4d: and the order-only login it listened with.
          try {
            await api.revokeOrderTokens();
          } on ApiException catch (_) {
            // A server older than Stage 4d has none.
          }
        } catch (_) {
          // No connection: see above.
        } finally {
          api.close();
        }
      }
    }
    await _queueTurn(() async {
      // Again: a backup that was running may have set it up meanwhile. After
      // this it can't: it finds the account gone.
      await stopMine();
      await _note(session, (c) {
        c
          ..remove('arm')
          ..remove('revoke')
          ..remove('listen')
          ..remove('listenUntil')
          ..remove('listenUnsupported')
          ..remove('upload');
        _forgetRefused(c);
      }, also: {
        VaultJournalStore.key: null,
        _lastKey: null,
        _configKey: null,
        // The reader key belongs to that account's backup.
        SealedSettings.configKey: null,
        SealedSettings.offerKey: null,
        SealedSettings.declinedKey: null,
      });
    });
  }

  /// The metadata backup sends for [entry] (and keeps in its journal):
  /// what a check of the backup must compare against.
  static Map<String, dynamic> metaFor(IndexEntry entry) => _metaFor(entry);

  /// What a restore needs to rebuild the item, minus its content.
  static Map<String, dynamic> _metaFor(IndexEntry entry) {
    final VaultItem item = entry.item;
    final map = item.toMap()
      ..remove('content')
      ..remove('thumbnailBase64')
      ..remove(Tx.encryptedfilepath)
      ..remove(Tx.isdecoy);
    // By what the entry is, not by whether its key is there: a file whose
    // key is missing is still a file, never an empty note.
    map['kind'] = entry.isFile ? 'file' : 'note';
    map['mime'] = item.mimeType;
    return map;
  }

  /// Backs up every item in the open vault: new and changed items are
  /// uploaded, unchanged ones are skipped, and items deleted from the vault
  /// are marked deleted on the server.
  ///
  /// [offline]: the phone knows there's no network. Then nothing is tried;
  /// if this vault uploads while locked, what's left goes into the queue.
  ///
  /// A server that rolled back history, or holds junk it won't replace,
  /// raises an [alarm] and throws [SyncSetupException] with what to do;
  /// junk it did replace raises an alarm and the backup completes.
  ///
  /// [holdForWifi]: false sends originals even when they would wait for
  /// Wi-Fi ("start over" must leave nothing behind).
  Future<BackupSummary> backupAll(
    VaultSession session, {
    void Function(int done, int total, String title)? onProgress,
    bool offline = false,
    bool holdForWifi = true,
  }) =>
      _exclusive(session, () async {
        final before = fingerprint(session);
        try {
          final summary =
              await _backupAll(session, onProgress: onProgress, offline: offline, holdForWifi: holdForWifi);
          _clean[session] = before;
          return summary;
        } on IntegrityException catch (e, st) {
          return _alarmFor(session, e, st);
        }
      });

  Future<BackupSummary> _backupAll(
    VaultSession session, {
    void Function(int done, int total, String title)? onProgress,
    bool offline = false,
    bool holdForWifi = true,
  }) async {
    final cfg = session.extras[_configKey] as Map?;
    if (cfg == null) throw SyncSetupException(Tx.backupIsNotSetUpFor);
    final identity = SyncIdentity.fromJson(Map<String, dynamic>.from(cfg['identity'] as Map));
    if (!offline) await _prepareTor(session);
    final api = _api(Uri.parse(cfg['server'] as String), tor: usesTor(session));
    final clock = Stopwatch()..start();
    final journal = VaultJournalStore(session);
    final keys = await identity.keys();
    try {
      if (offline) throw const SocketException('no network');
      await useIdentity(api, identity);
      final engine = await SyncEngine.create(
          api: api, keys: keys, journal: journal, retry: retry, sealTo: SealedSettings.readerKey(session));
      // What was queued for the locked phone goes first, and what arrived
      // of it is settled, before anything is sent directly (the server
      // takes each phone's records in order).
      await _settleQueue(session, api, engine, journal);
      await _keepArmed(session, api, cfg['server'] as String);
      try {
        await _publishReceiptKey(session, engine);
        await _noticeOrders(session, api);
        await _noticeReaderKey(session, engine, identity);
      } catch (e) {
        if (!isTransient(e)) rethrow; // tried again at the next backup
      }
      final summary = await _run(session, engine, journal, clock, api, onProgress: onProgress, holdForWifi: holdForWifi);
      await _noteManifests(session, engine, journal);
      ({int released, int bytes, int fetched}) kept = (released: 0, bytes: 0, fetched: 0);
      try {
        kept = await _untilLocked(session, api, () => _keepLess(session, engine, keys));
      } on IntegrityException {
        rethrow;
      } catch (e) {
        // The backup itself went through. A connection lost during the
        // pass only ends the pass; anything else is reported as usual.
        if (!isTransient(e) || !session.isOpen) {
          if (engine.junkPieces.isNotEmpty) await _raise(session, 'junk', engine.junkPieces.length);
          rethrow;
        }
      }
      if (engine.junkPieces.isNotEmpty) await _raise(session, 'junk', engine.junkPieces.length);
      return summary._withKeep(kept);
    } catch (e) {
      // Stage 4d: revoked (410), or allowed only to finish sending what the
      // locked queue holds (403 "device restricted"), both with the
      // recovery code on another phone. Nothing goes into the queue.
      if (e is ApiException && (e.status == 410 || _restrictedAnswer(e))) {
        final restricted = e.status == 403;
        // Revoked: an erase order may be waiting. The locked queue checks in
        // now; an order that passes its check is carried out at once, open
        // vault or not (this process ends then).
        if (!restricted) await outbox.checkin();
        await _raiseOnce(session, restricted ? 'restricted' : 'revoked');
        throw PhoneRefusedException(restricted, e);
      }
      // A certificate refused is not "no connection": nothing goes into the
      // queue (it would be sent to the same server), and the user is told.
      if (e is PinMismatchException) await _raise(session, 'pin', 1);
      final cert = _certificateProblem(e);
      if (cert != null) throw cert;
      if (!session.isOpen || !isTransient(e) || !lockedUpload(session) || !await _queueIsMine(session)) rethrow;
      // No connection: seal what's left into the queue for the phone to
      // send when a network appears, even while locked.
      final q = QueueSyncApi(outbox, queued: {for (final e in await outbox.entries()) if (!e.log) e.id});
      q.useDevice(identity.account, identity.device, await identity.deviceKey());
      final engine = await SyncEngine.create(
          api: q, keys: keys, journal: journal, retry: const RetryPolicy(maxAttempts: 1), sealTo: SealedSettings.readerKey(session));
      final summary = await _run(session, engine, journal, clock, q, onProgress: onProgress, queue: true);
      await outbox.kick();
      return summary;
    } finally {
      api.close();
    }
  }

  /// Backs up every item through [engine]: deletions, then previews, then
  /// originals. With [queue], into the upload queue: every version and
  /// deletion is marked as queued until the server is seen to have it.
  Future<BackupSummary> _run(
    VaultSession session,
    SyncEngine engine,
    VaultJournalStore journal,
    Stopwatch clock,
    SyncApi api, {
    void Function(int done, int total, String title)? onProgress,
    bool queue = false,
    bool holdForWifi = true,
  }) async {
    final entries = session.entries;
    var uploaded = 0, unchanged = 0, removed = 0, payload = 0, retries = 0, queued = 0, noData = 0;

    Future<void> markQueued(String fileId) async {
      if (!queue) return;
      final j = await journal.load();
      ((j['jobs'] as Map?)?[fileId] as Map?)?['queued'] = true;
      // What each queued piece is when sealed, to check at the next
      // settling that the server holds that and not something else.
      final fresh = api is QueueSyncApi ? api.takeFresh() : const <String, String>{};
      if (fresh.isNotEmpty) {
        final qp = ((j['qpieces'] as Map?) ?? {}).cast<String, dynamic>();
        qp[fileId] = {...?(qp[fileId] as Map?)?.cast<String, dynamic>(), ...fresh};
        j['qpieces'] = qp;
      }
      await journal.save(j);
      queued++;
    }

    // Items that were backed up before but are gone from the vault now.
    // Done first: when the account is full, uploads fail, and a deletion
    // should still get through.
    // But not what gave way to new recordings when everything was full
    // ([Overwrite]): its owner didn't delete it, and what the backup has of
    // it stays there.
    final current = {
      for (final id in [for (final e in entries) e.item.id, ...Overwrite.gone(session)]) ...[id, previewId(id)],
    };
    final j = await journal.load();
    final jobs = ((j['jobs'] as Map?) ?? {}).cast<String, dynamic>();
    try {
      for (final id in jobs.keys.toList()) {
        if (current.contains(id)) continue;
        final job = jobs[id] as Map;
        // Committed: that version. Half-sent: the new version may have
        // reached the server's log even though this phone never heard back,
        // so delete it and the version it replaced (whichever is live).
        final versions = job['state'] == 'committed'
            ? [job['version'] as String]
            : [
                job['version'] as String?,
                job['parent'] as String?,
                ...((job['abandoned'] as List?) ?? const []).cast<String?>(),
              ].whereType<String>().toSet().toList();
        if (versions.isNotEmpty) {
          await engine.deleteVersions(id, versions);
          removed++;
        }
        final fresh = await journal.load();
        ((fresh['jobs'] as Map?) ?? {}).remove(id);
        if (queue && versions.isNotEmpty) {
          // Until the server is seen to have the deletion, remember it.
          final qdel = ((fresh['qdel'] as Map?) ?? {}).cast<String, dynamic>();
          qdel[id] = versions;
          fresh['qdel'] = qdel;
          queued++;
        }
        await journal.save(fresh);
      }

      // Never backed up yet: no committed version, and not an edit of one.
      bool firstUpload(Map? job) => job == null || (job['state'] != 'committed' && job['parent'] == null);

      // Previews first: small copies of new photos, videos and recordings.
      var previewsSent = 0, waiting = 0;
      if (previewsFirst(session)) {
        for (var i = 0; i < entries.length; i++) {
          final entry = entries[i];
          if (!previews.wants(entry)) continue;
          final jobs = ((await journal.load())['jobs'] as Map?) ?? const {};
          final pid = previewId(entry.item.id);
          if (!firstUpload(jobs[entry.item.id] as Map?) || (jobs[pid] as Map?)?['state'] == 'committed') continue;
          onProgress?.call(i, entries.length, entry.item.title);
          Preview? p;
          try {
            p = await previews.make(session, entry);
          } catch (_) {
            if (!session.isOpen) rethrow;
            p = null; // no preview, the original goes as usual
          }
          if (p == null) continue;
          try {
            final report = await engine.backupSource(p.source, fileId: pid, meta: {
              ..._metaFor(entry),
              'id': pid,
              'title': '${entry.item.title} (preview)',
              'mimeType': p.mime,
              'mime': p.mime,
              'fileSizeBytes': p.length,
              'role': 'preview',
              'previewOf': entry.item.id,
            });
            previewsSent++;
            payload += report.payloadBytes;
            retries += report.retries;
            await markQueued(pid);
          } finally {
            await p.close();
          }
        }
      }
      // The queue can't know what network it'll be sent over: originals
      // that should wait for Wi-Fi aren't queued at all.
      final holdOriginals = holdForWifi && originalsOnWifiOnly(session) && (queue || !await previews.unmetered());

      for (var i = 0; i < entries.length; i++) {
        final entry = entries[i];
        final item = entry.item;
        onProgress?.call(i, entries.length, item.title);
        final meta = _metaFor(entry);
        final jobs = ((await journal.load())['jobs'] as Map?) ?? const {};
        final job = jobs[item.id] as Map?;
        if (job != null && job['state'] == 'committed' && jsonEncode(job['meta']) == jsonEncode(meta)) {
          unchanged++;
          continue;
        }
        if (holdOriginals && previews.wants(entry) && firstUpload(job)) {
          waiting++;
          continue;
        }
        if (entry.isReleased) {
          // Changed while its original is only in the backup: a new
          // version with the same pieces, online, after this run.
          continue;
        }
        if (entry.missingFileData) {
          // Its content isn't on this phone: nothing to send. Read as
          // empty, it would go up as an empty file, the newest version.
          noData++;
          continue;
        }
        final SyncSource source = entry.isFile
            ? VaultEntrySource(session, entry)
            : MemorySyncSource(Uint8List.fromList(utf8.encode(item.content ?? '')));
        final report = await engine.backupSource(source, fileId: item.id, meta: meta);
        if (!queue) uploaded++;
        payload += report.payloadBytes;
        retries += report.retries;
        await markQueued(item.id);
      }

      onProgress?.call(entries.length, entries.length, '');
      if (!queue) await session.putExtra(_lastKey, {'at': DateTime.now().toIso8601String(), 'items': entries.length});
      return BackupSummary(
        total: entries.length,
        uploaded: uploaded,
        unchanged: unchanged,
        removed: queue ? 0 : removed,
        payloadBytes: payload,
        wireBytes: api.bytesSent,
        retries: retries,
        elapsed: clock.elapsed,
        previews: queue ? 0 : previewsSent,
        waitingForWifi: waiting,
        queued: queued,
        noData: noData,
      );
    } on OutboxFull {
      // The queue is full: the rest waits for the next unlock.
      return BackupSummary(
        total: entries.length,
        uploaded: 0,
        unchanged: unchanged,
        removed: 0,
        payloadBytes: payload,
        wireBytes: 0,
        retries: retries,
        elapsed: clock.elapsed,
        queued: queued,
        queueFull: true,
        noData: noData,
      );
    }
  }

  /// Sends what the queue still holds, directly, in order; then checks
  /// what of everything queued reached the server. A version that didn't
  /// (the queue was wiped, or a record got lost) is backed up again; a
  /// deletion that didn't is sent again.
  Future<void> _settleQueue(VaultSession session, SyncApi api, SyncEngine engine, VaultJournalStore journal) async {
    if (await _queueIsMine(session)) {
      for (final e in await outbox.entries()) {
        final data = await outbox.read(e.name);
        try {
          if (e.log) {
            await api.appendLog(e.counter, data);
          } else {
            await api.putPiece(e.id, data);
          }
        } on ApiException catch (x) {
          // Not refusals of this entry: the login itself was refused. A
          // phone being revoked after it has sent what it holds (Stage 4d,
          // 403 "device restricted") keeps its queue for the locked sender,
          // which may still send it; before, it was dropped here.
          if (isTransient(x) || x.status == 401 || x.status == 410 || _restrictedAnswer(x)) rethrow;
          final expected = int.tryParse(RegExp(r'"expected"\s*:\s*(\d+)').firstMatch(x.body)?.group(1) ?? '');
          if (!(e.log && x.status == 409 && expected != null && expected > e.counter)) {
            // Refused, or a record before this one is missing: the rest
            // can't follow in order. Drop it all; the check below redoes
            // whatever didn't arrive.
            for (final rest in await outbox.entries()) {
              await outbox.remove(rest.name);
            }
            break;
          }
          // Otherwise it was appended already (an earlier reply was lost).
        }
        await outbox.remove(e.name);
      }
    }
    final j = await journal.load();
    final jobs = ((j['jobs'] as Map?) ?? {}).cast<String, dynamic>();
    final qdel = ((j['qdel'] as Map?) ?? {}).cast<String, dynamic>();
    final qpieces = ((j['qpieces'] as Map?) ?? {}).isNotEmpty;
    if (!jobs.values.any((v) => v is Map && v['queued'] == true) && qdel.isEmpty && !qpieces) return;
    final arrived = await engine.syncOwnChain();
    final k = await journal.load();
    final kjobs = ((k['jobs'] as Map?) ?? {}).cast<String, dynamic>();
    for (final id in kjobs.keys.toList()) {
      final job = kjobs[id] as Map;
      if (job['queued'] != true) continue;
      job.remove('queued');
      if (!arrived.puts.contains('$id/${job['version']}')) {
        // Never arrived: plan it again (as an edit of whatever came before).
        job['state'] = 'planned';
        job['meta'] = {'_requeue': true};
      }
    }
    final redo = <String, List<String>>{};
    for (final e in ((k['qdel'] as Map?) ?? {}).cast<String, dynamic>().entries) {
      final versions = (e.value as List).cast<String>();
      if (!versions.any((v) => arrived.dels.contains('${e.key}/$v'))) redo[e.key] = versions;
    }
    k.remove('qdel');
    // The pieces the queue sent: an upload-only login (the queue's, or
    // whoever lifted it) may have put junk under their names first. Each
    // must be what this phone sealed; a file with one that isn't, or one
    // that is missing, goes again as a newer version, and the upload then
    // replaces the junk (see SyncEngine).
    final qp = ((k['qpieces'] as Map?) ?? {}).cast<String, dynamic>();
    var junk = 0;
    if (qp.isNotEmpty) {
      final expected = <String, String>{
        for (final f in qp.values) ...(f as Map).cast<String, String>(),
      };
      final found = await engine.checkStored(expected);
      final bad = {...found.missing, ...found.junk};
      junk = found.junk.length;
      for (final MapEntry(key: fileId, value: ids) in qp.entries) {
        final job = kjobs[fileId] as Map?;
        if (job == null || !(ids as Map).keys.any(bad.contains)) continue;
        if (job['state'] == 'committed') job['meta'] = {'_requeue': true};
      }
      k.remove('qpieces');
    }
    await journal.save(k);
    if (junk > 0) await _raise(session, 'junk', junk);
    for (final e in redo.entries) {
      await engine.deleteVersions(e.key, e.value);
    }
  }

  /// Called at every unlock, before anything else touches the queue, and
  /// needing no network: **the upload queue belongs to the vault that was
  /// open last.**
  ///
  /// A queue on the phone that this vault didn't set up is another vault's.
  /// It is wiped here, with its login and its key, so that once a vault has
  /// been opened (a decoy, under pressure) nothing in the queue points at
  /// any other. Nothing is lost: its own vault sends what it held directly
  /// at its next backup, and sets the queue up again.
  ///
  /// And if this vault's own queue is gone (wiped that way, or by the stop
  /// code or "Clear cache"), that is noted, so the login it had is turned
  /// off on the server at the next backup. True if it was.
  Future<bool> claimQueue(VaultSession s) => _queueTurn(() => _claim(s));

  Future<bool> _claim(VaultSession s) async {
    final st = await outbox.status();
    if (!st.supported) return false;
    final arm = _locked(s)['arm'] as String?;
    if (st.armed && arm != null && st.armId == arm) {
      // Mine, as I left it. Its sender heard that this phone is revoked
      // (Stage 4d) and stopped for good: said once, inside the vault.
      if (st.refused == 'revoked') await _raiseOnce(s, 'revoked');
      // An order the locked phone ignored (Stage 4d): said each time a new one is.
      final ignored = st.ignoredOrder;
      if (ignored != null && _locked(s)['ignoredSeen'] != ignored) {
        await _raise(s, 'order-refused', 1);
        await _note(s, (c) => c['ignoredSeen'] = ignored);
      }
      return false;
    }
    // Not mine, or unreadable leftovers: gone either way.
    await outbox.stop();
    if (arm == null) return false;
    await _note(s, (c) {
      c
        ..['revoke'] = true
        ..remove('arm')
        ..remove('stopped');
    });
    return true;
  }

  /// Keeps the queue armed with a fresh upload-only login while locked
  /// upload is on; notices when it was stopped; turns the login off on the
  /// server when it's no longer used. Needs the network.
  Future<void> _keepArmed(VaultSession session, SyncApi api, String server) async {
    final st0 = await outbox.status();
    if (!st0.supported) return;
    await claimQueue(session);
    // As it is now, and looked at again before the queue is set up: the
    // server is asked in between, and the vault stays in use.
    final st = await queueStatus(session); // null: not set up
    final c = _locked(session);
    final arm = c['arm'] as String?;
    final on = c['on'] != false;
    // A login that no queue uses (it was stopped, or never set up with it)
    // stops working. With it goes that of a queue still there, so the note
    // stays until that has been set up anew.
    final revoke = c['revoke'] == true;
    if (revoke) await api.revokeUploadTokens();
    // The locked phone's sender stopped on a refusal: say so, and arm it
    // again (this backup got through, so the server is the right one now).
    final refused = st?.refused;
    if (refused != null) await _raise(session, refused, 1);
    final listening = erasable(session) && c['listenUnsupported'] != true;
    if (!on && !listening) {
      await _queueTurn(() async {
        if (await _queueIsMine(session)) await outbox.stop();
      });
      if (arm != null && !revoke) await api.revokeUploadTokens();
      if (arm != null || revoke) {
        await _note(session, (c) {
          c
            ..remove('revoke')
            ..remove('arm')
            ..remove('listen');
        });
      }
      return;
    }
    final settings = eraseSettings(session);
    // The listener as last armed: armed again when it changes, or when its
    // order-only login has used half its time.
    final want = '${listening ? settings.signature : '-'}|$on';
    final listenUntil = DateTime.fromMillisecondsSinceEpoch((c['listenUntil'] as num?)?.toInt() ?? 0);
    final listenStale = listening &&
        listenUntil.isBefore(DateTime.now().add(Duration(days: (settings.listenDays / 2).ceil())));
    if (st == null ||
        revoke ||
        refused != null ||
        c['listen'] != want ||
        listenStale ||
        (on && (st.expires == null || st.expires!.isBefore(DateTime.now().add(const Duration(days: 7)))))) {
      // Noted before a login is fetched: whatever keeps the queue from being
      // set up with it, the next backup turns it off and sets it up then.
      if (!revoke) await _note(session, (c) => c['revoke'] = true);
      DateTime? listens;
      var unsupported = false;
      Map<String, Object?>? listen;
      if (listening) {
        try {
          final o = await api.orderToken(days: settings.listenDays);
          final identity = _identity(session);
          final (seed, _) = await _receiptKeyOf(session);
          listen = {
            'account': identity.account,
            'device': identity.device,
            'rpk': base64Encode(recoveryPublicKeyOf(session)!),
            'token': o.token,
            'expires': o.expires.millisecondsSinceEpoch,
            'seed': base64Encode(seed),
            'checkinMinutes': settings.checkinHours * 60,
            'retryHours': settings.retryHours,
            // The opt-in Android notification (OrderNotice.kt).
            if (settings.notify) 'notify': true,
          };
          listens = o.expires;
        } on ApiException catch (e) {
          // A server older than Stage 4d: no listener, and the phone says so.
          if (e.status != 404) rethrow;
          unsupported = true;
        }
      }
      if (!on && arm != null && !revoke && c['upload'] != false) await api.revokeUploadTokens();
      final t = on ? await api.uploadToken() : (token: '', expires: DateTime.fromMillisecondsSinceEpoch(0));
      final id = arm ?? hex(randomBytes(16));
      final address = ServerAddress.parse(server);
      await _queueTurn(() async {
        // The queue was stopped since, or locked upload switched, or the
        // account forgotten, or the vault is being locked: left as it is, to
        // the next backup.
        final armed = (await queueStatus(session))?.armId;
        final now = _locked(session);
        if (armed != arm || (now['on'] != false) != on || status(session).account != api.account || session.isClosing) return;
        await outbox.arm(
          server: address.uri.toString(),
          pins: [for (final p in address.pins) ServerAddress.encodePin(p)],
          tor: usesTor(session),
          torSigner: session.extras[_torSignerKey] as String?,
          token: t.token,
          expires: t.expires,
          armId: id,
          stopTag: _stopTag(now),
          listen: listen,
        );
        await _note(session, (c) {
          c
            ..remove('revoke')
            ..['arm'] = id
            ..['listen'] = listen == null ? '-|$on' : want
            ..['upload'] = on;
          if (listens != null) c['listenUntil'] = listens.millisecondsSinceEpoch;
          if (unsupported) c['listenUnsupported'] = true;
        });
      });
    } else if (!st.hasStopCode) {
      await _queueTurn(() async {
        final tag = _stopTag(_locked(session));
        if (tag != null && await _queueIsMine(session)) await outbox.setStopTag(tag);
      });
    }
  }

  static Uint8List? _stopTag(Map<String, dynamic> c) => c['tag'] == null ? null : base64Decode(c['tag'] as String);
}

/// Stage 4d: the server takes no erase orders (it is older than Stage 4d).
class EraseUnsupported extends SyncSetupException {
  EraseUnsupported([Object? cause])
      : super(Tx.thisBackupServerCanNotPass, cause);
}

/// Stage 4d: the server can only revoke at once (it is older than Stage
/// 4d): "after it has sent what it holds" can't be done there.
class RestrictUnsupported extends SyncSetupException {
  RestrictUnsupported([Object? cause])
      : super(Tx.thisBackupServerCanOnlyRevoke2, cause);
}

/// One phone's remote-erase settings (Stage 4d), kept in its vault and
/// handed to its locked queue when that is armed.
class EraseSettings {
  /// How often the locked phone asks whether an erase order waits for it.
  static const List<int> checkinChoices = [1, 3, 6, 12, 24];

  /// How long to keep trying to send the receipt after an erase: 1 hour to
  /// 90 days.
  static const List<int> retryChoices = [1, 3, 6, 12, 24, 72, 168, 720, 2160];

  final int checkinHours;

  /// How long, after an erase, the phone keeps trying to send its receipt.
  final int retryHours;

  /// How long the locked phone keeps listening without its vault being
  /// opened online (the order-only login's lifetime).
  final int listenDays;

  /// "This phone cannot be erased remotely".
  final bool notErasable;

  /// An Android notification when the locked phone meets an erase order
  /// for itself: one it ignores (another key, another phone, past its day)
  /// or one it carries out (OrderNotice.kt). Opt-in, not recommended (it
  /// shows on the lock screen that this app has something to say);
  /// otherwise a notice inside the vault only. Its words are the cover's.
  final bool notify;

  /// The "type your code once" prompt was answered or put away.
  final bool? promptSeen;

  const EraseSettings({
    this.checkinHours = 1,
    this.retryHours = 30 * 24,
    this.listenDays = 90,
    this.notErasable = false,
    this.notify = false,
    this.promptSeen,
  });

  static EraseSettings fromJson(Object? j) {
    if (j is! Map) return const EraseSettings();
    final h = (j['checkin'] as num?)?.toInt() ?? 1;
    return EraseSettings(
      checkinHours: checkinChoices.contains(h) ? h : 1,
      retryHours: ((j['retry'] as num?)?.toInt() ?? 720).clamp(1, 24 * 365),
      listenDays: ((j['listen'] as num?)?.toInt() ?? 90).clamp(1, 3650),
      notErasable: j['off'] == true,
      notify: j['notify'] == true,
      promptSeen: j['prompted'] == true ? true : null,
    );
  }

  Map<String, dynamic> toJson() => {
        'checkin': checkinHours,
        'retry': retryHours,
        'listen': listenDays,
        if (notErasable) 'off': true,
        if (notify) 'notify': true,
        if (promptSeen == true) 'prompted': true,
      };

  EraseSettings copyWith({int? checkinHours, int? retryHours, int? listenDays, bool? notErasable, bool? notify, bool? promptSeen}) =>
      EraseSettings(
        checkinHours: checkinHours ?? this.checkinHours,
        retryHours: retryHours ?? this.retryHours,
        listenDays: listenDays ?? this.listenDays,
        notErasable: notErasable ?? this.notErasable,
        notify: notify ?? this.notify,
        promptSeen: promptSeen ?? this.promptSeen,
      );

  /// What the locked queue's listener depends on: armed again when it changes.
  String get signature => '$checkinHours/$retryHours/$listenDays${notify ? '/n' : ''}';
}
