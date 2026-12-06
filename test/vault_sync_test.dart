// The app's backup path end to end on the desktop: a real vault container,
// the real sync server (python + uvicorn, started here), and an independent
// restore with the recovery secret through the sync engine.
//
// Needs `pip install -r server/requirements.txt`. Skipped if the server
// can't be started.
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/auto_backup.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/previews.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';
import 'package:sync_core/sync_core.dart';
import 'support/pins.dart';

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

VaultItem fileItem(String id, String title, String mime, VaultCategory category) => VaultItem(
      id: id,
      title: title,
      category: category,
      mimeType: mime,
      fileSizeBytes: 0,
      createdAt: DateTime(2026, 11, 1),
      updatedAt: DateTime(2026, 11, 1),
    );

void main() {
  late Directory tmp;
  late VaultCrypto crypto;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('vault_sync');
    crypto = VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 16);
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<VaultSession> newVault() =>
      VaultContainer.create(File('${tmp.path}/c.bin'), crypto, pin: pb('482913'), initialChunks: 64);

  group('vault building blocks for backup', () {
    test('readRange returns exactly the requested bytes across chunk boundaries', () async {
      final s = await newVault();
      final data = noise(3 * 65508 + 4321, 3);
      final src = File('${tmp.path}/a.bin')..writeAsBytesSync(data);
      final entry = await s.importFile(src, fileItem('a', 'a.bin', 'application/octet-stream', VaultCategory.document));
      for (final (off, len) in [
        (0, 1),
        (0, 65508),
        (65500, 20),
        (65508, 65508),
        (100, 150000),
        (data.length - 10, 10),
        (0, data.length),
        (data.length, 0),
      ]) {
        expect(await s.readRange(entry, off, len), data.sublist(off, off + len), reason: '$off+$len');
      }
      expect(() => s.readRange(entry, data.length - 5, 10), throwsRangeError);
      await s.close();
    });

    test('per-vault settings are encrypted with the vault and survive a lock', () async {
      final s = await newVault();
      await s.putExtra('sync.config', {'server': 'https://SERVERMARKER.example', 'n': 3});
      await s.createDecoy(pin: pb('111222'));
      await s.close();

      final raw = latin1.decode(await File('${tmp.path}/c.bin').readAsBytes());
      expect(raw.contains('SERVERMARKER'), isFalse);

      final c = VaultContainer(File('${tmp.path}/c.bin'), crypto);
      final real = (await c.unlockWithPin(pb('482913')))!;
      expect(real.extras['sync.config'], {'server': 'https://SERVERMARKER.example', 'n': 3});
      await real.putExtra('sync.config', null);
      expect(real.extras.containsKey('sync.config'), isFalse);
      await real.close();

      // The decoy sees none of the real vault's settings.
      final decoy = (await c.unlockWithPin(pb('111222')))!;
      expect(decoy.extras, isEmpty);
      await decoy.close();
    });
  });

  group('backup to a real server', () {
    Process? server;
    late Uri serverUrl;
    late Directory serverData;

    setUpAll(() async {
      serverData = await Directory.systemTemp.createTemp('vault_sync_server');
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();
      try {
        server = await Process.start(
          'python',
          ['-m', 'uvicorn', 'app.main:create_app', '--factory', '--port', '$port', '--log-level', 'warning'],
          workingDirectory: '${Directory.current.path}/server',
          environment: {
            'SYNC_DB_URL': 'sqlite:///${serverData.path.replaceAll('\\', '/')}/sync.db',
            'SYNC_BLOB_DIR': '${serverData.path}/blobs',
            'SYNC_STAGING_DIR': '${serverData.path}/staging',
          },
        );
        server!.stderr.drain<void>();
        server!.stdout.drain<void>();
      } catch (_) {
        server = null;
        return;
      }
      serverUrl = Uri.parse('http://127.0.0.1:$port');
      final client = HttpClient();
      var up = false;
      for (var i = 0; i < 80 && !up; i++) {
        try {
          final r = await (await client.getUrl(serverUrl.resolve('/health'))).close();
          up = r.statusCode == 200;
          await r.drain<void>();
        } catch (_) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
      }
      client.close(force: true);
      if (!up) {
        server!.kill();
        server = null;
      }
    });

    tearDownAll(() async {
      server?.kill();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      try {
        await serverData.delete(recursive: true);
      } catch (_) {}
    });

    test('vault items go up encrypted, come back identical, and re-runs send almost nothing', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final session = await newVault();
      final video = noise(2 * 1024 * 1024 + 777, 11);
      final photo = noise(300000, 12);
      await session.importFile(
        File('${tmp.path}/v.mp4')..writeAsBytesSync(video),
        fileItem('vid', 'clip.mp4', 'video/mp4', VaultCategory.video),
      );
      await session.importFile(
        File('${tmp.path}/p.jpg')..writeAsBytesSync(photo),
        fileItem('pic', 'photo.jpg', 'image/jpeg', VaultCategory.image),
      );
      const noteText = 'Met the source at the bridge. PLAINTEXTMARKER. ';
      await session.upsertItem(
        fileItem('note', 'Checkpoint notes', 'text/plain', VaultCategory.note).copyWith(content: noteText * 200),
      );
      // The plaintext imports are gone; the vault is the only copy.
      File('${tmp.path}/v.mp4').deleteSync();
      File('${tmp.path}/p.jpg').deleteSync();

      final sync = VaultSync();
      expect(sync.status(session).isConnected, isFalse);
      final secretText = await sync.connect(
        session,
        server: serverUrl.toString(),
        recoverySecret: VaultSync.newRecoverySecret(),
      );
      expect(secretText.split(' ').length, 16);
      final status = sync.status(session);
      expect(status.isConnected, isTrue);

      final first = await sync.backupAll(session);
      expect(first.total, 3);
      expect(first.uploaded, 3);
      expect(sync.status(session).lastItemCount, 3);

      // Nothing readable on the server.
      final stored = Directory('${serverData.path}/blobs').listSync(recursive: true).whereType<File>().toList();
      expect(stored, isNotEmpty);
      for (final f in stored) {
        expect(latin1.decode(f.readAsBytesSync()).contains('PLAINTEXTMARKER'), isFalse);
      }

      // Second run: nothing changed, nothing re-sent.
      final second = await sync.backupAll(session);
      expect(second.uploaded, 0);
      expect(second.unchanged, 3);
      expect(second.wireBytes, lessThan(4096));

      // Rename one item, delete another: only metadata and a delete marker go up.
      await session.upsertItem(session.entryById('pic')!.item.copyWith(title: 'renamed.jpg'));
      await session.delete('note');
      final third = await sync.backupAll(session);
      expect(third.uploaded, 1);
      expect(third.removed, 1);
      expect(third.wireBytes, lessThan(16 * 1024), reason: 'a rename must not re-upload the photo');
      await session.close();

      // "New phone": only the server address, account id and recovery secret.
      final api = SyncApi(serverUrl);
      final identity = await recoverAccess(api, status.account!, unhex(secretText.replaceAll(' ', '')));
      await useIdentity(api, identity);
      final engine = await SyncEngine.create(api: api, keys: await identity.keys(), journal: MemoryJournalStore());
      final out = await engine.restoreAll(Directory('${tmp.path}/restored'));
      final byName = {for (final f in out) f.uri.pathSegments.last: f};
      expect(byName.keys.toSet(), {'clip.mp4', 'renamed.jpg'});
      expect(await byName['clip.mp4']!.readAsBytes(), video);
      expect(await byName['renamed.jpg']!.readAsBytes(), photo);
      api.close();
    });

    test('through Tor (Orbot\'s proxy): every request goes through it; switched off, none do', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      // A stand-in for Orbot's HTTP proxy.
      final seen = <String>[];
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final upstream = HttpClient();
      const hop = {'host', 'connection', 'proxy-connection', 'keep-alive', 'content-length', 'transfer-encoding'};
      proxy.listen((req) async {
        seen.add('${req.method} ${req.uri}');
        final out = await upstream.openUrl(req.method, req.uri);
        req.headers.forEach((k, v) {
          if (!hop.contains(k)) v.forEach((x) => out.headers.add(k, x));
        });
        out.contentLength = req.contentLength;
        await out.addStream(req);
        final resp = await out.close();
        req.response.statusCode = resp.statusCode;
        resp.headers.forEach((k, v) {
          if (!hop.contains(k)) v.forEach((x) => req.response.headers.add(k, x));
        });
        req.response.contentLength = resp.contentLength;
        await req.response.addStream(resp);
        await req.response.close();
      });
      final defaultPort = VaultSync.torProxyPort;
      final defaultProbe = VaultSync.orbot;
      // Orbot stands in: it names the proxy's port (Stage 4b: the port comes
      // from Orbot, not a fixed number).
      VaultSync.orbot = StandInOrbot(port: proxy.port);
      try {
        expect(await VaultSync.torAvailable(), isTrue);
        expect(VaultSync.torProxyPort, proxy.port);
        final s = await VaultContainer.create(File('${tmp.path}/c3.bin'), crypto, pin: pb('333444'), initialChunks: 64);
        final sync = VaultSync();
        await sync.connect(s, server: serverUrl.toString(), recoverySecret: VaultSync.newRecoverySecret(), tor: true);
        expect(VaultSync.usesTor(s), isTrue);
        await s.upsertItem(fileItem('t1', 'One', 'text/plain', VaultCategory.note).copyWith(content: 'via tor'));
        final r = await sync.backupAll(s);
        expect(r.uploaded, 1);
        expect(seen.where((l) => l.contains('/v1/accounts')), isNotEmpty, reason: 'account created through the proxy');
        expect(seen.where((l) => l.contains('/v1/log')), isNotEmpty, reason: 'backup went through the proxy');
        final before = seen.length;
        await sync.setTor(s, false);
        await s.upsertItem(fileItem('t2', 'Two', 'text/plain', VaultCategory.note).copyWith(content: 'direct'));
        await sync.backupAll(s);
        expect(seen.length, before, reason: 'switched off: straight to the server');
        await s.close();
      } finally {
        VaultSync.torProxyPort = defaultPort;
        VaultSync.orbot = defaultProbe;
        await proxy.close(force: true);
        upstream.close(force: true);
      }
      await proxy.close(force: true);
      expect(await VaultSync.torAvailable(), isFalse, reason: 'no Orbot here');
    });

    test('N3: a pinned address; a server with another key is refused, nothing queued', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      const tls = 'packages/sync_core/test/tls'; // TEST-ONLY certificates
      final pins = jsonDecode(File('$tls/pins.json').readAsStringSync()) as Map<String, dynamic>;
      final right = await TlsFront.start('$tls/right', serverUrl);
      final impostor = await TlsFront.start('$tls/impostor', serverUrl);
      final door = await Switchboard.start(right.port);
      try {
        final address = 'https://127.0.0.1:${door.port}#pin=${pins['right']}';
        expect(VaultSync.normalizeServer(address).toString(), address.replaceFirst(':${door.port}#', ':${door.port}/#'));
        final outbox = MemoryOutbox();
        final sync = VaultSync(outbox: outbox);
        final s = await VaultContainer.create(File('${tmp.path}/pin.bin'), crypto, pin: pb('555666'), initialChunks: 64);
        await sync.connect(s, server: address, recoverySecret: VaultSync.newRecoverySecret());
        expect(VaultSync.isPinned(s), isTrue);
        expect(VaultSync.displayAddress(sync.status(s).server!), 'https://127.0.0.1:${door.port}/');
        await s.upsertItem(fileItem('n1', 'One', 'text/plain', VaultCategory.note).copyWith(content: 'one'));
        expect((await sync.backupAll(s)).uploaded, 1);
        expect(right.seen, isNotEmpty);
        // The locked phone's sender is armed with the server (no pin in
        // the address it uses) and the pin.
        expect(outbox.state!['server'], 'https://127.0.0.1:${door.port}/');
        expect(outbox.state!['pins'], [pins['right']]);

        // The attack: someone in the way presents a certificate for the
        // same address, from a CA, with another key.
        door.target = impostor.port;
        await s.upsertItem(fileItem('n2', 'Two', 'text/plain', VaultCategory.note).copyWith(content: 'two'));
        Object? error;
        try {
          await sync.backupAll(s);
        } catch (e) {
          error = e;
        }
        expect(error, isA<SyncSetupException>());
        expect((error as SyncSetupException).message, contains('not the one this vault was given'));
        expect(error.message, isNot(contains('reach')));
        expect(impostor.seen, isEmpty, reason: 'no request, no login reached it');
        expect(outbox.queue, isEmpty, reason: 'not put in the queue as if offline');
        expect(VaultSync.alarm(s)?.kind, 'pin');
        await s.close();
      } finally {
        await door.close();
        await right.close();
        await impostor.close();
      }
    });

    test('N3: without a pin, a certificate the phone refuses is not "no connection"', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final front = await TlsFront.start('packages/sync_core/test/tls/selfmade', serverUrl);
      try {
        final s = await VaultContainer.create(File('${tmp.path}/cert.bin'), crypto, pin: pb('666777'), initialChunks: 64);
        final sync = VaultSync(outbox: MemoryOutbox());
        await expectLater(
          sync.connect(s, server: 'https://127.0.0.1:${front.port}', recoverySecret: VaultSync.newRecoverySecret()),
          throwsA(isA<SyncSetupException>().having((e) => e.message, 'message', contains('certificate'))),
        );
        expect(front.seen, isEmpty);
        expect(VaultSync.isPinned(s), isFalse);
        await s.close();
      } finally {
        await front.close();
      }
    });

    test('P4: a silent Orbot (17.9.6 and later): the default port 8118, if something listens there', () async {
      final defaultProbe = VaultSync.orbot;
      HttpServer? tunnel;
      try {
        // What the phone reports for an Orbot that never answers.
        VaultSync.orbot = const StandInOrbot(signer: 'aa', silent: true);
        // Nothing on 8118: Orbot isn't running, nothing is used.
        HttpServer probe;
        try {
          probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 8118);
        } on SocketException {
          markTestSkipped('port 8118 is taken on this PC');
          return;
        }
        await probe.close(force: true);
        expect(await VaultSync.findTor(expectedSigner: 'aa'), contains("isn't running"));
        expect(VaultSync.torProxyPort, isNull);
        // Orbot's tunnel up on 8118: used, marked as not confirmed by Orbot.
        tunnel = await HttpServer.bind(InternetAddress.loopbackIPv4, 8118);
        expect(await VaultSync.findTor(expectedSigner: 'aa'), isNull);
        expect(VaultSync.torProxyPort, 8118);
        expect(VaultSync.torPortConfirmed, isFalse);
        // Another app under Orbot's name: refused, even with a listener.
        VaultSync.orbot = const StandInOrbot(signer: 'bb', silent: true);
        expect(await VaultSync.findTor(expectedSigner: 'aa'), BackupAlarm.orbotMessage);
        expect(VaultSync.torProxyPort, isNull);
      } finally {
        VaultSync.orbot = defaultProbe;
        VaultSync.torProxyPort = null;
        await tunnel?.close(force: true);
      }
    });

    test('P4: Tor goes only where Orbot says, and only to the Orbot seen before', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      // Something listening on Orbot's old fixed port, and on another one:
      // before, the app sent everything to 8118, whoever listened there.
      final squatter = <String>[];
      // On Orbot's old fixed port if it is free here, so a fallback to it
      // would be seen.
      HttpServer fake;
      try {
        fake = await HttpServer.bind(InternetAddress.loopbackIPv4, 8118);
      } on SocketException {
        fake = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      }
      fake.listen((req) async {
        squatter.add('${req.method} ${req.uri}');
        req.response.statusCode = 502;
        await req.response.close();
      });
      final defaultProbe = VaultSync.orbot;
      try {
        final s = await VaultContainer.create(File('${tmp.path}/p4.bin'), crypto, pin: pb('444555'), initialChunks: 64);
        final sync = VaultSync(outbox: MemoryOutbox());
        await sync.connect(s, server: serverUrl.toString(), recoverySecret: VaultSync.newRecoverySecret());
        // Orbot not installed, or not running: nothing is sent at all (the
        // requests fail as with no network), not even to the squatter.
        VaultSync.orbot = const StandInOrbot(decision: 'notInstalled');
        expect(await VaultSync.findTor(), contains("isn't installed"));
        VaultSync.orbot = const StandInOrbot(decision: 'notRunning');
        expect(await VaultSync.findTor(), contains("isn't running"));
        await sync.setTor(s, true);
        await s.upsertItem(fileItem('p1', 'One', 'text/plain', VaultCategory.note).copyWith(content: 'x'));
        await expectLater(sync.backupAll(s), throwsA(isA<SocketException>()));
        expect(squatter, isEmpty);
        // Orbot answers with its port and signing key: that key is kept.
        VaultSync.orbot = StandInOrbot(port: fake.port, signer: 'aa' * 32);
        expect(await VaultSync.findTor(), isNull);
        await sync.setTor(s, false);
        await sync.setTor(s, true);
        expect(s.extras['sync.torSigner'], 'aa' * 32);
        // Later another app under Orbot's name (another signing key): the
        // probe says so, and nothing goes through it.
        VaultSync.orbot = StandInOrbot(port: fake.port, signer: 'bb' * 32);
        await expectLater(
          sync.backupAll(s),
          throwsA(isA<SyncSetupException>().having((e) => e.message, 'message', contains('Orbot app on this phone is not the one'))),
        );
        expect(squatter, isEmpty);
        expect(VaultSync.alarm(s)?.kind, 'orbot');
        await s.close();
      } finally {
        VaultSync.orbot = defaultProbe;
        VaultSync.torProxyPort = null;
        await fake.close(force: true);
      }
    });

    test('automatic backup: on unlock, after a change, not for its own journal saves, off when switched off', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final vaults = VaultService(crypto: crypto, storageDir: () async => Directory('${tmp.path}/auto'));
      final sync = VaultSync();
      final auto = AutoBackup(
        vaults: vaults,
        sync: sync,
        afterChange: const Duration(milliseconds: 300),
        afterChangeQueued: const Duration(milliseconds: 300),
        afterUnlock: const Duration(milliseconds: 300),
      );
      var s = await vaults.create(pin: pb('482913'), initialChunks: 64);
      await s.upsertItem(fileItem('n1', 'One', 'text/plain', VaultCategory.note).copyWith(content: 'one'));
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: VaultSync.newRecoverySecret());
      await vaults.lock();

      Future<int> backedUp() async {
        final j = (vaults.session!.extras['sync.journal'] as Map?) ?? const {};
        return ((j['jobs'] as Map?) ?? const {}).values.where((v) => (v as Map)['state'] == 'committed').length;
      }

      Future<void> until(Future<bool> Function() ok, String what) async {
        for (var i = 0; i < 100; i++) {
          if (await ok()) return;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        fail('timed out waiting for $what');
      }

      s = (await vaults.unlockWithPin(pb('482913')))!;
      await until(() async => await backedUp() == 1, 'the backup after unlocking');
      await until(() async => !auto.state.value.running, 'the run to finish');
      await s.upsertItem(fileItem('n2', 'Two', 'text/plain', VaultCategory.note).copyWith(content: 'two'));
      await until(() async => await backedUp() == 2, 'the backup after a change');
      // Its own journal saves are commits too, but they don't start runs.
      await until(() async => !auto.state.value.running, 'the run to finish');
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(auto.state.value.running, isFalse);
      expect(auto.state.value.nextAttempt, isNull);
      // Switched off: changes stay local.
      await auto.setEnabled(s, false);
      await s.upsertItem(fileItem('n3', 'Three', 'text/plain', VaultCategory.note).copyWith(content: '3'));
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(await backedUp(), 2);
      await vaults.lock();
      expect(auto.state.value.running, isFalse);
      auto.dispose();
    });

    test('automatic backup: with locked upload on, a change goes within seconds, before an auto-lock', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final vaults = VaultService(crypto: crypto, storageDir: () async => Directory('${tmp.path}/quick'));
      final sync = VaultSync(outbox: MemoryOutbox());
      final auto = AutoBackup(
        vaults: vaults,
        sync: sync,
        afterChange: const Duration(minutes: 10),
        afterChangeQueued: const Duration(milliseconds: 300),
        afterUnlock: const Duration(milliseconds: 300),
      );
      final s = await vaults.create(pin: pb('482913'), initialChunks: 64);
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: VaultSync.newRecoverySecret());
      Future<int> backedUp() async {
        final j = (s.extras['sync.journal'] as Map?) ?? const {};
        return ((j['jobs'] as Map?) ?? const {}).values.where((v) => (v as Map)['state'] == 'committed').length;
      }

      auto.attach(s);
      await Future<void>.delayed(const Duration(seconds: 1));
      await s.upsertItem(fileItem('q1', 'Quick', 'text/plain', VaultCategory.note).copyWith(content: 'q'));
      for (var i = 0; i < 50 && await backedUp() < 1; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(await backedUp(), 1, reason: 'sent within seconds, not 10 minutes');
      // With locked upload off, the usual (here: 10 minute) wait applies.
      await sync.setLockedUpload(s, false);
      await s.upsertItem(fileItem('q2', 'Slow', 'text/plain', VaultCategory.note).copyWith(content: 's'));
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(await backedUp(), 1);
      await vaults.lock();
      auto.dispose();
    });

    test('a new phone restores from the recovery code alone; missing files come back; a taken phone is cut off', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final a = await newVault();
      final video = noise(1500000, 21);
      await a.importBytes(video, fileItem('vid', 'clip.mp4', 'video/mp4', VaultCategory.video));
      await a.upsertItem(fileItem('note', 'Notes', 'text/plain', VaultCategory.note).copyWith(content: 'meet at 6'));
      final sync = VaultSync();
      final rs = VaultSync.newRecoverySecret();
      final code = await sync.connect(a, server: serverUrl.toString(), recoverySecret: rs);
      await sync.backupAll(a);
      expect(VaultSync.parseRecoverySecret(code), rs);
      expect(VaultSync.parseRecoverySecret(code.toUpperCase().replaceAll(' ', '-')), rs);
      expect(VaultSync.parseRecoverySecret('not a code'), isNull);

      // New phone: a fresh vault, the server address and the code. No
      // account id, nothing else.
      final b = await VaultContainer.create(File('${tmp.path}/c2.bin'), crypto, pin: pb('111222'), initialChunks: 64);
      final summary = await sync.recoverInto(b, server: serverUrl.toString(), recoverySecret: rs);
      expect(summary.restored, 2);
      expect(summary.failed, isEmpty);
      expect(await b.readAll(b.entryById('vid')!), video);
      expect(b.entryById('note')!.item.content, 'meet at 6');
      // It's backed up already: nothing goes up again.
      final again = await sync.backupAll(b);
      expect(again.uploaded, 0);
      expect(again.unchanged, 2);

      // A file deleted by mistake comes back.
      await b.delete('vid');
      final missing = await sync.restoreMissing(b);
      expect(missing.restored, 1);
      expect(await b.readAll(b.entryById('vid')!), video);

      // Phone A was taken: B sees it, revokes it, and A is cut off.
      final devices = await sync.devices(b);
      expect(devices, hasLength(2));
      final aDevice = devices.firstWhere((d) => !d.isThisPhone);
      await expectLater(sync.revoke(b, VaultSync.newRecoverySecret(), [aDevice.id]), throwsA(isA<SyncSetupException>()));
      await sync.revoke(b, rs, [aDevice.id]);
      expect((await sync.devices(b)).firstWhere((d) => d.id == aDevice.id).revoked, isNotNull);
      await a.upsertItem(fileItem('n2', 'More', 'text/plain', VaultCategory.note).copyWith(content: 'x'));
      await expectLater(sync.backupAll(a), throwsA(isA<PhoneRefusedException>().having((e) => e.restricted, 'restricted', false)),
          reason: 'the taken phone can no longer back up, and is told it was revoked (Stage 4d)');

      // Start over: a new account with a new recovery code, everything
      // uploaded again, the old one closed. The old code opens nothing.
      final oldAccount = sync.status(b).account;
      final rs2 = VaultSync.newRecoverySecret();
      await expectLater(sync.startOver(b, rs, newSecret: rs), throwsA(isA<SyncSetupException>()),
          reason: 'the old code again is not a new code');
      expect(sync.status(b).account, oldAccount, reason: 'refused before anything changed');
      final fresh = await sync.startOver(b, rs, newSecret: rs2);
      expect(fresh.backup.uploaded, 2);
      expect(sync.status(b).account, isNot(oldAccount));
      expect(sync.startOverPending(b), isFalse);
      final api = SyncApi(serverUrl);
      expect(await findAccounts(api, rs2), [sync.status(b).account]);
      expect(await findAccounts(api, rs), isEmpty, reason: 'the old code opens nothing any more');
      api.close();
      await a.close();
      await b.close();
    });

    test('version history: an old version and a deleted file come back as copies; freeing up space needs the code', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final s = await newVault();
      await s.upsertItem(fileItem('note', 'Plan', 'text/plain', VaultCategory.note).copyWith(content: 'first draft'));
      final photo = noise(200000, 31);
      await s.importBytes(photo, fileItem('pic', 'photo.jpg', 'image/jpeg', VaultCategory.image));
      final sync = VaultSync();
      final rs = VaultSync.newRecoverySecret();
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
      await sync.backupAll(s);
      // As the note editor saves: new text, new time.
      await s.upsertItem(s.entryById('note')!.item.copyWith(content: 'second draft', updatedAt: DateTime(2026, 11, 2)));
      await s.delete('pic');
      await sync.backupAll(s);

      final h = await sync.history(s);
      final note = h.firstWhere((f) => f.fileId == 'note');
      final pic = h.firstWhere((f) => f.fileId == 'pic');
      expect(note.versions, hasLength(2));
      expect(note.versions.first.current, isTrue);
      expect(note.inVault, isTrue);
      expect(pic.deleted, isTrue);
      expect(pic.inVault, isFalse);
      expect(pic.title, 'photo.jpg');

      final t1 = await sync.restoreVersion(s, note, note.versions.last);
      expect(t1, startsWith('Plan ('));
      expect(s.entries.firstWhere((e) => e.item.title == t1).item.content, 'first draft');
      expect(s.entryById('note')!.item.content, 'second draft', reason: 'the current note is untouched');
      final t2 = await sync.restoreVersion(s, pic, pic.versions.first);
      expect(await s.readAll(s.entries.firstWhere((e) => e.item.title == t2)), photo);

      // A wrong code removes nothing; with nothing kept, the old versions go.
      await expectLater(sync.freeUpSpace(s, VaultSync.newRecoverySecret()), throwsA(isA<SyncSetupException>()));
      await sync.setRetentionDays(s, 0);
      // The server keeps dates to the day, rounded up (Stage 4b): nothing
      // replaced today is old enough yet, even with nothing kept.
      final today = await sync.freeUpSpace(s, rs);
      expect(today.versionsDropped, 0);
      expect(today.piecesDeleted, 0);
      final r = await sync.freeUpSpace(s, rs, now: DateTime.now().add(const Duration(days: 1, minutes: 1)));
      expect(r.versionsDropped, 2);
      expect(r.piecesDeleted, greaterThan(0));
      final after = await sync.history(s);
      final note2 = after.firstWhere((f) => f.fileId == 'note');
      expect(note2.versions.first.available, isTrue);
      expect(note2.versions.last.available, isFalse);
      expect(after.firstWhere((f) => f.fileId == 'pic').versions.single.available, isFalse);
      // The current version still comes back from the backup.
      await s.delete('note');
      expect((await sync.restoreMissing(s)).restored, 1);
      expect(s.entryById('note')!.item.content, 'second draft');
      await s.close();
    });

    test('previews go first; originals can wait for Wi-Fi; a restore uses a preview only while the original is missing', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final s = await newVault();
      final video = noise(500000, 41);
      await s.importBytes(video, fileItem('vid', 'clip.mp4', 'video/mp4', VaultCategory.video));
      await s.upsertItem(fileItem('note', 'Notes', 'text/plain', VaultCategory.note).copyWith(content: 'hi'));
      final fake = _FakePreviews()..free = false;
      final sync = VaultSync(previews: fake);
      final rs = VaultSync.newRecoverySecret();
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
      await sync.setOriginalsOnWifiOnly(s, true);

      // On mobile data: the preview and the note go, the video waits.
      final first = await sync.backupAll(s);
      expect(first.previews, 1);
      expect(first.waitingForWifi, 1);
      expect(first.uploaded, 1);
      expect(fake.made, ['vid']);

      // A new phone now: the preview stands in for the original.
      final b = await VaultContainer.create(File('${tmp.path}/c2.bin'), crypto, pin: pb('111222'), initialChunks: 64);
      final syncB = VaultSync(previews: fake);
      expect((await syncB.recoverInto(b, server: serverUrl.toString(), recoverySecret: rs)).restored, 2);
      final pv = b.entryById(VaultSync.previewId('vid'))!;
      expect(pv.item.title, 'clip.mp4 (preview)');
      expect(utf8.decode(await b.readAll(pv)), 'preview of vid');
      expect(b.entryById('vid'), isNull);

      // On Wi-Fi the original follows; no second preview.
      fake.free = true;
      final second = await sync.backupAll(s);
      expect(second.previews, 0);
      expect(second.waitingForWifi, 0);
      expect(second.uploaded, 1);
      expect(fake.made, ['vid']);

      // A restore now brings the original and skips the preview.
      final c = await VaultContainer.create(File('${tmp.path}/c3.bin'), crypto, pin: pb('333444'), initialChunks: 64);
      expect((await VaultSync(previews: fake).recoverInto(c, server: serverUrl.toString(), recoverySecret: rs)).restored, 2);
      expect(await c.readAll(c.entryById('vid')!), video);
      expect(c.entryById(VaultSync.previewId('vid')), isNull);
      expect((await syncB.restoreMissing(b)).restored, 1);
      expect(await b.readAll(b.entryById('vid')!), video);

      // Deleting the video deletes its preview from the backup too.
      await s.delete('vid');
      expect((await sync.backupAll(s)).removed, 2);
      final d = await VaultContainer.create(File('${tmp.path}/c4.bin'), crypto, pin: pb('555666'), initialChunks: 64);
      expect((await VaultSync(previews: fake).recoverInto(d, server: serverUrl.toString(), recoverySecret: rs)).restored, 1);
      expect(d.entries.single.item.id, 'note');
      for (final v in [s, b, c, d]) {
        await v.close();
      }
    });

    test('locked upload: offline backups queue up, the phone sends them with an upload-only login, the next unlock settles', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      const fast = RetryPolicy(maxAttempts: 2, initialBackoff: Duration(milliseconds: 10), maxBackoff: Duration(milliseconds: 20));
      final outbox = MemoryOutbox();
      final sync = VaultSync(outbox: outbox, retry: fast);
      var s = await newVault();
      final rs = VaultSync.newRecoverySecret();
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
      expect(VaultSync.lockedUpload(s), isTrue, reason: 'on by default');
      await sync.backupAll(s);
      expect(await sync.queueStatus(s), isNotNull, reason: 'armed by the first backup');
      final account = sync.status(s).account!;
      final real = Map<String, dynamic>.from(s.extras['sync.config'] as Map);
      Future<void> offline(VaultSession v) => v.putExtra('sync.config', {...real, 'server': 'http://127.0.0.1:1'});
      Future<void> online(VaultSession v) => v.putExtra('sync.config', real);

      // No connection: the new items go into the queue, sealed.
      final photo = noise(300000, 51);
      await s.importBytes(photo, fileItem('pic', 'photo.jpg', 'image/jpeg', VaultCategory.image));
      await s.upsertItem(fileItem('note', 'Notes', 'text/plain', VaultCategory.note).copyWith(content: 'gate at 6'));
      await offline(s);
      final q = await sync.backupAll(s);
      expect(q.queued, 2);
      expect(q.uploaded, 0);
      expect(outbox.queue, isNotEmpty);
      for (final (_, data) in outbox.queue) {
        expect(latin1.decode(data).contains('gate at 6'), isFalse);
      }

      // The phone, locked, sends them with its upload-only login, which
      // can read nothing back.
      final up = SyncApi(serverUrl)..useUploadToken(account, outbox.state!['token'] as String);
      expect(await outbox.deliver(up), greaterThan(2));
      await expectLater(up.readLog(), throwsA(isA<ApiException>().having((e) => e.status, 'status', 403)));
      up.close();

      // Next unlock, online: everything arrived, nothing goes twice.
      await online(s);
      final settled = await sync.backupAll(s);
      expect(settled.uploaded, 0);
      expect(settled.unchanged, 2);
      final b = await VaultContainer.create(File('${tmp.path}/c2.bin'), crypto, pin: pb('111222'), initialChunks: 64);
      expect((await VaultSync(outbox: MemoryOutbox()).recoverInto(b, server: serverUrl.toString(), recoverySecret: rs)).restored, 2);
      expect(await b.readAll(b.entryById('pic')!), photo);
      await b.close();

      // A stop code, typed on the lock screen, wipes the queue and its login.
      await expectLater(sync.setStopCode(s, pb('482913')), throwsA(isA<CredentialInUseException>()));
      await sync.setStopCode(s, pb('stop-code-77'));
      expect(VaultSync.hasStopCode(s), isTrue);
      expect((await outbox.status()).hasStopCode, isTrue);
      final token = outbox.state!['token'] as String;
      await s.upsertItem(fileItem('n2', 'More', 'text/plain', VaultCategory.note).copyWith(content: 'later'));
      await offline(s);
      expect((await sync.backupAll(s)).queued, 1);
      await s.close();
      final c = VaultContainer(File('${tmp.path}/c.bin'), crypto);
      expect(await c.unlockWithPin(pb('not-the-stop-code'), onNoMatch: outbox.stopIfMatches), isNull);
      expect((await outbox.status()).armed, isTrue);
      expect(await c.unlockWithPin(pb('stop-code-77'), onNoMatch: outbox.stopIfMatches), isNull, reason: 'looks like a wrong PIN');
      expect((await outbox.status()).armed, isFalse);
      expect(outbox.queue, isEmpty);

      // Next unlock, still offline: this vault finds its queue gone, with no
      // network needed. Locked upload stays on, and comes back by itself.
      s = (await c.unlockWithPin(pb('482913')))!;
      expect(await sync.claimQueue(s), isTrue);
      expect(VaultSync.lockedUpload(s), isTrue);
      expect(await sync.queueStatus(s), isNull);
      expect(await sync.claimQueue(s), isFalse, reason: 'once');
      // Until the queue exists again a stop code is saved, not in force.
      expect(await sync.setStopCode(s, pb('stop-code-77')), isFalse);
      // Online: what was queued goes directly, the old login no longer
      // works, and the queue is set up again with a new one and the code.
      await online(s);
      expect((await sync.backupAll(s)).uploaded, 1);
      final old = SyncApi(serverUrl)..useUploadToken(account, token);
      await expectLater(old.missing(['00' * 32]), throwsA(isA<ApiException>().having((e) => e.status, 'status', 401)));
      old.close();
      expect(await sync.queueStatus(s), isNotNull);
      expect((await outbox.status()).hasStopCode, isTrue);
      expect(await sync.setStopCode(s, pb('stop-code-77')), isTrue);

      // The Tor switch reaches the queue's background sender at once.
      expect(outbox.state!['tor'], isFalse);
      await sync.setTor(s, true);
      expect(outbox.state!['tor'], isTrue, reason: 'the locked phone would go on sending directly');
      await sync.setTor(s, false);
      expect(outbox.state!['tor'], isFalse);

      // Known offline: straight into the queue, nothing tried on the
      // network; the next online backup sends the queue itself.
      await s.upsertItem(fileItem('n3', 'Third', 'text/plain', VaultCategory.note).copyWith(content: 'q3'));
      expect((await sync.backupAll(s, offline: true)).queued, 1);
      expect(outbox.queue, isNotEmpty);
      final drained = await sync.backupAll(s);
      expect(drained.uploaded, 0);
      expect(outbox.queue, isEmpty);

      // Cleared again ("Clear cache"): noticed, and set up again at the next
      // backup; the login it had dies.
      final token2 = outbox.state!['token'] as String;
      await outbox.stop();
      expect(await sync.claimQueue(s), isTrue);
      await sync.backupAll(s);
      expect(VaultSync.lockedUpload(s), isTrue);
      expect(await sync.queueStatus(s), isNotNull);
      final old2 = SyncApi(serverUrl)..useUploadToken(account, token2);
      await expectLater(old2.missing(['00' * 32]), throwsA(isA<ApiException>().having((e) => e.status, 'status', 401)));
      old2.close();
      final fresh = SyncApi(serverUrl)..useUploadToken(account, outbox.state!['token'] as String);
      expect(await fresh.missing([]), isEmpty);
      fresh.close();

      // The queue belongs to the vault that was open last. With something
      // of this vault's waiting in it, another vault is opened: the queue,
      // its login and its stop code are gone at once, with no network.
      await s.upsertItem(fileItem('n4', 'Fourth', 'text/plain', VaultCategory.note).copyWith(content: 'q4'));
      expect((await sync.backupAll(s, offline: true)).queued, 1);
      final token3 = outbox.state!['token'] as String;
      final d = await VaultContainer.create(File('${tmp.path}/c3.bin'), crypto, pin: pb('333444'), initialChunks: 64);
      expect(await sync.claimQueue(d), isFalse, reason: 'it had none of its own to miss');
      expect((await outbox.status()).armed, isFalse, reason: 'a queue that points at another vault was left on the phone');
      expect(outbox.queue, isEmpty);
      expect(outbox.state, isNull);

      // That vault sets up its own, and uses it.
      await sync.connect(d, server: serverUrl.toString(), recoverySecret: VaultSync.newRecoverySecret());
      await sync.backupAll(d);
      expect(await sync.queueStatus(d), isNotNull);
      expect(await sync.queueStatus(s), isNull);
      final realD = Map<String, dynamic>.from(d.extras['sync.config'] as Map);
      await d.upsertItem(fileItem('dn', 'Decoy', 'text/plain', VaultCategory.note).copyWith(content: 'x'));
      await d.putExtra('sync.config', {...realD, 'server': 'http://127.0.0.1:1'});
      expect((await sync.backupAll(d)).queued, 1);

      // The first vault is opened again: the other's queue goes the same
      // way. Nothing was lost: what its own queue held goes up directly,
      // its old login is turned off, and it has a queue again.
      expect(await sync.claimQueue(s), isTrue);
      expect(outbox.queue, isEmpty);
      expect((await sync.backupAll(s)).uploaded, 1, reason: 'the item whose queue entry was wiped was never sent');
      expect(await sync.queueStatus(s), isNotNull);
      final old3 = SyncApi(serverUrl)..useUploadToken(account, token3);
      await expectLater(old3.missing(['00' * 32]), throwsA(isA<ApiException>().having((e) => e.status, 'status', 401)));
      old3.close();

      // And back: the other vault's lost entry goes up directly too.
      expect(await sync.claimQueue(d), isTrue);
      await d.putExtra('sync.config', realD);
      expect((await sync.backupAll(d)).uploaded, 1);
      expect(await sync.queueStatus(d), isNotNull);

      // Disconnect: the queue and its login go with the account, on the
      // phone and on the server.
      final accountD = sync.status(d).account!;
      final tokenD = outbox.state!['token'] as String;
      await sync.disconnect(d);
      expect((await outbox.status()).armed, isFalse, reason: 'the phone would go on sending to a forgotten account');
      expect(d.extras['sync.locked'], isNull);
      final oldD = SyncApi(serverUrl)..useUploadToken(accountD, tokenD);
      await expectLater(oldD.missing(['00' * 32]), throwsA(isA<ApiException>().having((e) => e.status, 'status', 401)));
      oldD.close();
      await d.close();
      await sync.backupAll(s);
      expect(await sync.queueStatus(s), isNotNull);

      // A full queue: what doesn't fit waits for the next unlock.
      outbox.cap = 2000;
      await s.importBytes(noise(200000, 52), fileItem('big', 'big.bin', 'application/octet-stream', VaultCategory.document));
      await offline(s);
      final full = await sync.backupAll(s);
      expect(full.queued, 0);
      expect(full.queueFull, isTrue, reason: 'reported as a finished backup');
      outbox.cap = 1 << 30;
      await online(s);
      expect((await sync.backupAll(s)).uploaded, 1);
      await s.close();
    });
    test('a junk record in the backup log: the restore still works, and says a record could not be read', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final sync = VaultSync(outbox: MemoryOutbox());
      final s = await newVault();
      final rs = VaultSync.newRecoverySecret();
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
      await s.upsertItem(fileItem('n1', 'First', 'text/plain', VaultCategory.note).copyWith(content: 'one'));
      await sync.backupAll(s);

      // Someone holding the phone's upload-only login adds a record that
      // nobody can read.
      final cfg = Map<String, dynamic>.from(s.extras['sync.config'] as Map);
      final id = SyncIdentity.fromJson(Map<String, dynamic>.from(cfg['identity'] as Map));
      final api = SyncApi(serverUrl);
      await useIdentity(api, id);
      final t = await api.uploadToken();
      final next = (await api.readLog()).where((r) => r.device == id.device).length + 1;
      api.close();
      final thief = SyncApi(serverUrl)..useUploadToken(id.account, t.token);
      await thief.appendLog(next, noise(1100, 71));
      thief.close();

      // The phone goes on backing up, and a new phone restores all of it.
      await s.upsertItem(fileItem('n2', 'Second', 'text/plain', VaultCategory.note).copyWith(content: 'two'));
      await sync.backupAll(s);
      final b = await VaultContainer.create(File('${tmp.path}/junk.bin'), crypto, pin: pb('777888'), initialChunks: 64);
      final r = await VaultSync(outbox: MemoryOutbox()).recoverInto(b, server: serverUrl.toString(), recoverySecret: rs);
      expect(r.restored, 2);
      expect(r.failed, isEmpty);
      expect(r.unreadable, 1);
      expect(VaultSync.unreadableAtRestore(b), 1, reason: 'the warning must still be there after the vault opens');
      expect(b.entries.map((e) => e.item.id).toSet(), {'n1', 'n2'});
      await b.close();
      await s.close();
    });

    // ── Stage 4a: the server cannot rewrite history ──

    /// Runs SQL on the test server's database (the server misbehaving).
    Future<void> serverSql(String sql, List<String> args) async {
      final r = await Process.run('python', [
        '-c',
        'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute(sys.argv[2], sys.argv[3:]); c.commit()',
        '${serverData.path}/sync.db',
        sql,
        ...args,
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
    }

    test('N1: a server that rolls back this phone\'s history is refused, with an alarm, and nothing goes on top', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final sync = VaultSync(outbox: MemoryOutbox());
      final s = await newVault();
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: VaultSync.newRecoverySecret());
      for (var i = 0; i < 3; i++) {
        await s.upsertItem(fileItem('n$i', 'Note $i', 'text/plain', VaultCategory.note).copyWith(content: 'n$i'));
        await sync.backupAll(s);
      }
      final account = sync.status(s).account!;
      final api0 = SyncApi(serverUrl);
      await useIdentity(api0, SyncIdentity.fromJson(Map<String, dynamic>.from((s.extras['sync.config'] as Map)['identity'] as Map)));
      final records = (await api0.readLog()).length; // the notes, and (Stage 4d) the receipt key
      api0.close();
      // The server forgets the newest record.
      await serverSql('delete from log where account_id=? and seq=(select max(seq) from log where account_id=?)',
          [account, account]);
      await serverSql('update devices set last_counter=last_counter-1 where account_id=?', [account]);
      await s.upsertItem(fileItem('n3', 'Note 3', 'text/plain', VaultCategory.note).copyWith(content: 'n3'));
      final e = await sync.backupAll(s).then<Object?>((_) => null, onError: (Object e) => e);
      expect(e, isA<SyncSetupException>());
      expect((e as SyncSetupException).message, contains('older or changed history'));
      expect(VaultSync.alarm(s)?.kind, 'rollback');
      final api = SyncApi(serverUrl);
      await useIdentity(api, SyncIdentity.fromJson(Map<String, dynamic>.from((s.extras['sync.config'] as Map)['identity'] as Map)));
      expect(await api.readLog(), hasLength(records - 1), reason: 'nothing was appended on top of the rollback');
      api.close();
      // Restoring and history refuse it too.
      await expectLater(sync.restoreMissing(s), throwsA(isA<SyncSetupException>()));
      await sync.dismissAlarm(s);
      expect(VaultSync.alarm(s), isNull);
      await s.close();
    });

    test('4c: a file whose key is missing is never sent as an empty file, by backup or by start over', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final sync = VaultSync(outbox: MemoryOutbox());
      final s = await newVault();
      final rs = VaultSync.newRecoverySecret();
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
      final photo = noise(200000, 81);
      final e = await s.importBytes(photo, fileItem('pic', 'photo.jpg', 'image/jpeg', VaultCategory.image));
      expect((await sync.backupAll(s)).uploaded, 1);
      final old = sync.status(s).account!;
      // Its key goes (a damaged index). Unchanged otherwise, it is still the
      // file the server has: nothing to send, and it is not taken for a note.
      await s.debugPutEntry(IndexEntry(item: e.item, byteLength: e.byteLength));
      final same = await sync.backupAll(s);
      expect((same.unchanged, same.noData, same.uploaded), (1, 0, 0));
      // Renamed, so a backup wants to send a new version of it. And one
      // never sent.
      await s.debugPutEntry(IndexEntry(item: e.item.copyWith(title: 'renamed.jpg'), byteLength: e.byteLength));
      await s.debugPutEntry(
          IndexEntry(item: fileItem('gone', 'gone.mp4', 'video/mp4', VaultCategory.video), byteLength: 5000));
      expect(s.entryById('pic')!.missingFileData, isTrue);

      final r = await sync.backupAll(s);
      expect(r.noData, 2);
      expect(r.uploaded, 0);
      // The server still holds the photo as it was, and nothing for the other.
      final identity = SyncIdentity.fromJson(Map<String, dynamic>.from((s.extras['sync.config'] as Map)['identity'] as Map));
      final api = SyncApi(serverUrl);
      await useIdentity(api, identity);
      final engine = await SyncEngine.create(api: api, keys: await identity.keys(), journal: MemoryJournalStore());
      final live = await engine.liveFiles();
      expect(live.map((f) => f.fileId).toSet(), {'pic'});
      final m = await engine.manifestOf(live.single.manifestId);
      expect(m.size, photo.length);
      expect(m.meta['title'], 'photo.jpg');
      expect(m.meta['kind'], 'file');
      api.close();

      // Start over can't carry them to the new account, so it stops and
      // keeps the old one, the only place the photo still is.
      await expectLater(
        sync.startOver(s, rs, newSecret: VaultSync.newRecoverySecret()),
        throwsA(isA<SyncSetupException>().having((x) => x.message, 'message', contains('still missing 2 items'))),
      );
      final api2 = SyncApi(serverUrl);
      expect(await findAccounts(api2, rs), [old], reason: 'the old backup is kept');
      api2.close();
      await s.close();
    });

    /// An engine on [s]'s backup with this phone's full login and the
    /// vault's own journal, and its identity key.
    Future<(SyncEngine, Uint8List, SyncApi)> engineOn(VaultSession s) async {
      final identity = SyncIdentity.fromJson(Map<String, dynamic>.from((s.extras['sync.config'] as Map)['identity'] as Map));
      final api = SyncApi(serverUrl);
      await useIdentity(api, identity);
      final keys = await identity.keys();
      return (await SyncEngine.create(api: api, keys: keys, journal: VaultJournalStore(s)), keys.id, api);
    }

    /// The backup's proof for item [id], checked now, as the record to keep.
    Future<(ReleasedRecord, Uint8List)> releaseProof(VaultSession s, String id) async {
      final (engine, macKey, api) = await engineOn(s);
      try {
        final e = s.entryById(id)!;
        final check = await engine.verifyForRelease(id, VaultEntrySource(s, e), meta: VaultSync.metaFor(e));
        expect(check.ok, isTrue, reason: '$check');
        final p = check.proof!;
        return (ReleasedRecord(manifestId: p.manifestId, version: p.version, mac: p.mac, size: p.size), macKey);
      } finally {
        api.close();
      }
    }

    Future<Uint8List> fetch(VaultSession s, String id) async {
      final (engine, _, api) = await engineOn(s);
      try {
        final rl = s.entryById(id)!.released!;
        final b = BytesBuilder(copy: false);
        await for (final part in engine.fetchReleased(ReleaseProof(rl.manifestId, rl.version, rl.mac, rl.size))) {
          b.add(part);
        }
        return b.takeBytes();
      } finally {
        api.close();
      }
    }

    test('4c: a released item renamed keeps a proof that survives pruning, also after a stop between the two steps', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final sync = VaultSync(outbox: MemoryOutbox());
      final rs = VaultSync.newRecoverySecret();
      var s = await newVault();
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
      final a = noise(400000, 93), b = noise(300000, 94);
      await s.importBytes(a, fileItem('a', 'a.mp4', 'video/mp4', VaultCategory.video));
      await s.importBytes(b, fileItem('b', 'b.mp4', 'video/mp4', VaultCategory.video));
      await sync.backupAll(s);
      for (final id in ['a', 'b']) {
        final (proof, macKey) = await releaseProof(s, id);
        await s.release(id, proof, macKey: macKey, preview: KeptCopy.bytes(noise(3000, 95), 'video/mp4'));
      }
      final heldB = s.entryById('b')!.released!;

      // a: renamed, and the new proof stored, as the app is to do it.
      await s.upsertItem(s.entryById('a')!.item.copyWith(title: 'a-renamed.mp4'));
      var (engine, _, api) = await engineOn(s);
      final pa = await engine.commitMetaOnly('a', VaultSync.metaFor(s.entryById('a')!));
      expect(pa.manifestId, isNot(s.entryById('a')!.released!.manifestId), reason: 'a new manifest');
      await s.replaceReleaseProof('a', manifestId: pa.manifestId, version: pa.version, mac: pa.mac, size: pa.size);
      // b: renamed, committed on the server, and the phone stops before
      // storing the new proof.
      await s.upsertItem(s.entryById('b')!.item.copyWith(title: 'b-renamed.mp4'));
      await engine.commitMetaOnly('b', VaultSync.metaFor(s.entryById('b')!));
      api.close();
      await s.close();
      s = (await VaultContainer(File('${tmp.path}/c.bin'), crypto).unlockWithPin(pb('482913')))!;
      expect(s.entryById('b')!.released!.version, heldB.version, reason: 'the stale proof, as left');
      // Next time online: the proof is brought up to date.
      (engine, _, api) = await engineOn(s);
      final held = ReleaseProof(heldB.manifestId, heldB.version, heldB.mac, heldB.size);
      final now = await engine.currentReleaseProof('b', held);
      expect(now, isNotNull);
      expect(now!.version, isNot(heldB.version));
      await s.replaceReleaseProof('b', manifestId: now.manifestId, version: now.version, mac: now.mac, size: now.size);
      expect((await engine.currentReleaseProof('b', now))!.version, now.version, reason: 'nothing more to do');
      // The backup sends nothing for either: both are as committed.
      final run = await sync.backupAll(s);
      expect((run.uploaded, run.noData, run.unchanged), (0, 0, 2));

      // A month later the server is pruned: the replaced versions' manifests go.
      final rk = await RecoveryKeys.fromSecret(rs);
      final slot = await recoverySlot(api, sync.status(s).account!, rk);
      final pruned = await engine.prune(
          retention: const Duration(days: 30), recovery: rk.signing, keyIndex: slot, now: DateTime.now().add(const Duration(days: 32)));
      expect(pruned.versionsDropped, 2);
      await expectLater(engine.manifestOf(held.manifestId), throwsA(isA<ApiException>()),
          reason: 'the proof b held before is gone with its manifest');
      api.close();
      // Both still come back whole, from the proofs they hold now.
      expect(await fetch(s, 'a'), a);
      expect(await fetch(s, 'b'), b);
      await s.close();
    });

    test('4c: a released item is left alone by backup, as this version and bd67138 read it', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final sync = VaultSync(outbox: MemoryOutbox());
      final s = await newVault();
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: VaultSync.newRecoverySecret());
      final video = noise(300000, 91);
      await s.importBytes(video, fileItem('vid', 'clip.mp4', 'video/mp4', VaultCategory.video));
      expect((await sync.backupAll(s)).uploaded, 1);
      final (proof, macKey) = await releaseProof(s, 'vid');
      final r = await s.release('vid', proof, macKey: macKey, preview: KeptCopy.bytes(noise(5000, 92), 'video/mp4'));

      // As this version reads it: unchanged, nothing sent; renamed, a new
      // version without its content (no pieces), the proof moved with it.
      var b = await sync.backupAll(s);
      expect((b.unchanged, b.uploaded, b.noData), (1, 0, 0));
      await s.upsertItem(r.item.copyWith(title: 'renamed.mp4'));
      b = await sync.backupAll(s);
      expect((b.uploaded, b.noData), (0, 0));
      expect(s.entryById('vid')!.released!.version, isNot(proof.version));

      // As code without the record (bd67138) reads the same entry: a file
      // whose key is missing. Same outcome.
      final older = IndexEntry.fromJson(Map.of(jsonDecode(jsonEncode(s.entryById('vid')!.toJson())) as Map<String, dynamic>)
        ..remove('rl'));
      await s.debugPutEntry(older);
      expect(s.entryById('vid')!.isReleased, isFalse);
      b = await sync.backupAll(s);
      expect((b.uploaded, b.noData, b.unchanged), (0, 0, 1), reason: 'unchanged: nothing to send');

      // Renamed again, as code without the record sees it: not sent.
      await s.upsertItem(s.entryById('vid')!.item.copyWith(title: 'again.mp4'));
      b = await sync.backupAll(s);
      expect((b.uploaded, b.noData), (0, 1));

      // The server still holds the original, untouched.
      final identity = SyncIdentity.fromJson(Map<String, dynamic>.from((s.extras['sync.config'] as Map)['identity'] as Map));
      final api = SyncApi(serverUrl);
      await useIdentity(api, identity);
      final engine = await SyncEngine.create(api: api, keys: await identity.keys(), journal: MemoryJournalStore());
      final live = await engine.liveFiles();
      final m = await engine.manifestOf(live.single.manifestId);
      expect((m.size, m.meta['title']), (video.length, 'renamed.mp4'));
      api.close();
      await s.close();
    });

    test('4c: a rollback alarm is not erased by a later alarm of another kind; each stays until read', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final outbox = MemoryOutbox();
      final sync = VaultSync(outbox: outbox);
      final s = await newVault();
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: VaultSync.newRecoverySecret());
      for (var i = 0; i < 3; i++) {
        await s.upsertItem(fileItem('n$i', 'Note $i', 'text/plain', VaultCategory.note).copyWith(content: 'n$i'));
        await sync.backupAll(s);
      }
      expect(await sync.queueStatus(s), isNotNull, reason: 'the locked queue is armed');
      final account = sync.status(s).account!;
      // The server forgets its newest record (kept aside, to put back).
      await serverSql(
          'create table saved_4c as select * from log where account_id=? and seq=(select max(seq) from log where account_id=?)',
          [account, account]);
      await serverSql('delete from log where account_id=? and seq=(select max(seq) from log where account_id=?)',
          [account, account]);
      await serverSql('update devices set last_counter=last_counter-1 where account_id=?', [account]);
      await s.upsertItem(fileItem('n3', 'Note 3', 'text/plain', VaultCategory.note).copyWith(content: 'n3'));
      await expectLater(sync.backupAll(s), throwsA(isA<SyncSetupException>()));
      expect(VaultSync.alarms(s).map((a) => a.kind), ['rollback']);

      // The server has it back; meanwhile the locked phone's sender met a
      // certificate it refused (a Wi-Fi login page). This backup goes
      // through and raises that alarm: the rollback must still be there.
      await serverSql('insert into log select * from saved_4c', []);
      await serverSql('update devices set last_counter=last_counter+1 where account_id=?', [account]);
      outbox.state!['refused'] = 'cert';
      await sync.backupAll(s);
      expect(VaultSync.alarms(s).map((a) => a.kind), ['rollback', 'cert']);
      expect(VaultSync.alarm(s)?.kind, 'cert', reason: 'the newest');

      // Read one, the other stays; a kind raised again counts up.
      await sync.dismissAlarm(s, 'cert');
      expect(VaultSync.alarms(s).map((a) => a.kind), ['rollback']);
      outbox.state!['refused'] = 'cert';
      await sync.backupAll(s);
      outbox.state!['refused'] = 'cert';
      await sync.backupAll(s);
      expect([for (final a in VaultSync.alarms(s)) '${a.kind}:${a.count}'], ['rollback:1', 'cert:2']);
      await sync.dismissAlarm(s);
      expect(VaultSync.alarms(s), isEmpty);
      await s.close();
    });

    test('N10: junk put under the locked queue\'s pieces is caught at settling, sent again, and an alarm raised', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      const fast = RetryPolicy(maxAttempts: 2, initialBackoff: Duration(milliseconds: 10), maxBackoff: Duration(milliseconds: 20));
      final outbox = MemoryOutbox();
      final sync = VaultSync(outbox: outbox, retry: fast);
      final s = await newVault();
      final rs = VaultSync.newRecoverySecret();
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
      await sync.backupAll(s);
      final account = sync.status(s).account!;
      final real = Map<String, dynamic>.from(s.extras['sync.config'] as Map);
      final photo = noise(250000, 61);
      await s.importBytes(photo, fileItem('pic', 'photo.jpg', 'image/jpeg', VaultCategory.image));
      await s.putExtra('sync.config', {...real, 'server': 'http://127.0.0.1:1'});
      expect((await sync.backupAll(s)).queued, 1);
      // Whoever holds the upload login, and sees the queue's piece names,
      // gets there first with junk.
      final token = outbox.state!['token'] as String;
      final thief = SyncApi(serverUrl)..useUploadToken(account, token);
      for (final (e, _) in outbox.queue.where((q) => !q.$1.log)) {
        await thief.putPiece(e.id, noise(e.size, 62));
      }
      thief.close();
      // The locked phone sends its queue: "already stored", it believes.
      final up = SyncApi(serverUrl)..useUploadToken(account, token);
      await outbox.deliver(up);
      up.close();
      // Next unlock, online: the settling finds the junk, raises the alarm,
      // and the item goes again; the upload replaces the junk.
      await s.putExtra('sync.config', real);
      await sync.backupAll(s);
      expect(VaultSync.alarm(s)?.kind, 'junk');
      expect(VaultSync.alarm(s)!.count, greaterThan(0));
      final b = await VaultContainer.create(File('${tmp.path}/n10.bin'), crypto, pin: pb('121212'), initialChunks: 64);
      final r = await VaultSync(outbox: MemoryOutbox()).recoverInto(b, server: serverUrl.toString(), recoverySecret: rs);
      expect(r.failed, isEmpty);
      expect(await b.readAll(b.entryById('pic')!), photo);
      await b.close();
      await s.close();
    });

    test('T7: restore can ignore what a revoked phone did', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final sync = VaultSync(outbox: MemoryOutbox());
      final a = await newVault();
      final rs = VaultSync.newRecoverySecret();
      await sync.connect(a, server: serverUrl.toString(), recoverySecret: rs);
      await a.upsertItem(fileItem('keep', 'Keep', 'text/plain', VaultCategory.note).copyWith(content: 'mine'));
      await sync.backupAll(a);
      // Another phone of the account (later taken) deletes it and plants one.
      final b = await VaultContainer.create(File('${tmp.path}/taken.bin'), crypto, pin: pb('343434'), initialChunks: 64);
      await sync.recoverInto(b, server: serverUrl.toString(), recoverySecret: rs);
      await b.delete('keep');
      await b.upsertItem(fileItem('planted', 'Planted', 'text/plain', VaultCategory.note).copyWith(content: 'x'));
      await sync.backupAll(b);
      final bDevice = sync.status(b).account == null ? '' : SyncIdentity.fromJson(Map<String, dynamic>.from((b.extras['sync.config'] as Map)['identity'] as Map)).device;
      await sync.revoke(a, rs, [bDevice]);
      await a.delete('keep');
      final plain = await sync.restoreMissing(a);
      expect(plain.restored, 1, reason: 'without the option, the taken phone\'s changes count');
      expect(a.entryById('planted'), isNotNull);
      await a.delete('planted');
      final r = await sync.restoreMissing(a, ignoreRevoked: true);
      expect(r.restored, 1);
      expect(a.entryById('keep')!.item.content, 'mine');
      expect(a.entryById('planted'), isNull);
      // What came back is not current in the backup (the taken phone
      // deleted it there): the next backup sends it again, so the backup
      // holds what the vault holds. ("planted" this vault deleted itself.)
      await sync.backupAll(a);
      final c = await VaultContainer.create(File('${tmp.path}/after.bin'), crypto, pin: pb('565656'), initialChunks: 64);
      await VaultSync(outbox: MemoryOutbox()).recoverInto(c, server: serverUrl.toString(), recoverySecret: rs);
      expect(c.entries.map((e) => e.item.id).toSet(), {'keep'});
      expect(c.entryById('keep')!.item.content, 'mine');
      for (final v in [a, b, c]) {
        await v.close();
      }
    });

    test('N5, N6, T7: start over is real rotation; an interrupted one never empties the only backup', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final sync = _SabotagedSync();
      final s = await newVault();
      final rs = VaultSync.newRecoverySecret();
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
      await s.upsertItem(fileItem('n1', 'One', 'text/plain', VaultCategory.note).copyWith(content: 'one'));
      await s.importBytes(noise(150000, 71), fileItem('v1', 'clip.mp4', 'video/mp4', VaultCategory.video));
      await sync.backupAll(s);
      final old = sync.status(s).account!;
      final oldIdentity = SyncIdentity.fromJson(Map<String, dynamic>.from((s.extras['sync.config'] as Map)['identity'] as Map));
      // A file only the backup holds (another phone put it there).
      final other = await VaultContainer.create(File('${tmp.path}/other.bin'), crypto, pin: pb('787878'), initialChunks: 64);
      await sync.recoverInto(other, server: serverUrl.toString(), recoverySecret: rs);
      await other.upsertItem(fileItem('o1', 'From the other phone', 'text/plain', VaultCategory.note).copyWith(content: 'o'));
      await sync.backupAll(other);
      await other.close();

      // An earlier attempt stopped after checking the code, before the new
      // account existed. Before Stage 4a the next attempt backed up to the
      // old account and then closed it: the only backup, gone.
      await s.putExtra('sync.retire', {'account': old});
      expect(sync.startOverNeedsNewCode(s), isTrue);
      final rs2 = VaultSync.newRecoverySecret();
      // This time the new backup comes out incomplete (a piece goes
      // missing on the server): the old account must be kept.
      sync.afterBackup = () async {
        final acct = sync.status(s).account!;
        await serverSql('delete from pieces where account_id=? and rowid=(select max(rowid) from pieces where account_id=?)',
            [acct, acct]);
      };
      await expectLater(sync.startOver(s, rs, newSecret: rs2), throwsA(isA<SyncSetupException>()));
      sync.afterBackup = null;
      final api = SyncApi(serverUrl);
      expect(await findAccounts(api, rs), [old], reason: 'the old backup is kept while the new one is incomplete');
      expect(sync.startOverPending(s), isTrue);
      expect(sync.startOverNeedsNewCode(s), isFalse, reason: 'the new account exists');
      // Finish: what was missing is sent again, checked, then the old goes.
      final done = await sync.startOver(s, rs);
      expect(sync.startOverPending(s), isFalse);
      expect(done.oldHistoryChecked, isTrue);
      expect(await findAccounts(api, rs), isEmpty);
      expect(await findAccounts(api, rs2), [sync.status(s).account]);
      // The old keys open nothing new: the old device can't log in, and
      // nothing of the new account is readable with the old sync key.
      final oldApi = SyncApi(serverUrl);
      await useIdentity(oldApi, oldIdentity);
      await expectLater(oldApi.readLog(), throwsA(isA<ApiException>()));
      oldApi.close();
      final newId = SyncIdentity.fromJson(Map<String, dynamic>.from((s.extras['sync.config'] as Map)['identity'] as Map));
      expect(newId.srk, isNot(oldIdentity.srk));
      final newApi = SyncApi(serverUrl);
      await useIdentity(newApi, newId);
      final records = await newApi.readLog();
      final oldSealer = LogSealer(await oldIdentity.keys());
      for (final r in records) {
        expect(await oldSealer.tryOpen(r.device, r.counter, r.record), isNull);
      }
      newApi.close();
      // Everything, including what only the old backup held, is in the new.
      final c = await VaultContainer.create(File('${tmp.path}/rotated.bin'), crypto, pin: pb('909090'), initialChunks: 64);
      await VaultSync(outbox: MemoryOutbox()).recoverInto(c, server: serverUrl.toString(), recoverySecret: rs2);
      expect(c.entries.map((e) => e.item.id).toSet(), {'n1', 'v1', 'o1'});
      api.close();
      await c.close();
      await s.close();
    });

    test('start over stops before leaving files only revoked phones saved; bring back, or leave, as decided', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      Future<(VaultSession, Uint8List, String)> withStolenPhoto(String name) async {
        final sync = VaultSync(outbox: MemoryOutbox());
        final s = await VaultContainer.create(File('${tmp.path}/$name.bin'), crypto, pin: pb('121314'), initialChunks: 64);
        final rs = VaultSync.newRecoverySecret();
        await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
        await s.upsertItem(fileItem('mine', 'Mine', 'text/plain', VaultCategory.note).copyWith(content: 'm'));
        await sync.backupAll(s);
        // The phone that was later taken took a real photo first.
        final taken = await VaultContainer.create(File('${tmp.path}/${name}_taken.bin'), crypto, pin: pb('151617'), initialChunks: 64);
        await sync.recoverInto(taken, server: serverUrl.toString(), recoverySecret: rs);
        await taken.importBytes(noise(120000, 91), fileItem('photo', 'photo.jpg', 'image/jpeg', VaultCategory.image));
        await sync.backupAll(taken);
        final takenId = SyncIdentity.fromJson(Map<String, dynamic>.from((taken.extras['sync.config'] as Map)['identity'] as Map)).device;
        await taken.close();
        await sync.revoke(s, rs, [takenId]);
        return (s, rs, sync.status(s).account!);
      }

      final api = SyncApi(serverUrl);
      // Bring them back too.
      {
        final (s, rs, old) = await withStolenPhoto('bring');
        final sync = VaultSync(outbox: MemoryOutbox());
        final e = await sync.startOver(s, rs, newSecret: VaultSync.newRecoverySecret()).then<Object?>((_) => null, onError: (Object e) => e);
        expect(e, isA<StartOverLeavesFiles>().having((e) => e.count, 'count', 1));
        expect(sync.startOverPending(s), isFalse, reason: 'nothing changed');
        expect(sync.status(s).account, old);
        expect(await findAccounts(api, rs), [old]);
        expect(s.entryById('photo'), isNull);
        // The decision is kept with the run: one that stopped before the new
        // account existed (here: the marker as such a run leaves it) goes on
        // with it, without asking again.
        await s.putExtra('sync.retire', {'account': old, 'revoked': 'bring'});
        final rs2 = VaultSync.newRecoverySecret();
        final r = await sync.startOver(s, rs, newSecret: rs2);
        expect(r.leftBehind, 0);
        expect(r.broughtBack, 1);
        expect(s.entryById('photo'), isNotNull);
        final c = await VaultContainer.create(File('${tmp.path}/bring_check.bin'), crypto, pin: pb('181920'), initialChunks: 64);
        await VaultSync(outbox: MemoryOutbox()).recoverInto(c, server: serverUrl.toString(), recoverySecret: rs2);
        expect(c.entries.map((e) => e.item.id).toSet(), {'mine', 'photo'});
        await c.close();
        await s.close();
      }
      // Leave them; and a resumed run (the new account already made) does
      // not ask again.
      {
        final (s, rs, old) = await withStolenPhoto('leave');
        final sync = _SabotagedSync();
        sync.afterBackup = () async {
          final acct = sync.status(s).account!;
          if (acct == old) return;
          await serverSql('delete from pieces where account_id=? and rowid=(select max(rowid) from pieces where account_id=?)',
              [acct, acct]);
        };
        await expectLater(
          sync.startOver(s, rs, newSecret: VaultSync.newRecoverySecret(), revokedFiles: RevokedFiles.leave),
          throwsA(isA<SyncSetupException>()),
          reason: 'the new backup came out incomplete',
        );
        sync.afterBackup = null;
        expect(sync.startOverPending(s), isTrue);
        final r = await sync.startOver(s, rs);
        expect(r.leftBehind, 1, reason: 'as decided the first time');
        expect(s.entryById('photo'), isNull);
        expect(await findAccounts(api, rs), isEmpty);
        await s.close();
      }
      api.close();
    });

    test('start over stops before closing an old backup whose history fails its checks, unless told to go on', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final sync = VaultSync(outbox: MemoryOutbox());
      final s = await newVault();
      final rs = VaultSync.newRecoverySecret();
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
      for (var i = 0; i < 2; i++) {
        await s.upsertItem(fileItem('h$i', 'Note $i', 'text/plain', VaultCategory.note).copyWith(content: 'h$i'));
        await sync.backupAll(s);
      }
      final old = sync.status(s).account!;
      await serverSql('delete from log where account_id=? and seq=(select max(seq) from log where account_id=?)', [old, old]);
      await serverSql('update devices set last_counter=last_counter-1 where account_id=?', [old]);
      final rs2 = VaultSync.newRecoverySecret();
      await expectLater(sync.startOver(s, rs, newSecret: rs2), throwsA(isA<StartOverOldHistoryUnchecked>()));
      expect(sync.startOverPending(s), isFalse, reason: 'nothing changed');
      expect(sync.status(s).account, old);
      final api = SyncApi(serverUrl);
      expect(await findAccounts(api, rs), [old], reason: 'the old backup is still there');
      final r = await sync.startOver(s, rs, newSecret: rs2, withoutOldHistory: true);
      expect(r.oldHistoryChecked, isFalse);
      expect(await findAccounts(api, rs), isEmpty);
      expect(await findAccounts(api, rs2), [sync.status(s).account]);
      api.close();
      await s.close();
    });

    test('N5: a recovery code that opens several backups restores none (the server would be choosing)', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final rs = VaultSync.newRecoverySecret();
      final sync = VaultSync(outbox: MemoryOutbox());
      final a = await newVault();
      await sync.connect(a, server: serverUrl.toString(), recoverySecret: rs);
      final b = await VaultContainer.create(File('${tmp.path}/twice.bin'), crypto, pin: pb('232323'), initialChunks: 64);
      await sync.connect(b, server: serverUrl.toString(), recoverySecret: rs);
      final c = await VaultContainer.create(File('${tmp.path}/which.bin'), crypto, pin: pb('454545'), initialChunks: 64);
      await expectLater(
        sync.recoverInto(c, server: serverUrl.toString(), recoverySecret: rs),
        throwsA(isA<SyncSetupException>().having((e) => e.message, 'message', contains('opens 2 backups'))),
      );
      expect(sync.status(c).isConnected, isFalse);
      for (final v in [a, b, c]) {
        await v.close();
      }
    });

    test('N7: remove from the backup now, for a deleted file, with the recovery code', () async {
      if (server == null) {
        markTestSkipped('python sync server not available');
        return;
      }
      final sync = VaultSync(outbox: MemoryOutbox());
      final s = await newVault();
      final rs = VaultSync.newRecoverySecret();
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
      await s.importBytes(noise(200000, 81), fileItem('gone', 'gone.jpg', 'image/jpeg', VaultCategory.image));
      await s.upsertItem(fileItem('stay', 'Stay', 'text/plain', VaultCategory.note).copyWith(content: 'stay'));
      await sync.backupAll(s);
      var h = await sync.history(s);
      await expectLater(sync.removeNow(s, h.firstWhere((f) => f.fileId == 'gone'), rs), throwsA(isA<SyncSetupException>()),
          reason: 'still in the vault');
      await s.delete('gone');
      await sync.backupAll(s);
      h = await sync.history(s);
      final gone = h.firstWhere((f) => f.fileId == 'gone');
      expect(gone.deleted, isTrue);
      await expectLater(sync.removeNow(s, gone, VaultSync.newRecoverySecret()), throwsA(isA<SyncSetupException>()));
      final r = await sync.removeNow(s, gone, rs);
      expect(r.versions, 1);
      expect(r.piecesDeleted, greaterThan(1));
      h = await sync.history(s);
      expect(h.firstWhere((f) => f.fileId == 'gone').versions.single.available, isFalse);
      expect(h.firstWhere((f) => f.fileId == 'stay').versions.single.available, isTrue);
      await s.delete('stay');
      expect((await sync.restoreMissing(s)).restored, 1);
      await s.close();
    });
  });

  test('start over on a server that needs an invite code uses the one kept at connect', () async {
    // A server of its own, which wants an invite code.
    final data = await Directory.systemTemp.createTemp('invite_server');
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    Process? srv;
    try {
      srv = await Process.start(
        'python',
        ['-m', 'uvicorn', 'app.main:create_app', '--factory', '--port', '$port', '--log-level', 'warning'],
        workingDirectory: '${Directory.current.path}/server',
        environment: {
          'SYNC_DB_URL': 'sqlite:///${data.path.replaceAll(r'\', '/')}/sync.db',
          'SYNC_BLOB_DIR': '${data.path}/blobs',
          'SYNC_STAGING_DIR': '${data.path}/staging',
          'SYNC_INVITE_CODES': 'team-code',
        },
      );
    } catch (_) {
      markTestSkipped('python sync server not available');
      return;
    }
    srv.stderr.drain<void>();
    srv.stdout.drain<void>();
    final url = Uri.parse('http://127.0.0.1:$port');
    final client = HttpClient();
    for (var i = 0; i < 80; i++) {
      try {
        final r = await (await client.getUrl(url.resolve('/health'))).close();
        await r.drain<void>();
        if (r.statusCode == 200) break;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    client.close(force: true);
    try {
      final sync = VaultSync(outbox: MemoryOutbox());
      final s = await newVault();
      final rs = VaultSync.newRecoverySecret();
      await sync.connect(s, server: url.toString(), invite: 'team-code', recoverySecret: rs);
      expect(VaultSync.hasInvite(s), isTrue);
      await s.upsertItem(fileItem('n', 'Note', 'text/plain', VaultCategory.note).copyWith(content: 'x'));
      await sync.backupAll(s);
      final old = sync.status(s).account;
      // Before v3.4 the new account was asked for without the code: 403.
      final rs2 = VaultSync.newRecoverySecret();
      final r = await sync.startOver(s, rs, newSecret: rs2);
      expect(r.backup.uploaded, 1);
      expect(sync.status(s).account, isNot(old));
      expect(VaultSync.hasInvite(s), isTrue, reason: 'kept for the next start over');

      // A vault connected before the code was kept: it has to be given.
      final cfg = Map<String, dynamic>.from(s.extras['sync.config'] as Map)..remove('invite');
      await s.putExtra('sync.config', cfg);
      expect(VaultSync.hasInvite(s), isFalse);
      final rs3 = VaultSync.newRecoverySecret();
      final second = sync.status(s).account;
      await expectLater(
        sync.startOver(s, rs2, newSecret: rs3),
        throwsA(isA<SyncSetupException>().having((e) => e.message, 'message', contains('invite code'))),
      );
      expect(sync.status(s).account, second, reason: 'the old backup is untouched');
      // The upload queue was stopped before the new account was asked for.
      // Uploading while locked is still on, and the next backup on the old
      // account sets the queue up again by itself.
      expect(await sync.queueStatus(s), isNull);
      expect(VaultSync.lockedUpload(s), isTrue);
      await sync.backupAll(s);
      expect(await sync.queueStatus(s), isNotNull);
      await sync.startOver(s, rs2, newSecret: rs3, invite: 'team-code');
      expect(sync.status(s).account, isNot(second));
      expect(sync.startOverPending(s), isFalse);
      await s.close();
    } finally {
      srv.kill();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      try {
        await data.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('an onion address always goes through Tor, whatever the switch says', () {
    final onion = Uri.parse('http://abcdefghijklmnop.onion');
    expect(VaultSync.goesThroughTor(onion, false), isTrue);
    expect(VaultSync.goesThroughTor(Uri.parse('https://ABC.ONION:8443/'), false), isTrue);
    expect(VaultSync.goesThroughTor(Uri.parse('https://backup.example.org'), false), isFalse);
    expect(VaultSync.goesThroughTor(Uri.parse('https://backup.example.org'), true), isTrue);
    // A name that merely contains "onion" is an ordinary server.
    expect(VaultSync.goesThroughTor(Uri.parse('https://onion.example.org'), false), isFalse);
  });

  test('release builds take https, or http only to this phone itself', () {
    Uri n(String s) => VaultSync.normalizeServer(s, allowHttp: false);
    expect(n('backup.example.org').toString(), 'https://backup.example.org/');
    expect(n('http://127.0.0.1:8080').toString(), 'http://127.0.0.1:8080/');
    expect(n('http://localhost:8080').scheme, 'http');
    expect(() => n('http://192.168.1.41:8080'), throwsA(isA<SyncSetupException>()));
    expect(() => n('http://backup.example.org'), throwsA(isA<SyncSetupException>()));
    expect(() => n('ftp://backup.example.org'), throwsA(isA<SyncSetupException>()));
  });
}

/// Previews without the platform: a few bytes, for every video.
class _FakePreviews implements PreviewMaker {
  bool free = true;
  final made = <String>[];

  @override
  bool wants(IndexEntry entry) => entry.item.mimeType.startsWith('video/');

  @override
  Future<bool> unmetered() async => free;

  @override
  Future<Preview?> make(VaultSession session, IndexEntry entry) async {
    made.add(entry.item.id);
    final small = Uint8List.fromList(utf8.encode('preview of ${entry.item.id}'));
    return Preview(MemorySyncSource(small), small.length, 'video/mp4', () async {});
  }
}

/// Runs [afterBackup] after every backup: lets a test break the server
/// between "start over" uploading and checking.
class _SabotagedSync extends VaultSync {
  Future<void> Function()? afterBackup;
  _SabotagedSync() : super(outbox: MemoryOutbox());

  @override
  Future<BackupSummary> backupAll(
    VaultSession session, {
    void Function(int done, int total, String title)? onProgress,
    bool offline = false,
    bool holdForWifi = true,
  }) async {
    final r = await super.backupAll(session, onProgress: onProgress, offline: offline, holdForWifi: holdForWifi);
    await afterBackup?.call();
    return r;
  }
}

/// Orbot, as the app asks it (TorProxy.kt): a stand-in. With [signer], it
/// refuses like the phone does when the expected signer differs.
class StandInOrbot implements OrbotProbe {
  final int? port;
  final String? signer;
  final String decision;

  /// Like Orbot 17.9.6 and later: it never answers, so the phone's side
  /// (TorProxy.query) reports Orbot's default port, not confirmed.
  final bool silent;
  const StandInOrbot({this.port, this.signer, this.decision = 'use', this.silent = false});

  @override
  Future<OrbotInfo> query({String? expectedSigner}) async {
    if (decision != 'use') return OrbotInfo(installed: decision != 'notInstalled', signer: signer, decision: decision);
    if (expectedSigner != null && signer != null && expectedSigner != signer) {
      return OrbotInfo(installed: true, signer: signer, decision: 'otherApp');
    }
    if (silent) return OrbotInfo(installed: true, signer: signer, decision: 'use', httpPort: 8118, confirmed: false);
    return OrbotInfo(installed: true, signer: signer, decision: 'use', httpPort: port, confirmed: true);
  }
}

/// A TLS server with a TEST-ONLY certificate ([cert].pem / .key) that
/// passes requests on to the python server at [upstream]: the server's TLS
/// front, or an impostor's.
class TlsFront {
  final HttpServer server;
  final HttpClient client = HttpClient();
  final List<String> seen = [];
  TlsFront._(this.server);
  int get port => server.port;

  static Future<TlsFront> start(String cert, Uri upstream) async {
    final ctx = SecurityContext()
      ..useCertificateChain('$cert.pem')
      ..usePrivateKey('$cert.key');
    final f = TlsFront._(await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, ctx));
    const hop = {'host', 'connection', 'keep-alive', 'content-length', 'transfer-encoding'};
    f.server.listen((req) async {
      f.seen.add('${req.method} ${req.uri}');
      final out = await f.client.openUrl(req.method, upstream.resolve(req.uri.toString()));
      req.headers.forEach((k, v) {
        if (hop.contains(k)) return;
        for (final x in v) {
          out.headers.add(k, x);
        }
      });
      out.contentLength = req.contentLength;
      await out.addStream(req);
      final resp = await out.close();
      req.response.statusCode = resp.statusCode;
      resp.headers.forEach((k, v) {
        if (hop.contains(k)) return;
        for (final x in v) {
          req.response.headers.add(k, x);
        }
      });
      req.response.contentLength = resp.contentLength;
      await req.response.addStream(resp);
      await req.response.close();
    });
    return f;
  }

  Future<void> close() async {
    client.close(force: true);
    await server.close(force: true);
  }
}

/// One address whose connections go to [target]: the real server's front,
/// or, once switched, someone else's.
class Switchboard {
  final ServerSocket socket;
  int target;
  Switchboard._(this.socket, this.target);
  int get port => socket.port;

  static Future<Switchboard> start(int target) async {
    final b = Switchboard._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0), target);
    b.socket.listen((c) async {
      final up = await Socket.connect(InternetAddress.loopbackIPv4, b.target);
      c.listen(up.add, onDone: up.destroy, onError: (_) => up.destroy());
      up.listen(c.add, onDone: c.destroy, onError: (_) => c.destroy());
    });
    return b;
  }

  Future<void> close() => socket.close();
}
