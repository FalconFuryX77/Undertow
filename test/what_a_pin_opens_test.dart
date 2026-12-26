// A PIN typed on the cover over a vault that a restore keeps open
// (VaultService.whatOpens): it is only looked up. The open vault stays as
// it is, nothing else is opened, and it answers even while the restore
// waits for the server.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/eraser.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';

import 'support/pins.dart';

const realPin = '48291357', decoyPin = '11122233', duressPin = '99900011';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late VaultService vault;
  final stopTags = <Uint8List>[];
  final defaultErase = PhoneEraser.erase;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('what_opens');
    vault = VaultService(
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    )..onWrongPin = (tag) async => stopTags.add(tag);
    stopTags.clear();
    final s = await vault.create(pin: pb(realPin), initialChunks: 48);
    await s.createDecoy(pin: pb(decoyPin));
    await s.setDuressPin(pb(duressPin));
  });

  tearDown(() async {
    PhoneEraser.erase = defaultErase;
    await vault.lock();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  Future<List<int>> file() async => (await vault.containerFile()).readAsBytes();

  test('its own PIN, another vault\'s, and one that opens nothing', () async {
    final open = vault.session;
    final before = await file();
    expect(await vault.whatOpens(pb(realPin)), PinOpens.thisVault);
    expect(await vault.whatOpens(pb(decoyPin)), PinOpens.anotherVault);
    expect(stopTags, isEmpty);
    expect(await vault.whatOpens(pb('00000000')), PinOpens.nothing);
    expect(stopTags, isNotEmpty, reason: 'it may be the stop code of the locked upload, as at any lock screen');
    expect(vault.isStillOpen(open), isTrue, reason: 'the vault is not locked by it');
    expect(await file(), before, reason: 'nothing is written');
  });

  test('from the decoy: the real PIN opens another vault', () async {
    await vault.unlockWithPin(pb(decoyPin));
    expect(await vault.whatOpens(pb(realPin)), PinOpens.anotherVault);
    expect(await vault.whatOpens(pb(decoyPin)), PinOpens.thisVault);
  });

  test('it answers while a file being restored waits for the server', () async {
    final hold = Completer<Uint8List>();
    final item = VaultItem(
      id: 'f',
      title: 'report.pdf',
      category: ItemKind.document,
      mimeType: 'application/pdf',
      fileSizeBytes: 3,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );
    final importing = vault.session!.importStream(3, item, (_) => hold.future);
    expect(await vault.whatOpens(pb(realPin)).timeout(const Duration(seconds: 10)), PinOpens.thisVault);
    hold.complete(Uint8List(3));
    await importing;
    expect(vault.session!.entries.map((e) => e.item.title), ['report.pdf']);
  });

  test('the duress PIN locks the vault and erases everything', () async {
    bool? openAtErase;
    PhoneEraser.erase = () async => openAtErase = vault.isUnlocked;
    await expectLater(vault.whatOpens(pb(duressPin)), throwsA(isA<PhoneErasedException>()));
    expect(openAtErase, isFalse);
    expect(vault.isUnlocked, isFalse);
  });
}
