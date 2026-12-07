// Sealed mode in the vault list: an item sealed away by a backup running in
// the background (no screen asked for it) leaves the list at once, and its
// number is shown instead (VaultProvider listens to the vault's commits).
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/sealed_mode.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';

import 'support/pins.dart';

void main() {
  test('a sealed release in the background removes the item from the list and counts it', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    FlutterSecureStorage.setMockInitialValues({});
    final tmp = await Directory.systemTemp.createTemp('sealed_list');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final vault = VaultService(
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8, minPinLength: 6),
      storageDir: () async => tmp,
    );
    final s = await vault.create(pin: pb('12345678'), initialChunks: 16);
    final provider = VaultProvider(vaultService: vault);
    addTearDown(provider.dispose);

    final data = Uint8List.fromList(List.generate(5000, (i) => i & 0xff));
    VaultItem item(String id) => VaultItem(
          id: id,
          title: '$id.mp4',
          category: VaultCategory.video,
          mimeType: 'video/mp4',
          fileSizeBytes: data.length,
          createdAt: DateTime(2026, 1, 1),
          updatedAt: DateTime(2026, 1, 1),
        );
    await s.importBytes(data, item('a'));
    await s.importBytes(data, item('b'));
    provider.refresh();
    expect(provider.allItems.map((i) => i.id).toSet(), {'a', 'b'});
    var notified = 0;
    provider.addListener(() => notified++);

    // What VaultSync._releaseSealed does, without a screen involved.
    final macKey = Uint8List(32)..fillRange(0, 32, 5);
    final mac = hex((await Hmac.sha256().calculateMac(data, secretKey: SecretKeyData(macKey))).bytes);
    await s.release('a', ReleasedRecord(manifestId: 'm', version: 'v', mac: mac, size: data.length), macKey: macKey);
    await s.putExtra(SealedSettings.itemsKey, ['a']);
    await Future<void>.delayed(Duration.zero);

    expect(provider.allItems.map((i) => i.id).toList(), ['b']);
    expect(provider.sealedCount, 1);
    expect(notified, greaterThan(0));
    await vault.lock();
  });
}

String hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
