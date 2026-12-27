// What gives way when everything is full, and the backup: only the phone's copy
// of what it has goes, and it is never sent a deletion. Against the real sync
// server (python + uvicorn, started here). Not skippable: if the server can't
// start, every test fails.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/recorder/overwrite.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/previews.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/text/texts.g.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/shells/piece_sizes.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';
import 'package:sync_core/sync_core.dart';

import 'support/pins.dart';

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

const mb = 1 << 20;
final DateTime opened = DateTime(2026, 12, 26, 12);

class _Previews implements PreviewMaker {
  bool wifi = true;

  /// Of its small copies; null: a few bytes.
  int? bytes;
  @override
  bool wants(IndexEntry e) => e.fileKey != null;
  @override
  Future<bool> unmetered() async => wifi;
  @override
  Future<Preview?> make(VaultSession session, IndexEntry e) async {
    final small = bytes == null ? Uint8List.fromList(utf8.encode('small copy of ${e.item.id}')) : noise(bytes!, 9);
    return Preview(MemorySyncSource(small), small.length, e.item.mimeType, () async {});
  }
}

void main() {
  late Directory tmp;
  late VaultCrypto crypto;
  late Process server;
  late Uri serverUrl;
  late Directory serverData;
  late _Previews previews;

  setUpAll(() async {
    serverData = await Directory.systemTemp.createTemp('overwrite_backup_server');
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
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
    server.stderr.drain<void>();
    server.stdout.drain<void>();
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
    if (!up) throw StateError('the sync server did not start (pip install -r server/requirements.txt)');
  });

  tearDownAll(() async {
    server.kill();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    try {
      await serverData.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('overwrite_backup');
    previews = _Previews();
    crypto = VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 64);
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  /// A vault with one small piece.
  VaultCrypto small() => VaultCrypto(
        minPinLength: 1,
        binding: FixedDeviceBinding(),
        pinParams: KdfParams.testing,
        growChunks: 4,
        pieceSizes: PieceSizes(capBytes: 6 * mb),
      );

  const fast = RetryPolicy(maxAttempts: 2, initialBackoff: Duration(milliseconds: 10), maxBackoff: Duration(milliseconds: 20));
  File vaultFile() => File('${tmp.path}/c.bin');
  Future<VaultSession> newVault() => VaultContainer.create(vaultFile(), crypto, pin: pb('482913'), initialChunks: 64);
  Future<(VaultSync, VaultSession, Uint8List)> connected() async {
    final sync = VaultSync(outbox: MemoryOutbox(), previews: previews, retry: fast);
    final s = await newVault();
    final rs = VaultSync.newRecoverySecret();
    await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
    return (sync, s, rs);
  }

  Future<(SyncEngine, SyncApi)> engineOn(VaultSession s, {JournalStore? journal}) async {
    final identity = SyncIdentity.fromJson(Map<String, dynamic>.from((s.extras['sync.config'] as Map)['identity'] as Map));
    final api = SyncApi(serverUrl);
    await useIdentity(api, identity);
    return (
      await SyncEngine.create(api: api, keys: await identity.keys(), journal: journal ?? MemoryJournalStore()),
      api,
    );
  }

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

  /// Recorded with the app's camera, so many days ago.
  Future<Uint8List> put(VaultSession s, String id, {int daysOld = 1, String mime = 'video/mp4', int seed = 1}) async {
    final at = opened.subtract(Duration(days: daysOld)), data = noise(mb, seed);
    await s.importBytes(
      data,
      VaultItem(
        id: id, title: '$id.x', category: ItemKind.video, mimeType: mime, fileSizeBytes: mb, //
        createdAt: at, updatedAt: at, tags: const ['camera'],
      ),
    );
    return data;
  }

  VaultItem note(String id, int bytes) => VaultItem(
        id: id, title: id, category: ItemKind.document, mimeType: 'application/octet-stream', fileSizeBytes: bytes, //
        createdAt: opened, updatedAt: opened,
      );

  /// What the server stored, as files.
  Iterable<File> blobs() => Directory('${serverData.path}/blobs').listSync(recursive: true).whereType<File>();

  /// Makes room for one item more than fits.
  Future<bool> replace(VaultSync sync, VaultSession s) async {
    final bytes = max(0, (await s.room()).free) + mb ~/ 2;
    return Overwrite.inPlaceOfOlder(s, Overwriting(opened), (makeRoom) => makeRoom(bytes), backup: sync);
  }

  Map<String, dynamic> job(VaultSession s, String id) => ((s.extras['sync.journal'] as Map)['jobs'] as Map)[id] as Map<String, dynamic>;

  /// What has been deleted in the backup, by the server's log: no version of
  /// it is a current one.
  Future<Set<String>> deleted(VaultSession s) async {
    final (engine, api) = await engineOn(s);
    try {
      return {
        for (final MapEntry(:key, :value) in (await engine.history()).entries)
          if (value.every((v) => v.retired != null)) key,
      };
    } finally {
      api.close();
    }
  }

  test('of what the backup has only the phone\'s copy goes: the item stays, and comes back whole', () async {
    final (sync, s, _) = await connected();
    final video = await put(s, 'video', daysOld: 9);
    await put(s, 'photo', daysOld: 5, mime: 'image/jpeg', seed: 2);
    await sync.backupAll(s);
    await put(s, 'never sent', daysOld: 20, seed: 3);

    expect(await replace(sync, s), isTrue);
    expect(s.entryById('video')!.isReleased, isTrue);
    expect(s.entryById('never sent')!.isReleased, isFalse, reason: 'older, but it exists nowhere else');
    expect(Overwrite.log(s).single.kept, Kept.elsewhere);
    expect(Overwrite.there(s, 'video')!.asked, isTrue);
    expect(DateTime.now().difference(Overwrite.there(s, 'video')!.on), lessThan(const Duration(minutes: 1)));
    expect(Overwrite.there(s, 'never sent'), isNull);
    expect(s.entryById('video')!.released!.previewKey, isNull);
    expect(await replace(sync, s), isTrue);
    expect(s.entryById('photo')!.released!.previewKey, isNotNull, reason: 'a photo leaves its small copy');

    await sync.backupAll(s);
    expect(await deleted(s), isEmpty);
    expect(VaultSync.alarms(s), isEmpty);
    await sync.fetchBack(s, 'video');
    expect(await s.readAll(s.entryById('video')!), video);
    expect(Overwrite.there(s, 'video'), isNull);
    expect((s.extras[Overwrite.thereKey] as Map).keys, ['photo']);
    await s.close();
  });

  for (final damaged in [false, true]) {
    test('the server says "all there", and then a piece is ${damaged ? 'damaged' : 'missing'}: the item stays and says so', () async {
      final (sync, s, _) = await connected();
      final video = await put(s, 'video');
      final before = blobs();
      await sync.backupAll(s);
      // The largest it stored for this video: a piece of its content. Its
      // database goes on saying that it has it.
      final piece = (blobs().toList()..removeWhere((f) => before.any((b) => b.path == f.path)))
          .reduce((a, b) => a.lengthSync() >= b.lengthSync() ? a : b);
      expect(piece.lengthSync(), greaterThan(1000));
      final kept = await piece.readAsBytes();
      damaged ? await piece.writeAsBytes(Uint8List(kept.length)) : await piece.delete();

      expect(await replace(sync, s), isTrue);
      expect(Overwrite.there(s, 'video')!.asked, isTrue);
      expect(Overwrite.there(s, 'video')!.failed, isNull);
      for (var i = 0; i < 2; i++) {
        await expectLater(
          sync.fetchBack(s, 'video'),
          throwsA(isA<SyncSetupException>().having((e) => e.message, 'message', Tx.thereNotHandedOver)),
        );
        expect(s.entryById('video')!.isReleased, isTrue);
        expect(Overwrite.there(s, 'video')!.failed, isNotNull);
        final alarm = VaultSync.alarms(s).single;
        expect((alarm.kind, alarm.count), ('gave-way', 1), reason: 'once, however often it is tried');
      }
      // A backup doesn't take it out of the list either, nor stops at it.
      await s.upsertItem(s.entryById('video')!.item.copyWith(isFavorite: true));
      await sync.backupAll(s);
      expect(s.entryById('video')!.isReleased, isTrue);
      expect(Overwrite.there(s, 'video')!.failed, isNotNull);
      expect(await deleted(s), isNot(contains('video')));

      // Nothing more goes on this server's word, until that has been read.
      await put(s, 'next', seed: 5);
      await sync.backupAll(s);
      expect(await replace(sync, s), isFalse);
      await sync.dismissAlarm(s, 'gave-way');
      expect(await replace(sync, s), isTrue);
      expect(s.entryById('next')!.isReleased, isTrue);

      // If the server has it again, it comes back, and nothing is said any more.
      await piece.writeAsBytes(kept);
      await sync.fetchBack(s, 'video');
      expect(await s.readAll(s.entryById('video')!), video);
      expect(Overwrite.there(s, 'video'), isNull);
      await s.close();
    });
  }

  test('it leaves and is noted in one commit: if that fails, neither', () async {
    crypto = small();
    final (sync, s, _) = await connected();
    final video = await put(s, 'v');
    await sync.backupAll(s);
    final before = jsonEncode(s.extras);
    // One that can't be written down, and one for which there is no room.
    for (final bad in [Object(), 'x' * (8 * mb)]) {
      await expectLater(sync.leaveThere(s, s.entryById('v')!, (_) => {'k': 1, 'l': bad}), throwsA(anything));
      expect(s.extras.keys, isNot(anyElement(anyOf('k', 'l'))));
    }
    expect(await s.readAll(s.entryById('v')!), video);
    expect(jsonEncode(s.extras), before);
    await sync.leaveThere(s, s.entryById('v')!, (title) => {'k': title});
    expect(s.entryById('v')!.isReleased, isTrue);
    expect(s.extras['k'], 'v.x');
    await s.close();
  });

  test('with no room left even for its small copy, a photo leaves without one', () async {
    crypto = small();
    final (sync, s, _) = await connected();
    await put(s, 'photo', daysOld: 9, mime: 'image/jpeg');
    await put(s, 'only here', daysOld: 5, seed: 2);
    await sync.backupAll(s);
    // (What is backed up by hand from here on: the third isn't.)
    await s.putExtra('sync.auto', false);
    await put(s, 'never sent', daysOld: 10, seed: 3);
    final left = await s.roomLeft();
    await s.importBytes(noise(left, 4), note('fills it', left));
    expect(await s.roomLeft(), 0);
    // (Larger than what the vault keeps free for its index.)
    previews.bytes = 500000;

    expect(await replace(sync, s), isTrue);
    expect(s.entryById('photo')!.isReleased, isTrue, reason: 'what the backup has goes first');
    expect(s.entryById('photo')!.released!.previewKey, isNull);
    expect(s.entryById('never sent'), isNotNull);
    expect(Overwrite.log(s).map((r) => r.kept), [Kept.elsewhereUnchecked]);
    await s.close();
  });

  for (final kind in ['revoked', 'restricted']) {
    test('what this phone can not fetch any more ($kind) stays on it, though the server is not asked', () async {
      final (sync, s, rs) = await connected();
      final video = await put(s, 'v', daysOld: 9);
      await sync.backupAll(s);
      final other = await VaultContainer.create(File('${tmp.path}/other.bin'), crypto, pin: pb('111222'), initialChunks: 64);
      final otherSync = VaultSync(outbox: MemoryOutbox(), previews: previews, retry: fast);
      await otherSync.recoverInto(other, server: serverUrl.toString(), recoverySecret: rs);
      final me = (await otherSync.devices(other)).firstWhere((d) => !d.isThisPhone);
      await otherSync.applyChoices(
          other, rs, {me.id: kind == 'revoked' ? PhoneChoice.revokeNow : PhoneChoice.revokeAfterSending});
      await expectLater(sync.backupAll(s), throwsA(isA<PhoneRefusedException>()));
      expect(VaultSync.alarms(s).single.kind, kind);

      await s.putExtra('sync.auto', false); // backed up by hand: nobody asks the server
      expect(await replace(sync, s), isFalse);
      await sync.dismissAlarm(s);
      expect(await replace(sync, s), isFalse, reason: 'it is no less so once the alarm was read');
      expect(await s.readAll(s.entryById('v')!), video);
      expect(Overwrite.log(s), isEmpty);

      // What the backup never had is no part of that.
      await put(s, 'never sent', seed: 2);
      expect(await replace(sync, s), isTrue);
      expect(s.entryById('never sent'), isNull);
      expect(s.entryById('v')!.isReleased, isFalse);

      // Nor does it say anything of another account.
      await sync.disconnect(s);
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: VaultSync.newRecoverySecret());
      await sync.backupAll(s);
      expect(await replace(sync, s), isTrue);
      expect(s.entryById('v')!.isReleased, isTrue);
      await s.close();
      await other.close();
    });
  }

  test('a note without the release says nothing', () async {
    final (sync, s, _) = await connected();
    await put(s, 'v');
    await sync.backupAll(s);
    await s.putExtra(Overwrite.thereKey, Overwrite.withThere(s, 'v', There(opened, asked: true)));
    expect(s.entryById('v')!.isReleased, isFalse);
    expect(Overwrite.there(s, 'v'), isNull);
    await s.close();
  });

  test('what is gone for good is never deleted in the backup, however little it has of it', () async {
    final (sync, s, _) = await connected();
    await put(s, 'only the small copy');
    await s.putExtra('sync.wifiOriginals', true);
    previews.wifi = false;
    await sync.backupAll(s);
    expect(job(s, VaultSync.previewId('only the small copy'))['state'], 'committed');
    expect(await replace(sync, s), isTrue);
    expect(s.entryById('only the small copy'), isNull);
    expect(Overwrite.log(s).single.kept, Kept.gone);
    for (var i = 0; i < 2; i++) {
      final r = await sync.backupAll(s);
      expect(r.removed, 0);
    }
    expect(await deleted(s), isEmpty);

    // What its owner deletes is, as before.
    await put(s, 'deleted by hand', seed: 4);
    await s.putExtra('sync.wifiOriginals', null);
    previews.wifi = true;
    await sync.backupAll(s);
    await s.delete('deleted by hand');
    await sync.backupAll(s);
    expect(await deleted(s), contains('deleted by hand'));
    expect(await deleted(s), isNot(contains(VaultSync.previewId('only the small copy'))));
    await s.close();
  });

  test('what it can\'t be told of stays: renamed since, half sent, queued, or under an alarm', () async {
    final (sync, s, _) = await connected();
    await put(s, 'v');
    await sync.backupAll(s);
    final before = s.extras['sync.journal'] as Map<String, dynamic>;
    Future<void> check(String why, bool goes) async {
      final list = await Overwrite.wouldGo(s, max(0, (await s.room()).free) + mb ~/ 2, Overwriting(opened), backup: sync);
      expect(list?.length, goes ? 1 : null, reason: why);
      if (!goes) expect(await replace(sync, s), isFalse, reason: why);
      expect(s.entryById('v')!.fileKey, isNotNull);
    }

    Future<void> withJob(String why, void Function(Map<String, dynamic> job) change) async {
      final j = jsonDecode(jsonEncode(before)) as Map<String, dynamic>;
      change((j['jobs'] as Map)['v'] as Map<String, dynamic>);
      await s.putExtra('sync.journal', j);
      await check(why, false);
      await s.putExtra('sync.journal', before);
    }

    await check('as it is', true);
    await withJob('half sent', (j) => j['state'] = 'planned');
    await withJob('queued', (j) => j['queued'] = true);
    await withJob('from an earlier version', (j) => j.remove('manifest'));
    await withJob('not known since when', (j) => j.remove('at'));
    await s.putExtra('sync.alarm', [BackupAlarm('rollback', 1, DateTime.now()).toJson()]);
    await check('an alarm', false);
    await s.putExtra('sync.alarm', null);
    await check('no alarm any more', true);
    await s.upsertItem(s.entryById('v')!.item.copyWith(title: 'another name'));
    await check('renamed', false);
    await sync.backupAll(s);
    expect((await Overwrite.wouldGo(s, max(0, (await s.room()).free) + 1, Overwriting(opened), backup: sync))?.length, 1);
    await s.close();
  });

  test('items backed up by an earlier version can go after the next backup, if the vault is set to it', () async {
    final (sync, s, _) = await connected();
    await put(s, 'v');
    await sync.backupAll(s);
    final manifest = job(s, 'v')['manifest'];
    expect(manifest, isA<String>());
    final j = s.extras['sync.journal'] as Map<String, dynamic>;
    ((j['jobs'] as Map)['v'] as Map).remove('manifest');
    await s.putExtra('sync.journal', j);
    await sync.backupAll(s);
    expect(job(s, 'v')['manifest'], isNull);
    await Overwrite.setReplacing(s, true);
    await sync.backupAll(s);
    expect(job(s, 'v')['manifest'], manifest);
    await s.close();
  });

  test('without a connection it goes by what was noted, says so, and comes back later', () async {
    final (sync, s, _) = await connected();
    final video = await put(s, 'v');
    await sync.backupAll(s);
    final config = s.extras['sync.config'] as Map<String, dynamic>;
    // It takes the connection and says nothing: only the time ends that.
    final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    await s.putExtra('sync.config', {...config, 'server': 'http://127.0.0.1:${silent.port}'});
    sync.askFor = const Duration(seconds: 2);
    final clock = Stopwatch()..start();
    final j = s.extras['sync.journal'] as Map<String, dynamic>;
    ((j['jobs'] as Map)['v'] as Map)['at'] = '2026-12-03T11:00:00.000Z';
    await s.putExtra('sync.journal', j);
    expect(await replace(sync, s), isTrue);
    expect(clock.elapsed, greaterThan(const Duration(seconds: 2)));
    expect(clock.elapsed, lessThan(const Duration(seconds: 6)));
    await silent.close();
    expect(s.entryById('v')!.isReleased, isTrue);
    expect(Overwrite.log(s).single.kept, Kept.elsewhereUnchecked);
    expect(Overwrite.log(s).single.on, DateTime.utc(2026, 12, 3, 11).toLocal());
    expect((Overwrite.there(s, 'v')!.asked, Overwrite.there(s, 'v')!.on), (false, DateTime.utc(2026, 12, 3, 11).toLocal()));
    await expectLater(
      sync.fetchBack(s, 'v'),
      throwsA(isA<SyncSetupException>().having((e) => e.message, 'message', Tx.thereNotReached)),
    );
    expect(Overwrite.there(s, 'v')!.failed, isNull, reason: 'not reached is not missing');
    await s.putExtra('sync.config', config);
    await sync.fetchBack(s, 'v');
    expect(await s.readAll(s.entryById('v')!), video);
    await s.close();
  });

  test('backed up by hand only, the server is not asked', () async {
    final (sync, s, _) = await connected();
    await put(s, 'v');
    await sync.backupAll(s);
    await s.putExtra('sync.auto', false);
    expect(await replace(sync, s), isTrue);
    expect(Overwrite.log(s).single.kept, Kept.elsewhereUnchecked);
    await s.close();
  });

  test('if the server lost a piece and knows it, the item stays on the phone', () async {
    final (sync, s, _) = await connected();
    final video = await put(s, 'v');
    await sync.backupAll(s);
    final (engine, api) = await engineOn(s);
    final m = await engine.manifestOf(job(s, 'v')['manifest'] as String);
    api.close();
    await serverSql('delete from pieces where account_id=? and id=?', [sync.status(s).account!, m.pieces.last.$1]);
    expect(await replace(sync, s), isFalse);
    expect(await s.readAll(s.entryById('v')!), video);
    expect(Overwrite.log(s), isEmpty);
    expect(s.extras[Overwrite.thereKey] ?? const {}, isEmpty);
    await s.close();
  });

  test('a server that refuses this phone is not one that could not be reached: nothing is left to it', () async {
    final (sync, s, _) = await connected();
    final video = await put(s, 'v');
    await sync.backupAll(s);
    final refusing = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var asked = 0;
    refusing.listen((r) async {
      asked++;
      await r.drain<void>();
      r.response.statusCode = 403;
      await r.response.close();
    });
    await s.putExtra('sync.config', {...s.extras['sync.config'] as Map<String, dynamic>, 'server': 'http://127.0.0.1:${refusing.port}'});
    expect(await replace(sync, s), isFalse);
    expect(asked, greaterThan(0));
    expect(await s.readAll(s.entryById('v')!), video);
    expect(Overwrite.log(s), isEmpty);
    await s.close();
    await refusing.close(force: true);
  });

  test('a slow server gets so long in all, not for each answer', () async {
    final (sync, s, _) = await connected();
    await put(s, 'v');
    await sync.backupAll(s);
    var delay = Duration.zero;
    final slow = await HttpServer.bind(InternetAddress.loopbackIPv4, 0), client = HttpClient()..autoUncompress = false;
    const own = {'host', 'content-length', 'transfer-encoding', 'connection'};
    slow.listen((r) async {
      try {
        final body = await r.fold<List<int>>([], (a, b) => a..addAll(b));
        await Future<void>.delayed(delay);
        final on = await client.openUrl(r.method, serverUrl.resolve('${r.uri}'));
        r.headers.forEach((k, v) => own.contains(k) ? null : on.headers.set(k, v));
        on.contentLength = body.length;
        on.add(body);
        final answer = await on.close();
        r.response.statusCode = answer.statusCode;
        answer.headers.forEach((k, v) => own.contains(k) ? null : r.response.headers.set(k, v));
        await answer.pipe(r.response);
      } catch (_) {} // the phone no longer waits for it
    });
    await s.putExtra('sync.config', {...s.extras['sync.config'] as Map<String, dynamic>, 'server': 'http://127.0.0.1:${slow.port}'});
    sync.askFor = const Duration(seconds: 3);
    await sync.look(s);
    expect((await sync.ask(s, s.entryById('v')!)).asked, isTrue, reason: 'it does answer');
    delay = const Duration(milliseconds: 1500);
    await sync.look(s);
    final clock = Stopwatch()..start();
    expect((await sync.ask(s, s.entryById('v')!)).asked, isFalse);
    expect(clock.elapsed, lessThan(const Duration(seconds: 5)));
    // And that was all the time there is: the next item isn't asked about.
    clock.reset();
    expect((await sync.ask(s, s.entryById('v')!)).asked, isFalse);
    expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
    await s.close();
    client.close(force: true);
    await slow.close(force: true);
  });

  test('if the backup says it has not got it any more, it stays on the phone', () async {
    final (sync, s, _) = await connected();
    final video = await put(s, 'v');
    await sync.backupAll(s);
    final (engine, api) = await engineOn(s);
    await engine.deleteFile('v', job(s, 'v')['version'] as String);
    api.close();
    expect(await replace(sync, s), isFalse);
    expect(await s.readAll(s.entryById('v')!), video);
    expect(Overwrite.log(s), isEmpty);
    await s.close();
  });
}
