import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_state.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:gesture_unlock/services/export_pin.dart';
import 'package:gesture_unlock/services/export_store.dart';
import 'support/late_disk.dart';
import 'support/pins.dart';

/// The phone's storage fails just when a lockout is to be kept.
class _NoLockout extends AuthService {
  @override
  Future<int> beginLockout() => throw StateError('no storage');
}

/// The phone's storage fails just when a PIN that opened a vault is noted.
class _NoSuccess extends AuthService {
  /// Run as a wrong PIN is counted.
  final void Function() counting;
  _NoSuccess(this.counting);
  @override
  Future<void> recordSuccess() async => throw StateError('no storage');
  @override
  Future<int> recordFailure() {
    counting();
    return super.recordFailure();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // A passphrase longer than new PINs may be now (Stage 4d): set earlier, it
  // keeps working (the test container allows it, as earlier versions did).
  const pin = 'correct horse';

  late Directory tmp;
  late VaultService vault;
  late AuthService auth;
  late LateDisk disk;

  UnlockProvider newUnlock({Stream<AccelerometerEvent>? accel}) => UnlockProvider(
        vaultService: vault,
        authService: auth,
        shakeDetector: ShakeDetector(accelStream: accel ?? const Stream.empty()),
      );

  Future<void> settle() => Future.delayed(const Duration(milliseconds: 50));

  /// Waits until [cond] holds (polling), instead of sleeping a fixed time
  /// and hoping the work finished: key derivation can be slow on a busy
  /// machine, which made fixed sleeps flaky.
  Future<void> eventually(bool Function() cond, String what, {Duration timeout = const Duration(seconds: 15)}) async {
    final end = DateTime.now().add(timeout);
    while (!cond()) {
      if (DateTime.now().isAfter(end)) fail('timed out waiting for: $what');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  setUp(() async {
    disk = LateDisk();
    tmp = await Directory.systemTemp.createTemp('unlock_flow');
    auth = AuthService();
    vault = VaultService(
      crypto: VaultCrypto(minPinLength: 1, maxPinLength: 64, 
        binding: FixedDeviceBinding(),
        pinParams: KdfParams.testing,
        growChunks: 8,
      ),
      storageDir: () async => tmp,
    );
    await vault.create(pin: pb(pin), initialChunks: 16);
    await vault.lock();
  });

  tearDown(() async {
    await vault.lock();
    await tmp.delete(recursive: true);
  });

  test('right PIN unlocks the real vault; keys exist only while unlocked', () async {
    final unlock = newUnlock();
    await settle();
    expect(vault.isUnlocked, isFalse);
    expect(await unlock.verifyPin(pb(pin)), isTrue);
    expect(unlock.state, AccessState.open);
    expect(vault.isUnlocked, isTrue);

    unlock.lockVault();
    await settle();
    expect(vault.isUnlocked, isFalse);
    unlock.dispose();
  });

  test('a hard shake locks an open vault; while locked it does nothing', () async {
    final accel = StreamController<AccelerometerEvent>.broadcast();
    final unlock = newUnlock(accel: accel.stream);
    await settle();
    var notifications = 0;
    unlock.addListener(() => notifications++);

    // Locked: the sensor isn't even listened to, so nothing can react.
    expect(accel.hasListener, isFalse);
    accel.add(AccelerometerEvent(32.0, 18.0, 9.8));
    await settle();
    expect(unlock.state, AccessState.locked);
    expect(notifications, 0);

    expect(await unlock.verifyPin(pb(pin)), isTrue);
    expect(accel.hasListener, isTrue);
    accel.add(AccelerometerEvent(32.0, 18.0, 9.8));
    await eventually(() => !vault.isUnlocked, 'the shake to lock the vault');
    expect(accel.hasListener, isFalse, reason: 'sensor released again once locked');
    unlock.dispose();
    await accel.close();
  });

  test('sending the app to the background does not cancel a lockout', () async {
    final unlock = newUnlock();
    await settle();
    for (var i = 0; i < UnlockProvider.maxFailedAttempts; i++) {
      await unlock.verifyPin(pb('wrong$i'));
      if (i < UnlockProvider.maxFailedAttempts - 1) {
        await eventually(() => unlock.state == AccessState.locked, 'the failure message to clear');
      }
    }
    expect(unlock.state, AccessState.lockout);
    unlock.onAppPaused();
    unlock.onAppResumed();
    expect(unlock.state, AccessState.lockout);
    expect(await unlock.verifyPin(pb(pin)), isFalse);
    unlock.dispose();
  });

  test('an unlock that finishes after the app left the foreground is not left open', () async {
    final unlock = newUnlock();
    await settle();
    final pending = unlock.verifyPin(pb(pin));
    unlock.onAppPaused();
    expect(await pending, isFalse);
    expect(vault.isUnlocked, isFalse);
    unlock.onAppResumed();
    expect(await unlock.verifyPin(pb(pin)), isTrue);
    unlock.dispose();
  });

  test('five wrong PINs start a lockout, and repeat lockouts get longer', () async {
    final unlock = newUnlock();
    await settle();
    for (var i = 0; i < UnlockProvider.maxFailedAttempts; i++) {
      expect(await unlock.verifyPin(pb('wrong$i')), isFalse);
      if (i < UnlockProvider.maxFailedAttempts - 1) {
        await eventually(() => unlock.state == AccessState.locked, 'the failure message to clear');
      }
    }
    expect(unlock.state, AccessState.lockout);
    expect(unlock.lockoutRemaining, inInclusiveRange(AuthService.baseLockoutSeconds - 3, AuthService.baseLockoutSeconds));
    // Even the right PIN is refused during lockout.
    expect(await unlock.verifyPin(pb(pin)), isFalse);
    unlock.dispose();

    expect(await auth.beginLockout(), AuthService.baseLockoutSeconds * 2);
    expect(await auth.beginLockout(), AuthService.baseLockoutSeconds * 4);
    // A successful unlock (e.g. of the decoy) doesn't reset the escalation.
    await auth.recordSuccess();
    expect(await auth.beginLockout(), AuthService.baseLockoutSeconds * 8);
  });

  test('opening the decoy does not reset failed guesses at the real PIN', () async {
    for (var i = 0; i < 4; i++) {
      await auth.recordFailure();
    }
    await auth.recordSuccess();
    expect(await auth.recordFailure(), 5);
  });

  /// The app started again on the same phone, after its process ended.
  Future<UnlockProvider> restarted(UnlockProvider old) async {
    old.dispose();
    auth = AuthService();
    final unlock = newUnlock();
    await eventually(() => unlock.stateKnown, 'the state to be read');
    await settle();
    return unlock;
  }

  test('the fifth PIN refused inside the vault locks it, and the lockout runs', () async {
    final ended = <DateTime?>[];
    final unlock = UnlockProvider(
      vaultService: vault,
      authService: auth,
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async {
        disk.processEnds();
        ended.add(await AuthService().getLockoutEndTime());
      },
    );
    await settle();
    expect(await unlock.verifyPin(pb(pin)), isTrue);
    final session = vault.session!;
    var saved = 0;
    unlock.addBeforeLock(() => saved++);
    for (var i = 1; i < UnlockProvider.maxFailedAttempts; i++) {
      await unlock.registerRefusedPin();
      expect(unlock.state, AccessState.open, reason: 'refused $i times');
      expect(vault.isUnlocked, isTrue);
    }
    await unlock.registerRefusedPin();
    expect(vault.isUnlocked, isFalse, reason: 'locked before anyone can try a sixth');
    await eventually(() => !session.isOpen, 'the vault to close');
    expect(saved, 1, reason: 'what was being written is saved, as at any lock');
    expect(unlock.state, AccessState.lockout);
    expect(unlock.lockoutRemaining, inInclusiveRange(AuthService.baseLockoutSeconds - 3, AuthService.baseLockoutSeconds));
    await eventually(() => ended.isNotEmpty, 'the process to end');
    expect(ended.single, isNotNull, reason: 'the lockout was kept before the process ended');
    expect(await unlock.verifyPin(pb(pin)), isFalse);

    final again = await restarted(unlock);
    expect(again.state, AccessState.lockout, reason: 'also after the restart');
    expect(await again.verifyPin(pb(pin)), isFalse);
    expect(vault.isUnlocked, isFalse);
    // The next one is longer, as after wrong PINs at the lock screen.
    expect(await auth.beginLockout(), AuthService.baseLockoutSeconds * 2);
    again.dispose();
  });

  test('wrong PINs at the lock screen and inside the vault count together, across a restart too', () async {
    var unlock = newUnlock();
    await settle();
    for (var i = 0; i < 2; i++) {
      expect(await unlock.verifyPin(pb('wrong$i')), isFalse);
      await eventually(() => unlock.state == AccessState.locked, 'the failure message to clear');
    }
    unlock = await restarted(unlock);
    expect(await unlock.verifyPin(pb(pin)), isTrue);
    await unlock.registerRefusedPin();
    await unlock.registerRefusedPin();
    expect(vault.isUnlocked, isTrue, reason: 'four so far');
    unlock.lockVault();
    await eventually(() => !vault.isUnlocked, 'the lock');
    unlock = await restarted(unlock);
    expect(await unlock.verifyPin(pb(pin)), isTrue, reason: 'the right PIN opens, and does not start the count again');
    await unlock.registerRefusedPin();
    expect(vault.isUnlocked, isFalse, reason: 'the fifth');
    expect(unlock.state, AccessState.lockout);
    unlock.dispose();
  });

  test('two inside, then three at the lock screen: the lockout', () async {
    final unlock = newUnlock();
    await settle();
    expect(await unlock.verifyPin(pb(pin)), isTrue);
    await unlock.registerRefusedPin();
    await unlock.registerRefusedPin();
    unlock.lockVault();
    await eventually(() => !vault.isUnlocked, 'the lock');
    for (var i = 0; i < 3; i++) {
      expect(unlock.state, AccessState.locked);
      expect(await unlock.verifyPin(pb('wrong$i')), isFalse);
      if (i < 2) await eventually(() => unlock.state == AccessState.locked, 'the failure message to clear');
    }
    expect(unlock.state, AccessState.lockout);
    unlock.dispose();
  });

  test('the fifth locks also while something is running that holds off the other locks', () async {
    final unlock = newUnlock();
    await settle();
    expect(await unlock.verifyPin(pb(pin)), isTrue);
    final running = Completer<void>();
    unawaited(vault.whileBusy(() => unlock.withoutAutoLock(() => running.future)));
    unlock.onAppPaused();
    unlock.onAppResumed();
    expect(vault.isUnlocked, isTrue, reason: 'leaving the app does not lock it now');
    for (var i = 0; i < UnlockProvider.maxFailedAttempts; i++) {
      await unlock.registerRefusedPin();
    }
    expect(vault.isUnlocked, isFalse);
    running.complete();
    unlock.dispose();
  });

  test('the vault locks at the fifth even when the lockout cannot be kept', () async {
    auth = _NoLockout();
    final unlock = newUnlock();
    await settle();
    expect(await unlock.verifyPin(pb(pin)), isTrue);
    for (var i = 1; i < UnlockProvider.maxFailedAttempts; i++) {
      await unlock.registerRefusedPin();
    }
    await expectLater(unlock.registerRefusedPin(), throwsStateError);
    expect(vault.isUnlocked, isFalse);
    unlock.dispose();
  });

  test('a PIN that opened the vault but cannot be noted: the vault is locked again before anything else', () async {
    VaultSession? opened;
    final sub = vault.onUnlocked.listen((s) => opened = s);
    bool? openThen;
    auth = _NoSuccess(() => openThen = vault.isUnlocked || opened!.isOpen);
    final unlock = newUnlock();
    await settle();
    expect(await unlock.verifyPin(pb(pin)), isFalse);
    expect(opened, isNotNull);
    expect(openThen, isFalse, reason: 'it has closed by the time the PIN is counted');
    expect(vault.isUnlocked, isFalse);
    expect(unlock.state, AccessState.locked);
    expect(unlock.failedAttempts, 1);
    await sub.cancel();
    unlock.dispose();
  });

  test('panic lock wipes the session', () async {
    final unlock = newUnlock();
    await settle();
    await unlock.verifyPin(pb(pin));
    final session = vault.session!;
    unlock.triggerPanicLock();
    await settle();
    expect(unlock.state, AccessState.quickLocked);
    expect(vault.isUnlocked, isFalse);
    expect(session.isOpen, isFalse);
    expect(() => session.entries, throwsStateError);
    unlock.dispose();
  });

  group('VaultProvider over the container', () {
    test('notes, rename, favourite, search and delete', () async {
      final unlock = newUnlock();
      await settle();
      await unlock.verifyPin(pb(pin));
      final vp = VaultProvider(vaultService: vault);
      await vp.loadVault();

      await vp.saveNote(title: 'Café ☕ notes', content: "line1\nline2 '; DROP TABLE x; -- 🚀");
      await vp.saveNote(title: 'Seeds', content: 'abandon ability able', category: ItemKind.keySecret);
      expect(vp.allItems.length, 2);
      final note = vp.notes.single;
      await vp.renameItem(note, 'Renamed');
      await vp.toggleFavorite(vp.notes.single);
      expect(vp.notes.single.title, 'Renamed');
      expect(vp.notes.single.isFavorite, isTrue);

      vp.setSearchQuery('DROP TABLE');
      expect(vp.filteredItems.single.title, 'Renamed');
      vp.clearFilters();

      // Survives lock / unlock.
      unlock.lockVault();
      await settle();
      expect(vp.allItems, isEmpty);
      await unlock.verifyPin(pb(pin));
      await vp.loadVault();
      expect(vp.notes.single.content, contains('🚀'));

      await vp.deleteItem(vp.keySecrets.single);
      expect(vp.allItems.length, 1);
      unlock.dispose();
    });

    test('import streams a file in and exports it back out', () async {
      final unlock = newUnlock();
      await settle();
      await unlock.verifyPin(pb(pin));
      final vp = VaultProvider(vaultService: vault);
      await vp.loadVault();

      final src = File('${tmp.path}/doc.pdf');
      await src.writeAsBytes(List.generate(200000, (i) => i % 251));
      final progress = <double>[];
      vp.addListener(() {
        if (vp.importProgress != null) progress.add(vp.importProgress!);
      });
      final item = await vp.importFile(
        sourceFile: src,
        title: 'doc.pdf',
        category: ItemKind.document,
        mimeType: 'application/pdf',
      );
      expect(progress.last, 1.0);
      expect(await vp.readDecryptedBytes(item), await src.readAsBytes());

      final out = File('${tmp.path}/out.bin');
      expect(await vp.exportFile(item, FileExportSink(out), (await ExportPin.leave(vault.session!, () async => false))!, location: out.uri.toString()), isTrue);
      expect(await out.readAsBytes(), await src.readAsBytes());
      // Listed in the vault, so it can be deleted from there later.
      final listed = ExportLog.records(vault.session!).single;
      expect(listed.title, 'doc.pdf');
      expect(listed.location, out.uri.toString());
      expect(listed.size, 200000);
      unlock.dispose();
    });

    test('decoy PIN shows only decoy content, through the same UI type path', () async {
      final unlock = newUnlock();
      await settle();
      await unlock.verifyPin(pb(pin));
      final vp = VaultProvider(vaultService: vault);
      await vp.saveNote(title: 'real secret', content: 'evidence');
      await vault.session!.createDecoy(pin: pb('groceries1'));
      unlock.lockVault();
      await settle();

      await Future.delayed(const Duration(milliseconds: 100));
      expect(await unlock.verifyPin(pb('groceries1')), isTrue);
      await vp.loadVault();
      expect(vp.allItems, isEmpty);
      // It could host a decoy of its own, like any vault.
      expect(vault.session!.canManageDecoy, isTrue);
      unlock.dispose();
    });
  });

  test('a fresh install with no container reports not set up', () async {
    final empty = await Directory.systemTemp.createTemp('empty');
    final v = VaultService(
      crypto: VaultCrypto(minPinLength: 1, maxPinLength: 64, binding: FixedDeviceBinding()),
      storageDir: () async => empty,
    );
    expect(await v.isSetUp(), isFalse);
    await empty.delete(recursive: true);
  });

  test('auto-lock waits while an import is running', () async {
    await auth.setInactivityTimeout(1);
    final unlock = newUnlock();
    await settle();
    await unlock.verifyPin(pb(pin));
    final release = vault.whileBusy(() => Future.delayed(const Duration(milliseconds: 1600)));
    await Future.delayed(const Duration(milliseconds: 1300));
    expect(vault.isUnlocked, isTrue, reason: 'busy: must not lock');
    await release;
    await Future.delayed(const Duration(milliseconds: 1300));
    expect(vault.isUnlocked, isFalse, reason: 'idle again: locks');
    unlock.dispose();
  });

  test('wrong-device binding means even the right PIN fails', () async {
    final other = VaultService(
      crypto: VaultCrypto(minPinLength: 1, maxPinLength: 64, 
        binding: FixedDeviceBinding(CryptoPrimitives.randomBytes(32)),
        pinParams: KdfParams.testing,
      ),
      storageDir: () async => tmp,
    );
    expect(await other.unlockWithPin(pb(pin)), isNull);
  });
}
