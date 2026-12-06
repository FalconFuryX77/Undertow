// Certificate pinning on a real phone or emulator (Stage 4b): the app's own
// connections and the background sender (Outbox.kt), against a TLS server
// on the PC with a TEST-ONLY certificate (packages/sync_core/test/tls).
//
//   python -m uvicorn app.main:create_app --factory --port 8443 \
//     --ssl-keyfile ../packages/sync_core/test/tls/right.key \
//     --ssl-certfile ../packages/sync_core/test/tls/right.pem      (in server/)
//   adb reverse tcp:8443 tcp:8443
//   bash tool/device_test.sh integration_test/pinning_device_test.dart <device> \
//     --dart-define=SYNC_SERVER='https://127.0.0.1:8443#pin=<right>' \
//     --dart-define=SYNC_WRONG_PIN=<impostor>  --dart-define=SYNC_INVITE=dev-invite
import 'dart:math';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sync_core/sync_core.dart';
import 'support/pins.dart';

const server = String.fromEnvironment('SYNC_SERVER');
const wrongPin = String.fromEnvironment('SYNC_WRONG_PIN');
const invite = String.fromEnvironment('SYNC_INVITE');

VaultItem _item(String id, String title, String mime, VaultCategory c) => VaultItem(
      id: id,
      title: title,
      category: c,
      mimeType: mime,
      fileSizeBytes: 0,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );

void say(String s) {
  // ignore: avoid_print
  print('[pin] $s');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a pinned server: the app and the background sender, the right key and a wrong one', (t) async {
    if (server.isEmpty || wrongPin.isEmpty) {
      markTestSkipped('needs --dart-define=SYNC_SERVER (pinned https) and SYNC_WRONG_PIN');
      return;
    }
    expect(ServerAddress.parse(server).pinned, isTrue);
    const outbox = PlatformOutbox();
    await outbox.stop();
    const ch = MethodChannel('app.vault/outbox');
    final dir = await getTemporaryDirectory();
    final crypto = VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8);
    const fast = RetryPolicy(maxAttempts: 2, initialBackoff: Duration(milliseconds: 50), maxBackoff: Duration(milliseconds: 100));
    final sync = VaultSync(retry: fast);
    Future<void> until(Future<bool> Function() ok, String what, {int seconds = 120}) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (!await ok()) {
        if (DateTime.now().isAfter(end)) fail('Timed out waiting for $what');
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }

    final file = File('${dir.path}/pin_${DateTime.now().microsecondsSinceEpoch}.bin');
    final s = await VaultContainer.create(file, crypto, pin: pb('pinned-real-1'), initialChunks: 64);
    final wrongFile = File('${dir.path}/pinw_${DateTime.now().microsecondsSinceEpoch}.bin');
    final w = await VaultContainer.create(wrongFile, crypto, pin: pb('pinned-wrong-2'), initialChunks: 64);
    try {
      // ── The app, with the right pin ──
      await sync.connect(s, server: server, recoverySecret: VaultSync.newRecoverySecret(), invite: invite);
      expect(VaultSync.isPinned(s), isTrue);
      await s.upsertItem(_item('n1', 'Note', 'text/plain', VaultCategory.note).copyWith(content: 'pinned'));
      final first = await sync.backupAll(s);
      expect(first.uploaded, 1);
      expect((await sync.queueStatus(s)), isNotNull, reason: 'the background sender is armed, with the pins');
      say('app, right pin: ${first.uploaded} uploaded, sender armed');

      // ── The background sender, with the right pin ──
      final real = Map<String, dynamic>.from(s.extras['sync.config'] as Map);
      await s.putExtra('sync.config', {...real, 'server': 'http://127.0.0.1:1'});
      final photo = Uint8List.fromList(List.generate(150000, (i) => Random(3).nextInt(256)));
      await s.importBytes(photo, _item('pic', 'photo.jpg', 'image/jpeg', VaultCategory.image));
      final q = await sync.backupAll(s);
      expect(q.queued, 1);
      await s.putExtra('sync.config', real);
      await outbox.kick();
      await until(() async => (await outbox.status()).count == 0, 'the background sender to empty the queue over pinned TLS');
      final settled = await sync.backupAll(s);
      expect(settled.uploaded, 0, reason: 'the background sender delivered it');
      expect(VaultSync.alarm(s), isNull);
      say('sender, right pin: queue emptied, nothing left to send');

      // ── The background sender, with a key that is not the server's ──
      final armId = (s.extras['sync.locked'] as Map)['arm'] as String;
      final st0 = await outbox.status();
      await ch.invokeMethod<void>('arm', {
        'server': ServerAddress.parse(server).uri.toString(),
        'pins': [wrongPin],
        'tor': false,
        'token': 'not-a-real-token',
        'expires': st0.expires!.millisecondsSinceEpoch,
        'arm': armId,
        'stop': null,
      });
      expect(await outbox.enqueue(log: false, id: 'ab' * 32, data: Uint8List.fromList(List.filled(100, 1))), isTrue);
      await outbox.kick();
      await until(() async => (await outbox.status()).refused != null, 'the background sender to refuse the key');
      final st1 = await outbox.status();
      expect(st1.refused, 'pin');
      expect(st1.count, 1, reason: 'nothing was sent');
      say('sender, wrong pin: refused (${st1.refused}), ${st1.count} entry kept');
      for (final e in await outbox.entries()) {
        await outbox.remove(e.name);
      }
      // The vault, open, sees it and says so; this backup gets through
      // (right pin), so the sender is armed again.
      await sync.backupAll(s);
      expect(VaultSync.alarm(s)?.kind, 'pin');
      expect((await outbox.status()).refused, isNull, reason: 'armed again');
      say('vault: alarm ${VaultSync.alarm(s)?.kind}, sender armed again');

      // ── The app, with a key that is not the server's ──
      final wrongAddress = '${ServerAddress.parse(server).uri}#pin=$wrongPin';
      Object? error;
      try {
        await sync.connect(w, server: wrongAddress, recoverySecret: VaultSync.newRecoverySecret(), invite: invite);
      } catch (e) {
        error = e;
      }
      expect(error, isA<SyncSetupException>());
      expect((error as SyncSetupException).message, contains('not the one this vault was given'));
      expect(VaultSync.isPinned(w), isFalse, reason: 'not connected');
      say('app, wrong pin: ${error.message}');
    } finally {
      await outbox.stop();
      await s.close();
      await w.close();
      for (final f in [file, wrongFile]) {
        if (f.existsSync()) f.deleteSync();
      }
    }
  });
}
