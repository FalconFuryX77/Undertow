// Certificate pinning on a real phone or emulator (Stage 4b): the app's own
// connections and the background sender (Outbox.kt), against TLS servers on
// the PC with TEST-ONLY certificates (packages/sync_core/test/tls): the
// server, and an impostor with a certificate for the same name from the
// same CA. A switch (tool/tls_switch.py) decides which one answers on the
// address the vault was given. Run it with tool/pinning_test.sh <device>,
// which starts all of that and checks the impostor received no request.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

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

/// The switch's control address (tool/tls_switch.py).
const switchUrl = String.fromEnvironment('SYNC_SWITCH');

Future<Map<String, dynamic>> _switch(String path) async {
  final c = HttpClient();
  try {
    final r = await (await c.getUrl(Uri.parse('$switchUrl$path'))).close();
    return jsonDecode(await r.transform(utf8.decoder).join()) as Map<String, dynamic>;
  } finally {
    c.close();
  }
}

Future<int> _impostorConnections() async => ((await _switch('/stats'))['connections'] as Map)['impostor'] as int;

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
    if (server.isEmpty || wrongPin.isEmpty || switchUrl.isEmpty) {
      markTestSkipped('run through tool/pinning_test.sh');
      return;
    }
    expect(ServerAddress.parse(server).pinned, isTrue);
    // Asking Orbot runs off the main thread (TorProxy.query refuses to run
    // on it). Orbot is not on the test emulator.
    final orbot = await const MethodChannel('app.vault/outbox').invokeMapMethod<String, Object?>('orbot', {'signer': null});
    expect(orbot?['decision'], 'notInstalled');
    const outbox = PlatformOutbox();
    await outbox.stop();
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

      // ── The background sender meets a server with another key ──
      // (as on a network that intercepts, or a Wi-Fi login page): it sends
      // nothing there, notes it, and keeps trying; once the real server
      // answers again, the queue goes, with no unlock.
      await _switch('/to/impostor');
      await s.putExtra('sync.config', {...real, 'server': 'http://127.0.0.1:1'});
      await s.upsertItem(_item('n2', 'Later', 'text/plain', VaultCategory.note).copyWith(content: 'while away'));
      expect((await sync.backupAll(s)).queued, 1);
      await s.putExtra('sync.config', real);
      final waiting = (await outbox.status()).count;
      expect(waiting, greaterThan(0));
      final before = await _impostorConnections();
      await outbox.kick();
      await until(() async => (await outbox.status()).refused != null, 'the background sender to refuse the key');
      expect((await outbox.status()).refused, 'pin');
      expect((await outbox.status()).count, waiting, reason: 'nothing was sent');
      // Tried again later (WorkManager's backoff), still sending nothing.
      await until(() async => await _impostorConnections() >= before + 2, 'the background sender to try again', seconds: 240);
      expect((await outbox.status()).count, waiting);
      say('sender, wrong key: refused (pin), ${await _impostorConnections() - before} connections reached the impostor, no request; ${(await outbox.status()).count} entries kept');
      // The real server is back: the queue goes by itself.
      await _switch('/to/right');
      await until(() async => (await outbox.status()).count == 0, 'the queue to empty once the right server answers', seconds: 420);
      expect((await outbox.status()).refused, 'pin', reason: 'kept until the vault has shown it');
      say('sender, right server back: queue emptied without an unlock; refusal still noted');
      // The vault, open, shows it, and arms the sender again.
      final after = await sync.backupAll(s);
      expect(after.uploaded, 0, reason: 'the background sender delivered it');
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
