import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/config/features.dart';
import 'package:gesture_unlock/models/vault_state.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'support/pins.dart';

/// Every lock of an open vault ends the app's main process once the vault
/// has closed (P1). The process end itself is Android's (MainActivity
/// endProcess, checked on the emulator by tool/lock_process_test.sh); here,
/// that every lock path asks for it, after the session is closed, and that
/// nothing asks for it when no vault was open.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pin = 'correct horse';

  late Directory tmp;
  late VaultService vault;
  late AuthService auth;
  late List<bool> ends; // for each end request: was the vault still open?

  UnlockProvider newUnlock({Stream<AccelerometerEvent>? accel}) => UnlockProvider(
        vaultService: vault,
        authService: auth,
        shakeDetector: ShakeDetector(accelStream: accel ?? const Stream.empty()),
        afterLock: () async => ends.add(vault.isUnlocked),
      );

  Future<void> eventually(bool Function() cond, String what) async {
    final end = DateTime.now().add(const Duration(seconds: 15));
    while (!cond()) {
      if (DateTime.now().isAfter(end)) fail('timed out waiting for: $what');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('lock_ends_process');
    auth = AuthService();
    ends = [];
    vault = VaultService(
      crypto: VaultCrypto(minPinLength: 1, maxPinLength: 64, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    );
    await vault.create(pin: pb(pin), initialChunks: 16);
    await vault.lock();
  });

  tearDown(() async {
    await vault.lock();
    await tmp.delete(recursive: true);
  });

  test('production builds end the process on lock (the switch defaults on)', () {
    // Test runs inside `flutter test` turn it off with a dart-define; a
    // plain `flutter test` (as here) must see the shipped default.
    expect(Features.endProcessOnLock, isTrue);
  });

  test('the lock button ends the process, after the vault has closed', () async {
    final unlock = newUnlock();
    expect(await unlock.verifyPin(pb(pin)), isTrue);
    unlock.lockVault();
    await eventually(() => ends.isNotEmpty, 'an end request');
    expect(ends, [false], reason: 'asked once, and only once the vault was closed');
    unlock.dispose();
  });

  test('a shake (panic lock) ends the process', () async {
    final accel = StreamController<AccelerometerEvent>.broadcast();
    final unlock = newUnlock(accel: accel.stream);
    expect(await unlock.verifyPin(pb(pin)), isTrue);
    accel.add(AccelerometerEvent(32.0, 18.0, 9.8));
    await eventually(() => ends.isNotEmpty, 'an end request');
    expect(unlock.state, isNot(UnlockState.unlocked));
    expect(ends, [false]);
    unlock.dispose();
    await accel.close();
  });

  test('switching away from an open vault ends the process', () async {
    final unlock = newUnlock();
    expect(await unlock.verifyPin(pb(pin)), isTrue);
    unlock.onAppPaused();
    await eventually(() => ends.isNotEmpty, 'an end request');
    expect(ends, [false]);
    unlock.dispose();
  });

  test('the inactivity timeout ends the process', () async {
    await auth.setInactivityTimeout(1);
    final unlock = newUnlock();
    await unlock.reloadSettings();
    expect(await unlock.verifyPin(pb(pin)), isTrue);
    await eventually(() => ends.isNotEmpty, 'an end request after the timeout');
    expect(vault.isUnlocked, isFalse);
    expect(ends, [false]);
    unlock.dispose();
  });

  test('an unlock that finished after the app went to the background ends the process', () async {
    final unlock = newUnlock();
    unlock.onAppPaused(); // cover in the background: no vault, no end
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(ends, isEmpty);
    expect(await unlock.verifyPin(pb(pin)), isFalse);
    await eventually(() => ends.isNotEmpty, 'an end request');
    expect(ends, [false]);
    unlock.dispose();
  });

  test('with no vault open, locking (the cover going to the background) leaves the process alone', () async {
    final unlock = newUnlock();
    unlock.onAppPaused();
    unlock.lockVault();
    unlock.triggerPanicLock();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(ends, isEmpty);
    unlock.dispose();
  });

  test('the request reaches Android only through the security channel, and only on Android', () async {
    // On the desktop (here) nothing is sent: there is no process to end.
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.example.secretvault/security'),
      (c) async {
        calls.add(c.method);
        return true;
      },
    );
    final unlock = UnlockProvider(
      vaultService: vault,
      authService: auth,
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
    );
    expect(await unlock.verifyPin(pb(pin)), isTrue);
    unlock.lockVault();
    await eventually(() => !vault.isUnlocked, 'the lock');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(calls.where((m) => m == 'endProcess'), Platform.isAndroid ? isNotEmpty : isEmpty);
    unlock.dispose();
  });
}
