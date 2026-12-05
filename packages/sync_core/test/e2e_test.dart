// End to end against the real server (python + uvicorn) and a flaky TCP
// proxy that cuts connections mid-stream. No Docker needed.
//
// Run:  dart test test/e2e_test.dart   (needs `pip install -r ../../server/requirements.txt`)
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sync_core/src/crypto.dart' show sha256;
import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';

final serverDir = Directory('../../server').absolute.path;

Future<int> freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final p = s.port;
  await s.close();
  return p;
}

Future<void> waitHttp(Uri url) async {
  final c = HttpClient();
  for (var i = 0; i < 100; i++) {
    try {
      final r = await (await c.getUrl(url)).close();
      if (r.statusCode == 200) {
        c.close();
        return;
      }
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  throw StateError('server did not start at $url');
}

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

void main() {
  late Directory tmp;
  late Process server;
  late Uri direct;
  final proxies = <Process>[];

  Future<Uri> startProxy({double cutRate = 0, double kbps = 0, double up = 0, double down = 0, int seed = 1}) async {
    final port = await freePort();
    final p = await Process.start('python', [
      'harness/flaky_proxy.py',
      '--listen', '$port',
      '--upstream', '127.0.0.1:${direct.port}',
      '--cut-rate', '$cutRate',
      '--kbps', '$kbps',
      '--up', '$up',
      '--down', '$down',
      '--seed', '$seed',
    ], workingDirectory: serverDir);
    proxies.add(p);
    await p.stdout.transform(utf8.decoder).firstWhere((l) => l.contains('flaky proxy on'));
    return Uri.parse('http://127.0.0.1:$port');
  }

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('sync_e2e');
    final port = await freePort();
    server = await Process.start(
      'python',
      ['-m', 'uvicorn', 'app.main:create_app', '--factory', '--port', '$port', '--log-level', 'warning'],
      workingDirectory: serverDir,
      environment: {
        'SYNC_DB_URL': 'sqlite:///${tmp.path.replaceAll('\\', '/')}/sync.db',
        'SYNC_BLOB_DIR': '${tmp.path}/blobs',
        'SYNC_STAGING_DIR': '${tmp.path}/staging',
        'SYNC_APPEND_ONLY_DEFAULT': 'true',
      },
    );
    server.stderr.transform(utf8.decoder).listen((l) => stderr.write('[server] $l'));
    direct = Uri.parse('http://127.0.0.1:$port');
    await waitHttp(direct.resolve('/health'));
  });

  tearDownAll(() async {
    for (final p in proxies) {
      p.kill();
    }
    server.kill();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<(SyncIdentity, Uint8List)> newAccount() async {
    final api = SyncApi(direct);
    final r = await createAccount(api);
    api.close();
    return r;
  }

  Future<SyncEngine> engineFor(SyncIdentity id, Uri url, {JournalStore? journal}) async {
    final api = SyncApi(url, timeout: const Duration(seconds: 10));
    await useIdentity(api, id);
    return SyncEngine.create(
      api: api,
      keys: await id.keys(),
      journal: journal ?? MemoryJournalStore(),
      retry: const RetryPolicy(initialBackoff: Duration(milliseconds: 50), maxBackoff: Duration(milliseconds: 500)),
    );
  }

  Future<File> writeFile(String name, Uint8List data) async {
    final f = File('${tmp.path}/src/$name');
    await f.parent.create(recursive: true);
    await f.writeAsBytes(data);
    return f;
  }

  test('backup through a link that cuts 30% of connections; restore on a new phone from the phrase alone', () async {
    final (id, phrase) = await newAccount();
    final flaky = await startProxy(cutRate: 0.3, seed: 3);
    final engine = await engineFor(id, flaky);

    final files = {
      'video.mp4': noise(3 * 1024 * 1024, 1),
      'notes.txt': Uint8List.fromList(utf8.encode('Source met at the bridge. ' * 40000)),
      'tiny.json': Uint8List.fromList(utf8.encode('{"k":1}')),
    };
    for (final MapEntry(key: name, value: data) in files.entries) {
      final r = await engine.backupFile(
        await writeFile(name, data),
        fileId: name,
        meta: {'title': name, 'mime': name.endsWith('.txt') ? 'text/plain' : 'application/octet-stream'},
      );
      print('[measure] $r');
    }

    // New phone: only the account id and the recovery secret.
    final api2 = SyncApi(direct);
    final id2 = await recoverAccess(api2, id.account, phrase);
    expect(id2.device, isNot(id.device));
    expect(id2.srk, id.srk);
    final engine2 = await engineFor(id2, direct);
    final restored = await engine2.restoreAll(Directory('${tmp.path}/restored'));
    expect(restored.length, files.length);
    for (final f in restored) {
      expect(await f.readAsBytes(), files[f.uri.pathSegments.last], reason: f.path);
    }
  });

  test('an item edited after an interrupted backup is planned again (longer and shorter)', () async {
    for (final edited in ['EDITED: new contact details here ' * 20, 'short']) {
      final (id, _) = await newAccount();
      final engine = await engineFor(id, direct);
      final v1 = Uint8List.fromList(utf8.encode('source: meet at the north gate ' * 30));
      // The first run plans, then dies before sending anything.
      await expectLater(
        engine.backupSource(_FailOnce(v1), fileId: 'n1', meta: {'title': 'n1', 'v': 1}),
        throwsStateError,
      );
      final v2 = Uint8List.fromList(utf8.encode(edited));
      await engine.backupSource(MemorySyncSource(v2), fileId: 'n1', meta: {'title': 'n1', 'v': 2});
      final out = Directory('${tmp.path}/edited_${v2.length}');
      final restored = await (await engineFor(id, direct)).restoreAll(out);
      expect(restored, hasLength(1));
      expect(await restored.single.readAsBytes(), v2);
    }
  });

  test('restore carries on past a file it cannot restore, and keeps same-named files apart', () async {
    final (id, _) = await newAccount();
    final engine = await engineFor(id, direct);
    await engine.backupSource(MemorySyncSource(Uint8List.fromList(utf8.encode('one'))), fileId: 'a', meta: {'title': 'notes.txt'});
    await engine.backupSource(MemorySyncSource(Uint8List.fromList(utf8.encode('two'))), fileId: 'b', meta: {'title': 'notes.txt'});
    final out = Directory('${tmp.path}/same_names');
    final failures = <String>[];
    final restored = await (await engineFor(id, direct)).restoreAll(out, onError: (f, e) => failures.add(f));
    expect(failures, isEmpty);
    expect(restored.map((f) => f.uri.pathSegments.last).toSet(), {'notes.txt', 'notes (2).txt'});
  });

  test('the same content is never uploaded twice (dedup), across files', () async {
    final (id, _) = await newAccount();
    final engine = await engineFor(id, direct);
    final data = noise(2 * 1024 * 1024, 9);
    final a = await engine.backupFile(await writeFile('a.bin', data), fileId: 'a', meta: {'title': 'a.bin'});
    final b = await engine.backupFile(await writeFile('b.bin', data), fileId: 'b', meta: {'title': 'b.bin'});
    print('[measure] first: $a');
    print('[measure] duplicate: $b');
    expect(a.piecesUploaded, a.piecesTotal);
    expect(b.piecesUploaded, 0);
    expect(b.wireBytes, lessThan(a.wireBytes ~/ 50));
  });

  test('pockets of signal: link up 2 s, down 3 s, 64 kB/s', () async {
    final (id, _) = await newAccount();
    final pocketLink = await startProxy(kbps: 512, up: 2, down: 3, seed: 5);
    final engine = await engineFor(id, pocketLink);
    final data = noise(1024 * 1024, 11);
    final r = await engine.backupFile(await writeFile('pocket.bin', data), fileId: 'p', meta: {'title': 'p.bin'});
    print('[measure] pockets: $r');
    // piecesUploaded can be lower than piecesTotal: a piece whose final
    // acknowledgement was lost was completed by the server, not re-sent.
    // The byte-for-byte restore below is the real check.
    final restored = await (await engineFor(id, direct)).restoreAll(Directory('${tmp.path}/pocket_out'));
    expect(await restored.single.readAsBytes(), data);
  });

  test('a lost acknowledgement on the log append is recovered, not duplicated', () async {
    final (id, _) = await newAccount();
    final journal = _RecordingJournal();
    final engine = await engineFor(id, direct, journal: journal);
    await engine.backupFile(await writeFile('one.txt', noise(1000, 1)), fileId: 'one', meta: {'title': 'one.txt'});
    await engine.backupFile(await writeFile('two.txt', noise(1000, 2)), fileId: 'two', meta: {'title': 'two.txt'});
    // Simulate: the append for "two" reached the server, but the phone crashed
    // before saving its journal. Put the journal back exactly as it was last
    // saved before that commit: "two" planned, chain still at the old position.
    final preCommit = journal.history.lastWhere(
      (h) => ((jsonDecode(h) as Map)['jobs'] as Map?)?['two']?['state'] == 'planned',
    );
    journal.data = jsonDecode(preCommit) as Map<String, dynamic>;
    await engine.backupFile(await writeFile('two.txt', noise(1000, 2)), fileId: 'two', meta: {'title': 'two.txt'});
    await engine.backupFile(await writeFile('three.txt', noise(1000, 3)), fileId: 'three', meta: {'title': 'three.txt'});

    final log = await engine.api.readLog();
    final bodies = await verifyLog(engine.sealer, log);
    final twos = bodies.expand((b) => b.ops).where((o) => o.file == 'two').length;
    expect(twos, 1, reason: 'the retried commit must not append a duplicate');
    expect(bodies.length, 3);
  });

  test('a server that tampers with a stored piece is caught on restore', () async {
    final (id, _) = await newAccount();
    final engine = await engineFor(id, direct);
    await engine.backupFile(await writeFile('t.bin', noise(300000, 4)), fileId: 't', meta: {'title': 't.bin'});
    final blobs = Directory('${tmp.path}/blobs/${id.account}');
    final victim = blobs.listSync(recursive: true).whereType<File>().where((f) => !f.path.contains('.tmp')).first;
    final bytes = await victim.readAsBytes();
    bytes[bytes.length ~/ 2] ^= 1;
    await victim.writeAsBytes(bytes);
    await expectLater(
      (await engineFor(id, direct)).restoreAll(Directory('${tmp.path}/tampered')),
      throwsA(isA<IntegrityException>()),
    );
  });

  test('a server that silently drops a log record is caught', () async {
    final (id, _) = await newAccount();
    final engine = await engineFor(id, direct);
    for (var i = 0; i < 3; i++) {
      await engine.backupFile(await writeFile('d$i.txt', noise(500, i)), fileId: 'd$i', meta: {'title': 'd$i.txt'});
    }
    final py = await Process.run('python', [
      '-c',
      'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); '
          'c.execute("delete from log where account_id=? and counter=2",(sys.argv[2],)); c.commit()',
      '${tmp.path}/sync.db',
      id.account,
    ]);
    expect(py.exitCode, 0, reason: '${py.stderr}');
    await expectLater(
      (await engineFor(id, direct)).restoreAll(Directory('${tmp.path}/dropped')),
      throwsA(isA<IntegrityException>()),
    );
  });

  test('a junk record in the log (from a stolen upload login) does not make the backup unrestorable', () async {
    final (id, phrase) = await newAccount();
    final journal = MemoryJournalStore();
    final engine = await engineFor(id, direct, journal: journal);
    await engine.backupFile(await writeFile('j1.txt', noise(900, 11)), fileId: 'j1', meta: {'title': 'j1.txt'});
    await engine.backupFile(await writeFile('j2.txt', noise(900, 12)), fileId: 'j2', meta: {'title': 'j2.txt'});

    // What the phone keeps while locked: a login that can only add. Whoever
    // lifts it from the phone can add a record nobody can read.
    final t = await engine.api.uploadToken();
    final thief = SyncApi(direct)..useUploadToken(id.account, t.token);
    await thief.appendLog(3, noise(1100, 13));
    thief.close();

    // The phone carries on: its next record is refused once (the counter
    // moved), it takes the chain as the server has it, and appends after.
    await engine.backupFile(await writeFile('j3.txt', noise(900, 14)), fileId: 'j3', meta: {'title': 'j3.txt'});

    // A new phone restores everything that was really backed up, and is
    // told that one record could not be read.
    final api2 = SyncApi(direct);
    final id2 = await recoverAccess(api2, id.account, phrase);
    final fresh = await engineFor(id2, direct);
    final restored = await fresh.restoreAll(Directory('${tmp.path}/junk_restored'));
    expect(restored.map((f) => f.uri.pathSegments.last).toSet(), {'j1.txt', 'j2.txt', 'j3.txt'});
    expect(fresh.unreadableRecords, 1);

    // The phone that was there all along reads it the same way.
    expect((await engine.liveFiles()).map((e) => e.fileId).toSet(), {'j1', 'j2', 'j3'});
    expect(engine.unreadableRecords, 1);
  });

  test('junk put under a piece name with the upload login is caught, replaced and set aside (N10)', () async {
    final (id, phrase) = await newAccount();
    final engine = await engineFor(id, direct);
    final data = noise(300 * 1024, 41);
    // Whoever lifted the locked phone's upload login (and saw the piece
    // names in its queue) is first, with junk.
    final t = await engine.api.uploadToken();
    final thief = SyncApi(direct)..useUploadToken(id.account, t.token);
    final codec = PieceCodec(await id.keys());
    final names = <String>[];
    for (final r in engine.chunker.chunkBytes(data)) {
      final name = await codec.idFor(Uint8List.sublistView(data, r.offset, r.end));
      names.add(name);
      await thief.putPiece(name, noise(r.length + 40, r.offset));
    }
    thief.close();
    await engine.backupSource(MemorySyncSource(data), fileId: 'ev', meta: {'title': 'ev.bin'});
    expect(engine.junkPieces.toSet(), names.toSet(), reason: 'every pre-filled piece was caught');
    expect(await engine.api.asides(names.first), hasLength(1), reason: 'the junk is kept aside, not deleted');
    final fresh = await engineFor(await recoverAccess(SyncApi(direct), id.account, phrase), direct);
    final out = await fresh.restoreAll(Directory('${tmp.path}/n10'));
    expect(await out.single.readAsBytes(), data);
    // A second backup of the same content finds nothing wrong.
    final again = await engineFor(id, direct);
    await again.backupSource(MemorySyncSource(data), fileId: 'ev2', meta: {'title': 'ev2.bin'});
    expect(again.junkPieces, isEmpty);
  });

  test('a record sent after a junk one, chained to a record that never arrived, is still read', () async {
    final (id, _) = await newAccount();
    final engine = await engineFor(id, direct);
    await engine.backupFile(await writeFile('q1.txt', noise(900, 21)), fileId: 'q1', meta: {'title': 'q1.txt'});

    // The locked phone had records 2 and 3 queued. A junk record took
    // place 2 first; the phone's own 2 is refused and dropped, and its 3,
    // which names the hash of the 2 that never arrived, goes in.
    final keys = await id.keys();
    final sealer = LogSealer(keys);
    final log = await engine.api.readLog();
    final chain = ChainState(counter: 1, lastHash: hex(await sha256(log.single.record)));
    await sealer.next(id.device, chain, [const LogOp.del(file: 'never-arrived', version: 'v')]);
    final (c3, r3) = await sealer.next(id.device, chain, [const LogOp.del(file: 'nothing', version: 'v')]);
    expect(c3, 3);
    final t = await engine.api.uploadToken();
    final queue = SyncApi(direct)..useUploadToken(id.account, t.token);
    await queue.appendLog(2, noise(1100, 22));
    await queue.appendLog(3, r3);
    queue.close();

    final fresh = await engineFor(id, direct);
    expect((await fresh.liveFiles()).map((e) => e.fileId), ['q1']);
    expect(fresh.unreadableRecords, 1);
  });

  test('an unreadable record does not excuse a gap, or a record swapped for another', () async {
    final sealer = LogSealer(await SyncKeys.derive(noise(32, 31)));
    final chain = ChainState();
    final recs = <({int seq, String device, int counter, Uint8List record})>[];
    for (var i = 0; i < 3; i++) {
      final (c, r) = await sealer.next('dev', chain, [LogOp.del(file: 'f$i', version: 'v')]);
      recs.add((seq: i + 1, device: 'dev', counter: c, record: r));
    }
    final junk = (seq: 4, device: 'dev', counter: 4, record: noise(1100, 32));

    // Junk at the end: read, and counted.
    final unreadable = <({String device, int counter})>[];
    expect((await verifyLog(sealer, [...recs, junk], unreadableOut: unreadable)).length, 3);
    expect(unreadable.single.counter, 4);

    // A record missing before it is still a gap.
    await expectLater(verifyLog(sealer, [recs[0], recs[2], junk]), throwsA(isA<IntegrityException>()));
    // A real record swapped for another real one is still a broken chain.
    final other = ChainState(counter: 1, lastHash: 'ff' * 32);
    final (_, forged) = await sealer.next('dev', other, [const LogOp.del(file: 'x', version: 'v')]);
    await expectLater(
      verifyLog(sealer, [recs[0], (seq: 2, device: 'dev', counter: 2, record: forged), recs[2]]),
      throwsA(isA<IntegrityException>()),
    );
    // A record this client saw before, replaced by junk, is still caught.
    final heads = <String, ChainState>{};
    await verifyLog(sealer, recs, headsOut: heads);
    await expectLater(
      verifyLog(sealer, [recs[0], recs[1], (seq: 3, device: 'dev', counter: 3, record: noise(1100, 33))], knownHeads: heads),
      throwsA(isA<IntegrityException>()),
    );
  });

  test('restore as of a time, or ignoring a device, undoes what came later or from it', () async {
    final (id, rs) = await newAccount();
    final a = await engineFor(id, direct);
    final v1 = Uint8List.fromList(utf8.encode('first version'));
    await a.backupSource(MemorySyncSource(v1), fileId: 'f1', meta: {'title': 'f1.txt'});
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    final cut = DateTime.now();
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    // A second device (say, a phone that was taken) edits f1 and adds f2.
    final api2 = SyncApi(direct);
    final id2 = await recoverAccess(api2, id.account, rs);
    final b = await engineFor(id2, direct);
    await b.backupSource(MemorySyncSource(Uint8List.fromList(utf8.encode('changed by the other device'))),
        fileId: 'f1', meta: {'title': 'f1.txt'});
    await b.backupSource(MemorySyncSource(Uint8List.fromList(utf8.encode('planted'))), fileId: 'f2', meta: {'title': 'f2.txt'});

    Future<Map<String, String>> restoreWith({DateTime? asOf, Set<String> exclude = const {}}) async {
      final out = Directory('${tmp.path}/asof_${asOf?.millisecondsSinceEpoch}_${exclude.length}');
      final files = await (await engineFor(id, direct)).restoreAll(out, asOf: asOf, excludeDevices: exclude);
      return {for (final f in files) f.uri.pathSegments.last: await f.readAsString()};
    }

    expect(await restoreWith(), {'f1.txt': 'changed by the other device', 'f2.txt': 'planted'});
    expect(await restoreWith(asOf: cut), {'f1.txt': 'first version'});
    expect(await restoreWith(exclude: {id2.device}), {'f1.txt': 'first version'});
    api2.close();
  });

  test('a file whose piece list is split over several manifests restores', () async {
    final (id, _) = await newAccount();
    final engine = await engineFor(id, direct);
    engine.piecesPerPart = 3;
    final data = noise(3 * 1024 * 1024, 9);
    final r = await engine.backupFile(await writeFile('big.bin', data), fileId: 'big', meta: {'title': 'big.bin'});
    expect(r.piecesTotal, greaterThan(6), reason: 'enough pieces for several parts');
    final live = await (await engineFor(id, direct)).liveFiles();
    final m = await engine.manifestOf(live.single.manifestId);
    expect(m.pieces.length, r.piecesTotal);
    final restored = await (await engineFor(id, direct)).restoreAll(Directory('${tmp.path}/split'));
    expect(await restored.single.readAsBytes(), data);
  });

  test('records the server already showed this client cannot be dropped from the end unnoticed', () async {
    final (id, _) = await newAccount();
    final journal = MemoryJournalStore();
    final engine = await engineFor(id, direct, journal: journal);
    for (var i = 0; i < 3; i++) {
      await engine.backupSource(MemorySyncSource(noise(400, i)), fileId: 't$i', meta: {'title': 't$i'});
    }
    expect(await engine.liveFiles(), hasLength(3));
    // The server quietly drops the newest record (a rollback). The chain
    // alone still looks fine; the remembered head doesn't.
    final py = await Process.run('python', [
      '-c',
      'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); '
          'c.execute("delete from log where account_id=? and counter=3",(sys.argv[2],)); c.commit()',
      '${tmp.path}/sync.db',
      id.account,
    ]);
    expect(py.exitCode, 0, reason: '${py.stderr}');
    expect(await (await engineFor(id, direct)).liveFiles(), hasLength(2), reason: 'a client without memory is fooled');
    await expectLater((await engineFor(id, direct, journal: journal)).liveFiles(), throwsA(isA<IntegrityException>()));
  });

  test('log records are padded: their size does not give away what they hold', () async {
    final keys = await SyncKeys.derive(randomBytes(32));
    final sealer = LogSealer(keys);
    final small = await sealer.next('dev', ChainState(), [const LogOp.del(file: 'a', version: 'b')]);
    // A new file, an edit (with its parent), and deletions of three versions.
    final put = await sealer.next('dev', ChainState(), [LogOp.put(file: 'f' * 36, version: 'v' * 32, manifestId: 'm' * 64)]);
    final edit = await sealer.next('dev', ChainState(),
        [LogOp.put(file: 'f' * 36, version: 'v' * 32, manifestId: 'm' * 64, parent: 'p' * 32)]);
    final dels = await sealer.next('dev', ChainState(), [
      for (var i = 0; i < 3; i++) LogOp.del(file: 'f' * 36, version: '$i' * 32),
    ]);
    expect({small.$2.length, put.$2.length, edit.$2.length, dels.$2.length}, hasLength(1),
        reason: 'all in the smallest bucket');
    final opened = await sealer.open('dev', 1, small.$2);
    expect(opened.ops.single.type, 'del');
  });

  test('devices: list, revoke a lost one, find the account from the recovery code, close it', () async {
    final (id, rs) = await newAccount();
    final api = SyncApi(direct);
    expect(await findAccounts(api, rs), [id.account]);
    final id2 = await recoverAccess(api, id.account, rs);
    final a = SyncApi(direct);
    await useIdentity(a, id);
    final listed = await a.devices();
    expect(listed.map((d) => d.id).toSet(), {id.device, id2.device});
    await revokeDevices(api, id.account, rs, [id2.device]);
    final after = {for (final d in await a.devices()) d.id: d.revoked};
    expect(after[id.device], isNull);
    expect(after[id2.device], isNotNull);
    await closeAccount(api, id.account, rs);
    expect(await findAccounts(api, rs), isEmpty);
    await expectLater(a.devices(), throwsA(isA<ApiException>()));
    api.close();
    a.close();
  });

  test('version history: current, replaced and deleted versions, oldest first; old ones still restore', () async {
    final (id, _) = await newAccount();
    final engine = await engineFor(id, direct);
    final v1 = Uint8List.fromList(utf8.encode('draft one ' * 100));
    final v2 = Uint8List.fromList(utf8.encode('draft two ' * 100));
    await engine.backupSource(MemorySyncSource(v1), fileId: 'n', meta: {'title': 'n', 'v': 1});
    await engine.backupSource(MemorySyncSource(v2), fileId: 'n', meta: {'title': 'n', 'v': 2});
    await engine.backupSource(MemorySyncSource(noise(5000, 2)), fileId: 'x', meta: {'title': 'x'});
    await engine.deleteFile('x', (await engine.history())['x']!.single.version);

    final h = await engine.history();
    expect(h.keys.toSet(), {'n', 'x'});
    expect([for (final v in h['n']!) v.retired == null], [false, true]);
    expect(h['n']!.first.deleted, isFalse);
    expect(h['x']!.single.deleted, isTrue);
    final old = await engine.manifestOf(h['n']!.first.manifestId);
    expect(old.meta['v'], 1);
    expect(await engine.contentOf(old).expand((p) => p).toList(), v1);
  });

  test('pruning frees what only old versions used, keeps what is current or shared, and needs the recovery key', () async {
    final (id, rs) = await newAccount();
    final engine = await engineFor(id, direct);
    final shared = noise(300 * 1024, 21);
    final a1 = Uint8List.fromList([...shared, ...noise(200 * 1024, 22)]);
    final a2 = Uint8List.fromList([...shared, ...noise(200 * 1024, 23)]);
    await engine.backupSource(MemorySyncSource(a1), fileId: 'a', meta: {'title': 'a', 'v': 1});
    await engine.backupSource(MemorySyncSource(a2), fileId: 'a', meta: {'title': 'a', 'v': 2});
    await engine.backupSource(MemorySyncSource(noise(400 * 1024, 24)), fileId: 'g', meta: {'title': 'g'});
    await engine.deleteFile('g', (await engine.history())['g']!.single.version);
    final api = SyncApi(direct);
    await useIdentity(api, id);
    // A piece no log record mentions: an upload still under way elsewhere.
    final orphan = hex(randomBytes(32));
    await api.putPiece(orphan, noise(1000, 25));
    Future<int> count() async => (await api.listPieces()).pieces.length;
    final before = await count();
    final rk = await RecoveryKeys.fromSecret(rs);
    final slot = await recoverySlot(api, id.account, rk);

    // Within the retention period nothing goes, not even the orphan.
    final early = await engine.prune(retention: const Duration(days: 30), recovery: rk.signing, keyIndex: slot);
    print('[measure] prune, nothing old yet: $early');
    expect(early.piecesDeleted, 0);
    expect(await count(), before);

    // A month later. Append-only: without the recovery key the server refuses.
    final later = DateTime.now().add(const Duration(days: 31));
    await expectLater(engine.prune(retention: const Duration(days: 30), now: later), throwsA(isA<ApiException>()));
    final r = await engine.prune(retention: const Duration(days: 30), recovery: rk.signing, keyIndex: slot, now: later);
    print('[measure] prune a month later: $r');
    expect(r.versionsDropped, 2);
    expect(r.piecesDeleted, greaterThan(1));
    expect(await count(), before - r.piecesDeleted);
    expect(await api.missing([orphan]), [orphan]);
    final h = await engine.history();
    expect(await api.missing([h['a']!.first.manifestId, h['g']!.single.manifestId]), hasLength(2));
    // The current version still restores byte for byte: the pieces it
    // shares with the dropped one were kept.
    final out = await (await engineFor(id, direct)).restoreAll(Directory('${tmp.path}/pruned'));
    expect(out, hasLength(1));
    expect(await out.single.readAsBytes(), a2);
    // Nothing more to do the second time.
    expect((await engine.prune(retention: const Duration(days: 30), recovery: rk.signing, keyIndex: slot, now: later)).piecesDeleted, 0);
    api.close();
  });
}

/// Remembers every state the engine saved, so a test can roll the journal
/// back to what was on disk at a chosen moment (a simulated crash).
class _RecordingJournal extends MemoryJournalStore {
  final List<String> history = [];

  @override
  Future<void> save(Map<String, dynamic> journal) async {
    await super.save(journal);
    history.add(jsonEncode(journal));
  }
}

/// Fails its first read, like a run cut off right after planning.
class _FailOnce implements SyncSource {
  final Uint8List bytes;
  bool _failed = false;
  _FailOnce(this.bytes);
  @override
  Stream<Uint8List> openRead() => Stream.value(bytes);
  @override
  Future<Uint8List> readRange(int offset, int length) async {
    if (!_failed) {
      _failed = true;
      throw StateError('cut off mid-upload');
    }
    return Uint8List.sublistView(bytes, offset, offset + length);
  }
}
