// The rule "the upload queue belongs to the vault that was open last" has to
// hold through the app's real wiring: any unlock, of any vault, with or
// without a backup account, and with no network.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/auto_backup.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/eraser.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'support/pins.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const realPin = '482913', decoyPin = '111222', duressPin = '999000';
  late Directory tmp;
  late VaultService vault;
  late MemoryOutbox outbox;
  late AutoBackup auto;

  Future<void> eventually(bool Function() ok, String what) async {
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) fail('timed out waiting for: $what');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// A queue as the real vault would have left it, with something waiting.
  Future<void> leaveQueue() async {
    await outbox.arm(
      server: 'https://backup.example.org',
      tor: false,
      token: 'upload-only-login',
      expires: DateTime.now().add(const Duration(days: 10)),
      armId: 'the-real-vaults-queue',
      stopTag: Uint8List.fromList([1, 2, 3]),
    );
    await outbox.enqueue(log: false, id: 'ab' * 32, data: Uint8List(64));
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('queue_wiring');
    vault = VaultService(
      crypto: VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    );
    outbox = MemoryOutbox();
    auto = AutoBackup(vaults: vault, sync: VaultSync(outbox: outbox));
    final s = await vault.create(pin: pb(realPin), initialChunks: 48);
    await s.createDecoy(pin: pb(decoyPin));
    await s.setDuressPin(pb(duressPin));
    await vault.lock();
  });

  tearDown(() async {
    auto.dispose();
    await vault.lock();
    await tmp.delete(recursive: true);
  });

  test('opening the decoy leaves no queue, login or stop code of another vault on the phone', () async {
    await leaveQueue();
    expect(await vault.unlockWithPin(pb(decoyPin)), isNotNull);
    await eventually(() => outbox.state == null, 'the other vault’s queue to be wiped');
    expect(outbox.queue, isEmpty);
  });

  test('a duress PIN opens nothing: the eraser takes the queue with everything else (Stage 4d)', () async {
    await leaveQueue();
    var erased = 0;
    final before = PhoneEraser.erase;
    PhoneEraser.erase = () async => erased++;
    addTearDown(() => PhoneEraser.erase = before);
    await expectLater(vault.unlockWithPin(pb(duressPin)), throwsA(isA<PhoneErasedException>()));
    expect(erased, 1);
    expect(vault.session, isNull, reason: 'no vault opened');
    // On the phone the eraser shreds the queue (Eraser.kt, EraserTest);
    // nothing in Dart opened a vault that could have touched it.
  });

  test('a wrong PIN touches nothing', () async {
    await leaveQueue();
    expect(await vault.unlockWithPin(pb('000000')), isNull);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(outbox.state, isNotNull);
    expect(outbox.queue.length, 1);
  });
}
