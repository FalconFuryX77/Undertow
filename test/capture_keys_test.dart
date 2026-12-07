// The hidden recorder's capture keys, on the Dart side: the setting is
// kept and passed to the Android service, and a photo the keys staged
// while the vault was locked moves in as a photo, once.
//
// A fake recorder stands in for the Android service (the pattern of
// recorder_ownership_test.dart): it keeps the arm arguments and staged
// photos, and "opens" a staged photo only for the key pair it was sealed to.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'support/pins.dart';

/// The start of a JPEG and some bytes: the import does not decode it.
final Uint8List fakeJpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4, 5, 0xFF, 0xD9]);
final DateTime takenAt = DateTime(2026, 12, 5, 14, 3, 9);

class FakeCameraRecorder {
  Map<String, Object?>? armArgs;
  int pairs = 0;

  /// Staged photos: id → the public key each is sealed to.
  final Map<String, Uint8List> staged = {};

  /// Like an app killed between moving a file in and removing its staging copy.
  bool discardFails = false;
  int discards = 0;

  static String hex(Uint8List b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  Future<Object?> handle(MethodCall call) async {
    final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
    switch (call.method) {
      case 'status':
        return {'armed': armArgs != null, 'recording': false, 'startedAt': 0, 'triggers': 0};
      case 'keyPair':
        pairs++;
        final pub = Uint8List.fromList(List.filled(16, pairs));
        return {'pub': pub, 'priv': Uint8List.fromList(List.filled(8, pairs + 100))};
      case 'arm':
        armArgs = a;
        return null;
      case 'pending':
        return [
          for (final e in staged.keys) {'id': e, 'size': fakeJpeg.length, 'modified': 0},
        ];
      case 'open':
        final k = staged[a['id']];
        if (k == null || hex(k) != hex(a['pub'] as Uint8List)) return null;
        return {'photo': true, 'data': Uint8List.fromList(fakeJpeg), 'startedAt': takenAt.millisecondsSinceEpoch};
      case 'discard':
        discards++;
        if (!discardFails) staged.remove(a['id']);
        return null;
    }
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pin = '482913';
  late Directory tmp;
  late VaultService vault;
  late VaultProvider provider;
  late FakeCameraRecorder rec;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('capture_keys');
    vault = VaultService(
      crypto: VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    );
    provider = VaultProvider(vaultService: vault);
    rec = FakeCameraRecorder();
    VaultRecorder.debugAvailable = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app.vault/recorder'), rec.handle);
    await vault.create(pin: pb(pin), initialChunks: 48);
  });

  tearDown(() async {
    VaultRecorder.debugAvailable = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app.vault/recorder'), null);
    await vault.lock();
    provider.dispose();
    await tmp.delete(recursive: true);
  });

  test('a staged photo moves in as an image taken while locked, and only once', () async {
    final s = vault.session!;
    rec.staged['photo-1'] = await RecordingKeys.publicKey(s);
    // The staging copy survives the first import, as if the app was killed
    // before it could be removed.
    rec.discardFails = true;

    expect(await provider.importRecordings(), 1);
    final items = s.entries.map((e) => e.item).toList();
    expect(items, hasLength(1));
    final photo = items.single;
    expect(photo.title, 'Photo 2026-12-05 14.03.09 (while locked).jpg');
    expect(photo.category, VaultCategory.image);
    expect(photo.mimeType, 'image/jpeg');
    expect(photo.tags, containsAll(<String>['camera', 'while-locked']));
    expect(photo.tags, isNot(contains('recording')));
    expect(photo.createdAt, takenAt);
    expect(await s.readAll(s.entryById(photo.id)!), fakeJpeg);

    // Next time the vault opens, the same staged photo is not imported again
    // and its staging copy is removed.
    rec.discardFails = false;
    expect(await provider.importRecordings(), 0);
    expect(s.entries, hasLength(1));
    expect(rec.staged, isEmpty);
  });

  test('capture keys survive save and load, count as usable and reach the service', () async {
    var s = vault.session!;
    const keys = TriggerSettings(capture: true);
    expect(keys.isUsable, isTrue);
    // Even with no counted volume trigger and no assistant button.
    expect(const TriggerSettings(button: 0, capture: true).isUsable, isTrue);
    expect(const TriggerSettings(button: 0).isUsable, isFalse);

    await keys.save(s);
    // Kept in the vault itself: still there after it is locked and opened.
    await vault.lock();
    s = (await vault.unlockWithPin(pb(pin)))!;
    final loaded = TriggerSettings.of(s);
    expect(loaded.capture, isTrue);
    expect(loaded, keys);
    await const TriggerSettings().save(s);
    expect(TriggerSettings.of(s).capture, isFalse);

    await VaultRecorder.arm(await RecordingKeys.publicKey(s), trigger: loaded);
    expect(rec.armArgs!['capture'], isTrue);
    await VaultRecorder.arm(await RecordingKeys.publicKey(s), trigger: const TriggerSettings());
    expect(rec.armArgs!['capture'], isFalse);
  });
}
