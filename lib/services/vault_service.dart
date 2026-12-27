import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../vault/crypto_primitives.dart';
import '../vault/eraser.dart';
import '../vault/platform_keys.dart';
import '../sync/outbox.dart';
import '../vault/rollback_guard.dart';
import '../vault/shells/android_shells.dart';
import 'security_channel_service.dart';
import '../vault/vault_container.dart';

/// What the app holds on this phone (Stage 4d), as the cover sees it.
///
/// - [none]: no container. A fresh install (or one whose data was
///   cleared): the app starts at setup.
/// - [setUp]: a container, and the hardware keys it needs. The cover; its
///   hidden entrance leads to the PIN screen.
/// - [erased]: a container, but none of the hardware keys (`db0`, `db1`).
///   Left by the eraser: the container is random bytes of the same size
///   and no PIN can open it, on any phone. The cover only: the hidden
///   entrance does nothing and setup is not offered. Clearing the app's
///   data or reinstalling gives [none].
///
/// Nothing is stored to say "erased": it is read from what the eraser had
/// to leave anyway (the random container) and what it had to delete (the
/// keys). Someone looking at the files sees what a set-up phone shows: a
/// container of random-looking bytes. The difference is only in the
/// phone's keystore, which a forensic tool with access to it can list.
enum InstallState { none, setUp, cleared }

/// Everything was erased (by the duress PIN, or from inside a vault): the
/// app is only the cover now.
class PhoneErasedException implements Exception {
  const PhoneErasedException();
  @override
  String toString() => Tx.phoneerasedexception;
}

/// What a PIN typed on the cover over an open vault opens
/// ([VaultService.whatOpens]): the [same] vault, an [other] one, or [none].
/// The names of enum values can be read in the release app.
enum PinOpens { same, other, none }

/// App-wide owner of the vault container and the currently unlocked session.
///
/// Nothing outside this class holds vault keys. Locking closes the session,
/// which wipes every key from memory.
class VaultService {
  /// Neutral filename: a cache-style blob in the cover app's private
  /// storage (a gallery keeps thumbnails) is unremarkable.
  static const containerName = 'thumbnails.cache';

  /// The rollback guard's state (see RollbackGuard): sealed, meaningless
  /// without this phone's keystore.
  static const rollbackStateName = 'thumbnails.idx';

  final VaultCrypto crypto;
  final Future<Directory> Function() _dirProvider;
  VaultSession? _session;

  final _lockEvents = StreamController<void>.broadcast();

  VaultService({VaultCrypto? crypto, Future<Directory> Function()? storageDir})
    : crypto =
          crypto ??
          VaultCrypto(
            binding: defaultDeviceBinding(),
            shells: defaultShellHost(),
            phoneFree: SecurityChannelService.usableBytes,
          ),
      _dirProvider = storageDir ?? getApplicationSupportDirectory;

  VaultSession? get session => (_session?.isOpen ?? false) ? _session : null;

  int _busy = 0;

  /// True while a long operation (an import) is running; auto-lock waits.
  bool get isBusy => _busy > 0;

  Future<T> whileBusy<T>(Future<T> Function() op) async {
    _busy++;
    try {
      return await op();
    } finally {
      _busy--;
    }
  }

  bool get isUnlocked => session != null;

  /// Whether [s] is the vault that is open now: not one that is being
  /// locked (it stays open until its last writes have landed), nor one that
  /// was open before it.
  bool isStillOpen(VaultSession? s) => s != null && identical(session, s);

  /// Fires whenever the vault is locked (manually, by timeout or panic).
  Stream<void> get onLocked => _lockEvents.stream;

  final _unlockEvents = StreamController<VaultSession>.broadcast();
  final _commitEvents = StreamController<int>.broadcast();

  /// Fires with the session whenever a vault is unlocked (or created).
  Stream<VaultSession> get onUnlocked => _unlockEvents.stream;

  /// Fires after every commit of the open vault (its new commit number).
  Stream<int> get commits => _commitEvents.stream;

  /// [record]: the session's own part of the rollback guard ([_watchRollback]).
  void _opened(VaultSession s, void Function(int gen)? record) {
    s.onCommitted = (gen) {
      record?.call(gen);
      if (!_commitEvents.isClosed) _commitEvents.add(gen);
    };
    if (!_unlockEvents.isClosed) _unlockEvents.add(s);
  }

  Future<File> containerFile() async =>
      File(p.join((await _dirProvider()).path, containerName));

  Future<bool> isSetUp() async => (await containerFile()).exists();

  /// See [InstallState]. Asks the keystore whether the keys exist; makes none.
  /// If the keystore does not answer, a container counts as set up (never
  /// as erased: that would hide a vault that is there).
  Future<InstallState> state() async {
    if (!await isSetUp()) return InstallState.none;
    try {
      return await crypto.binding.keysPresent() ? InstallState.setUp : InstallState.cleared;
    } catch (_) {
      return InstallState.setUp;
    }
  }

  /// Erases everything on this phone (Stage 4d): every vault in the
  /// container (decoys included), the hardware keys, waiting recordings,
  /// the upload queue, previews and caches (see Eraser.kt). The open vault
  /// is closed first. Completes once nothing can be read any more; the rest
  /// of the work goes on behind (and finishes at the next start).
  Future<void> eraseEverything() async {
    await lock();
    await PhoneEraser.erase();
  }

  Future<VaultContainer> _container() async =>
      VaultContainer(await containerFile(), crypto);


  Future<VaultSession> create({
    required Uint8List pin,
    int initialChunks = ContainerLayout.defaultInitialChunks,
    void Function(double progress)? onProgress,
  }) async {
    await lock();
    final s = await VaultContainer.create(
      await containerFile(),
      crypto,
      pin: pin,
      initialChunks: initialChunks,
      onProgress: onProgress,
    );
    _session = s;
    await SecurityChannelService.setVaultOpen(true);
    _opened(s, await _watchRollback(s));
    return s;
  }

  /// A PIN that opened nothing may be the locked-upload stop code: the
  /// upload queue checks (and if so wipes itself). Replaced in tests.
  Future<void> Function(Uint8List stopTag) onWrongPin = (tag) => const PlatformOutbox().stopIfMatches(tag);

  /// Called as the erase after a duress PIN begins: from then on the end of
  /// the process waits for it as long as for a whole check (UnlockProvider).
  void Function()? onErasing;

  /// Throws [PhoneErasedException] after a duress PIN (Stage 4d): it opens
  /// nothing, and everything on the phone has been erased.
  Future<VaultSession?> unlockWithPin(Uint8List pin) async {
    await lock();
    final VaultSession? s;
    try {
      s = await (await _container()).unlockWithPin(pin, onNoMatch: onWrongPin);
    } on DuressPinEntered {
      onErasing?.call();
      try {
        await PhoneEraser.erase();
      } catch (_) {
        // The eraser stopped part-way (the keystore refused, say): it left
        // its flag, and the next start finishes it before anything can open
        // the container. The app goes to the cover all the same.
      }
      throw const PhoneErasedException();
    }
    _session = s;
    if (s != null) {
      await SecurityChannelService.setVaultOpen(true);
      _opened(s, await _watchRollback(s));
    }
    return s;
  }

  /// The record of the vault this process holds, or was the last to hold.
  int? _held;

  /// What [pin] opens, for the cover over a vault that a restore keeps
  /// open, or has just closed. That vault stays as it is and nothing else is
  /// opened. A PIN that opens nothing, and the duress PIN, do what they do
  /// in [unlockWithPin].
  Future<PinOpens> whatOpens(Uint8List pin) async {
    final int? record;
    try {
      record = await (await _container()).recordOf(pin, onNoMatch: onWrongPin);
    } on DuressPinEntered {
      try {
        await lock();
      } catch (_) {} // whatever became of the restore: the erase comes next
      onErasing?.call();
      try {
        await PhoneEraser.erase();
      } catch (_) {
        // See [unlockWithPin].
      }
      throw const PhoneErasedException();
    }
    if (record == null) return PinOpens.none;
    return record == (session?.recordIndex ?? _held) ? PinOpens.same : PinOpens.other;
  }

  /// The open session's key for the rollback guard. A lock takes it out
  /// together with the session, before it waits for anything, so that it
  /// wipes its own and never the next session's.
  Uint8List? _rollbackKey;

  /// Records a commit of the open session. Taken out by a lock with
  /// [_rollbackKey].
  void Function(int gen)? _rollbackRecord;

  /// How far ahead of the vault itself the recorded commit number is while
  /// the warning about an older copy is still due: the next unlock finds the
  /// vault older than recorded again. More than the few commits that could
  /// go unrecorded if the app is killed. The state file is written as ever,
  /// so nothing outside the vault tells.
  static const int _dueAhead = 1000;

  /// The guard's work, one piece after the other for all sessions: they
  /// share its file, which is read and written back whole.
  Future<void> _rollbackWrites = Future.value();

  /// Compares the vault with the last commit recorded for it. Returns what
  /// records each commit from now on (null: nothing does). Best effort:
  /// never stops an unlock.
  Future<void Function(int gen)?> _watchRollback(VaultSession s) async {
    try {
      final guard = RollbackGuard(
        File(p.join((await _dirProvider()).path, rollbackStateName)),
        crypto.binding,
      );
      final key = await s.rollbackKey();
      if (!identical(_session, s)) {
        CryptoPrimitives.wipe(key); // locked meanwhile: no lock will come for it
        return null;
      }
      _rollbackKey = key;
      final record = s.recordIndex;
      int reference(int gen) => s.rolledBack ? gen + _dueAhead : gen;
      final compared = _rollbackWrites.then((_) async {
        final stored = await guard.recorded(record, key);
        s.rolledBack = stored != null && s.generation < stored;
        await guard.record(record, key, reference(s.generation));
      });
      _rollbackWrites = compared.catchError((Object _) {});
      await compared;
      void write(int gen) {
        final number = reference(gen);
        _rollbackWrites = _rollbackWrites.then((_) => guard.record(record, key, number)).catchError((Object _) {});
      }

      if (identical(_session, s)) _rollbackRecord = write;
      return write;
    } catch (_) {
      // A broken state file mustn't lock anyone out.
      return null;
    }
  }

  /// The warning that an older copy of [s]'s file was put back has been
  /// read, on its own screen: it is not given again, and the vault as it is
  /// now is what a later copy is compared with. Until then it stays due,
  /// over any number of unlocks. Does nothing once [s] is being locked.
  void rollbackSeen(VaultSession s) {
    if (!isStillOpen(s)) return;
    s.rolledBack = false;
    _rollbackRecord?.call(s.generation);
  }

  Future<void> lock() async {
    final s = _session;
    final rollbackKey = _rollbackKey;
    if (s != null) _held = s.recordIndex;
    _session = null;
    _rollbackKey = null;
    _rollbackRecord = null;
    await SecurityChannelService.setVaultOpen(false);
    if (s != null) {
      final closing = s.close();
      _closing = closing;
      if (!_lockEvents.isClosed) _lockEvents.add(null);
      await closing;
      s.onCommitted = null;
      await _rollbackWrites; // the last commit is recorded before the key goes
      if (rollbackKey != null) CryptoPrimitives.wipe(rollbackKey);
    }
    // A second lock (or an unlock) must still wait for an earlier session to
    // finish its last write before the file is opened again, and to have
    // that commit recorded.
    await _closing;
    await _rollbackWrites;
  }

  Future<void> _closing = Future.value();
}
