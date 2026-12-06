// Stage 4c: may the phone give up its copy of a file? Checked against the
// real server (python + uvicorn), playing a server that lies in each way
// the check must catch. Not skippable: the server must start.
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

/// A server older than Stage 4a: never says what it holds.
class _NoDigests extends SyncApi {
  _NoDigests(super.base);
  @override
  Future<({List<String> missing, Map<String, String>? digests})> check(List<String> ids) async =>
      (missing: (await super.check(ids)).missing, digests: null);
}

/// The locked queue's kind of API: nothing it reports can be checked.
class _QueueLike extends SyncApi {
  _QueueLike(super.base);
  @override
  bool get canCheckPieces => false;
  @override
  bool get confirmsAppends => false;
}

void main() {
  late Directory tmp;
  late Process server;
  late Uri direct;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('sync_release');
    final port = await freePort();
    server = await Process.start(
      'python',
      ['-m', 'uvicorn', 'app.main:create_app', '--factory', '--port', '$port', '--log-level', 'warning'],
      workingDirectory: serverDir,
      environment: {
        'SYNC_DB_URL': 'sqlite:///${tmp.path.replaceAll('\\', '/')}/sync.db',
        'SYNC_BLOB_DIR': '${tmp.path}/blobs',
        'SYNC_STAGING_DIR': '${tmp.path}/staging',
      },
    );
    server.stderr.transform(utf8.decoder).listen((l) => stderr.write('[server] $l'));
    direct = Uri.parse('http://127.0.0.1:$port');
    await waitHttp(direct.resolve('/health'));
  });

  tearDownAll(() async {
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

  Future<SyncEngine> engineFor(SyncIdentity id, {JournalStore? journal, SyncApi? api}) async {
    final a = api ?? SyncApi(direct, timeout: const Duration(seconds: 10));
    await useIdentity(a, id);
    return SyncEngine.create(
      api: a,
      keys: await id.keys(),
      journal: journal ?? MemoryJournalStore(),
      retry: const RetryPolicy(maxAttempts: 3, initialBackoff: Duration(milliseconds: 50), maxBackoff: Duration(milliseconds: 200)),
    );
  }

  /// Runs SQL on the server's database (the server misbehaving).
  Future<void> sql(String q, List<String> args) async {
    final r = await Process.run('python', [
      '-c',
      'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute(sys.argv[2], sys.argv[3:]); c.commit()',
      '${tmp.path}/sync.db',
      q,
      ...args,
    ]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
  }

  File blob(SyncIdentity id, String piece) => File('${tmp.path}/blobs/${id.account}/${piece.substring(0, 2)}/$piece');

  const meta = {'title': 'clip.mp4', 'mime': 'video/mp4'};

  /// A file backed up from a phone: its content, engine and journal.
  /// Piece boundaries depend on the account's own chunking key, new for
  /// every account, so how many pieces a file has varies from run to run.
  /// No piece is over 1 MiB (Chunker.maxSize): 3.5 MiB is always at least
  /// four pieces, and the tests use no index past 3.
  Future<(SyncIdentity, Uint8List, SyncEngine, MemoryJournalStore, List<String>)> backedUp(int seed,
      {int size = 3584 * 1024}) async {
    final (id, _) = await newAccount();
    final journal = MemoryJournalStore();
    final engine = await engineFor(id, journal: journal);
    final data = noise(size, seed);
    await engine.backupSource(MemorySyncSource(data), fileId: 'f', meta: meta);
    final m = await engine.manifestOf((await engine.liveFiles()).single.manifestId);
    expect(m.pieces.length, greaterThanOrEqualTo(4), reason: 'no piece is larger than 1 MiB');
    return (id, data, engine, journal, [for (final p in m.pieces) p.$1]);
  }

  Future<Uint8List> collect(Stream<Uint8List> s) async {
    final b = BytesBuilder(copy: false);
    await for (final p in s) {
      b.add(p);
    }
    return b.takeBytes();
  }

  test('all well: a proof that fetches the identical bytes, also by a fresh engine', () async {
    final (id, data, engine, _, pieces) = await backedUp(1);
    final r = await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta);
    expect(r.ok, isTrue, reason: '$r');
    final proof = r.proof!;
    expect(proof.size, data.length);
    final other = await engineFor(id);
    expect(await collect(other.fetchReleased(proof)), data);
    // A record that says other than the manifest it names is refused.
    await expectLater(collect(other.fetchReleased(ReleaseProof(proof.manifestId, proof.version, '00' * 32, proof.size))),
        throwsA(isA<IntegrityException>()));
  });

  test('changed content or metadata on the phone is not what was committed', () async {
    final (_, data, engine, _, _) = await backedUp(2);
    final other = Uint8List.fromList(data)..[100] ^= 1;
    expect((await engine.verifyForRelease('f', MemorySyncSource(other), meta: meta)).refusal,
        ReleaseRefusal.contentMismatch);
    expect((await engine.verifyForRelease('f', MemorySyncSource(data), meta: {...meta, 'title': 'x'})).refusal,
        ReleaseRefusal.notBackedUp);
  });

  test('only with the full login: not the queue, not an upload-only token', () async {
    final (id, data, engine, journal, _) = await backedUp(3);
    final queue = await engineFor(id, journal: journal, api: _QueueLike(direct));
    expect((await queue.verifyForRelease('f', MemorySyncSource(data), meta: meta)).refusal, ReleaseRefusal.notFullLogin);
    final t = await engine.api.uploadToken();
    final upload = await SyncEngine.create(
        api: SyncApi(direct)..useUploadToken(id.account, t.token), keys: await id.keys(), journal: journal);
    expect((await upload.verifyForRelease('f', MemorySyncSource(data), meta: meta)).refusal, ReleaseRefusal.notFullLogin);
  });

  test('an item only queued (or with queued pieces still to settle) is not backed up', () async {
    final (_, data, engine, journal, pieces) = await backedUp(4);
    ((journal.data['jobs'] as Map)['f'] as Map)['queued'] = true;
    expect((await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta)).refusal, ReleaseRefusal.notBackedUp);
    ((journal.data['jobs'] as Map)['f'] as Map).remove('queued');
    journal.data['qpieces'] = {
      'f': {pieces.first: 'ab'}
    };
    expect((await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta)).refusal, ReleaseRefusal.notBackedUp);
    journal.data.remove('qpieces');
    expect((await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta)).ok, isTrue);
  });

  test('a server that rolled back the history: refused as backup refuses it', () async {
    final (id, data, engine, _, _) = await backedUp(5);
    await engine.backupSource(MemorySyncSource(noise(1000, 55)), fileId: 'g', meta: meta);
    await sql('delete from log where account_id=? and seq=(select max(seq) from log where account_id=?)', [id.account, id.account]);
    await expectLater(engine.verifyForRelease('f', MemorySyncSource(data), meta: meta), throwsA(isA<RollbackException>()));
  });

  test('another phone replaced or deleted the version: not current', () async {
    final (id, phrase) = await newAccount();
    final engine = await engineFor(id);
    final data = noise(300 * 1024, 6);
    await engine.backupSource(MemorySyncSource(data), fileId: 'f', meta: meta);
    await engine.backupSource(MemorySyncSource(noise(2000, 61)), fileId: 'g', meta: meta);
    expect((await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta)).ok, isTrue);
    // A second phone of the account, restored from the recovery code.
    final api = SyncApi(direct);
    final other = await engineFor(await recoverAccess(api, id.account, phrase));
    final live = {for (final f in await other.liveFiles()) f.fileId: f.version};
    await other.deleteVersions('f', [live['f']!]);
    expect((await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta)).refusal, ReleaseRefusal.notCurrent);
  });

  test('a missing piece, and a missing manifest', () async {
    final (id, data, engine, _, pieces) = await backedUp(7);
    await sql('delete from pieces where account_id=? and id=?', [id.account, pieces[1]]);
    final r = await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta);
    expect((r.refusal, r.pieceId), (ReleaseRefusal.missing, pieces[1]));
    final manifestId = (await engine.liveFiles()).single.manifestId;
    await sql('delete from pieces where account_id=? and id=?', [id.account, manifestId]);
    expect((await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta)).refusal, ReleaseRefusal.missing);
  });

  test('a server that does not say what it holds (older than Stage 4a): refused', () async {
    final (id, data, _, journal, _) = await backedUp(8);
    final old = await engineFor(id, journal: journal, api: _NoDigests(direct));
    expect((await old.verifyForRelease('f', MemorySyncSource(data), meta: meta)).refusal, ReleaseRefusal.noDigests);
  });

  test('junk under a piece, with its digest: refused; replaced and counted if an upload login put it there', () async {
    final (id, data, engine, _, pieces) = await backedUp(9);
    final victim = pieces[2];
    final junk = noise(await blob(id, victim).length(), 99);
    await blob(id, victim).writeAsBytes(junk);
    final digest = hex(await sha256(junk));
    await sql('update pieces set sha256=? where account_id=? and id=?', [digest, id.account, victim]);
    // A piece a full login stored is final: as in backup, the file is not
    // trusted to be there.
    await expectLater(engine.verifyForRelease('f', MemorySyncSource(data), meta: meta),
        throwsA(isA<UntrustedPieceException>()));
    expect(engine.junkPieces, [victim]);
    // Stored by an upload-only login: replaced, counted, and this time no.
    await sql('update pieces set provisional=1 where account_id=? and id=?', [id.account, victim]);
    final again = await engineFor(id, journal: engine.journal);
    final r = await again.verifyForRelease('f', MemorySyncSource(data), meta: meta);
    expect((r.refusal, r.pieceId, r.serverMisbehaved), (ReleaseRefusal.digestMismatch, victim, true));
    expect(again.junkPieces, [victim]);
    // Next time all is well.
    expect((await again.verifyForRelease('f', MemorySyncSource(data), meta: meta)).ok, isTrue);
  });

  test('the right digest for bytes it no longer has: the spot check catches it when it draws that piece', () async {
    final (id, data, engine, _, pieces) = await backedUp(10);
    final victim = pieces[1];
    await blob(id, victim).writeAsBytes(noise(await blob(id, victim).length(), 98));
    // Drawn: caught.
    final r = await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta, pick: (_) => [1]);
    expect((r.refusal, r.pieceId, r.serverMisbehaved), (ReleaseRefusal.spotCheckFailed, victim, true));
    expect(engine.unservedPieces, [victim]);
    // Not drawn: the limit of a spot check, said plainly.
    expect((await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta, pick: (_) => [0, 2, 3])).ok, isTrue);
    // Gone altogether: caught too.
    await blob(id, victim).delete();
    expect((await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta, pick: (_) => [0, 1])).refusal,
        ReleaseRefusal.spotCheckFailed);
  });

  test('a metadata-only version keeps the pieces, sends none of them, and restores the same bytes', () async {
    final (id, data, engine, journal, pieces) = await backedUp(11);
    final firstVersion = ((journal.data['jobs'] as Map)['f'] as Map)['version'] as String;
    final renamed = {...meta, 'title': 'renamed.mp4'};
    final sentBefore = engine.api.bytesSent;
    final proof = await engine.commitMetaOnly('f', renamed);
    expect(engine.api.bytesSent - sentBefore, lessThan(16 * 1024), reason: 'a manifest and a record, no pieces');
    final job = (journal.data['jobs'] as Map)['f'] as Map;
    expect((job['state'], job['parent'], job.containsKey('metaOnly')), ('committed', firstVersion, false));
    final live = (await engine.liveFiles()).single;
    expect(live.version, job['version']);
    expect((proof.manifestId, proof.version, proof.size), (live.manifestId, live.version, data.length),
        reason: 'the proof of the version now current');
    final b = BytesBuilder(copy: false);
    await for (final part in engine.fetchReleased(proof)) {
      b.add(part);
    }
    expect(b.takeBytes(), data);
    final m = await engine.manifestOf(live.manifestId);
    expect([for (final p in m.pieces) p.$1], pieces);
    expect(m.meta['title'], 'renamed.mp4');
    // Restored from the account on a new phone: same bytes, new name.
    final other = await engineFor(id);
    final out = await other.restoreAll(Directory('${tmp.path}/meta'));
    expect(out.single.uri.pathSegments.last, 'renamed.mp4');
    expect(await out.single.readAsBytes(), data);
    // Still fine to release, under the new metadata.
    expect((await engine.verifyForRelease('f', MemorySyncSource(data), meta: renamed)).ok, isTrue);
    // Nothing to do when nothing changed: the same proof back.
    final same = await engine.commitMetaOnly('f', renamed);
    expect((same.manifestId, same.version), (proof.manifestId, proof.version));
    expect(((journal.data['jobs'] as Map)['f'] as Map)['version'], job['version']);
  });

  test('a metadata-only version needs the full login and the current version', () async {
    final (id, _, engine, journal, _) = await backedUp(12);
    final queue = await engineFor(id, journal: journal, api: _QueueLike(direct));
    await expectLater(queue.commitMetaOnly('f', {...meta, 'title': 'q'}), throwsA(isA<StateError>()));
    // A piece gone from the server: no new version pointing at it.
    final m = await engine.manifestOf((await engine.liveFiles()).single.manifestId);
    await sql('delete from pieces where account_id=? and id=?', [id.account, m.pieces.last.$1]);
    await expectLater(engine.commitMetaOnly('f', {...meta, 'title': 'y'}),
        throwsA(isA<MetaOnlyRefused>().having((e) => e.reason, 'reason', MetaOnlyRefusal.piecesMissing)));
    // The version moved on (deleted in the backup).
    final version = ((journal.data['jobs'] as Map)['f'] as Map)['version'] as String;
    await engine.deleteVersions('f', [version]);
    await expectLater(engine.commitMetaOnly('f', {...meta, 'title': 'z'}),
        throwsA(isA<MetaOnlyRefused>().having((e) => e.reason, 'reason', MetaOnlyRefusal.moved)));
    // Never committed from this phone: neither.
    await expectLater(engine.commitMetaOnly('nope', meta),
        throwsA(isA<MetaOnlyRefused>().having((e) => e.reason, 'reason', MetaOnlyRefusal.notCommitted)));
  });

  test('the proof to hold now: the same; the new one after a rename this phone made; none after another phone', () async {
    final (id, phrase) = await newAccount();
    final engine = await engineFor(id);
    final data = noise(1024 * 1024, 14);
    await engine.backupSource(MemorySyncSource(data), fileId: 'f', meta: meta);
    final held = (await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta)).proof!;
    expect(identical(await engine.currentReleaseProof('f', held), held), isTrue);
    // A rename whose result never reached the vault (the phone stopped).
    final renamed = await engine.commitMetaOnly('f', {...meta, 'title': 'r.mp4'});
    final now = (await engine.currentReleaseProof('f', held))!;
    expect((now.manifestId, now.version, now.mac, now.size), (renamed.manifestId, renamed.version, held.mac, held.size));
    // Another phone edits it: this phone no longer has its version.
    final other = await engineFor(await recoverAccess(SyncApi(direct), id.account, phrase));
    final live = (await other.liveFiles()).single;
    await other.deleteVersions('f', [live.version]);
    expect(await engine.currentReleaseProof('f', now), isNull);
  });

  test('the proof is not moved to a version of other content, even one this phone made', () async {
    final (id, _) = await newAccount();
    final journal = MemoryJournalStore();
    final engine = await engineFor(id, journal: journal);
    final data = noise(1024 * 1024, 15);
    await engine.backupSource(MemorySyncSource(data), fileId: 'f', meta: meta);
    final held = (await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta)).proof!;
    await engine.backupSource(MemorySyncSource(noise(1024 * 1024, 16)), fileId: 'f', meta: meta);
    expect(await engine.currentReleaseProof('f', held), isNull);
    // Also once the old manifest has been pruned, when only the MAC and
    // size can tell.
    await sql('delete from pieces where account_id=? and id=?', [id.account, held.manifestId]);
    expect(await engine.currentReleaseProof('f', held), isNull);
  });

  test('the spot check draws at least three distinct pieces, more up to about 1 MiB, at most eight', () {
    for (var seed = 0; seed < 50; seed++) {
      final r = Random(seed);
      expect(SyncEngine.spotCheck([100, 200], random: r)..sort(), [0, 1]);
      final small = SyncEngine.spotCheck(List.filled(40, 64 * 1024), random: r);
      expect(small.length, 8, reason: '8 x 64 KiB is under 1 MiB: capped at eight');
      expect(small.toSet().length, 8);
      final big = SyncEngine.spotCheck(List.filled(40, 1024 * 1024), random: r);
      expect(big.length, 3, reason: 'three pieces cover 1 MiB already');
      expect(big.every((i) => i >= 0 && i < 40), isTrue);
    }
  });

  test('fetching by the proof alone works with the history rolled back (an alarm standing)', () async {
    final (id, data, engine, _, _) = await backedUp(13);
    final proof = (await engine.verifyForRelease('f', MemorySyncSource(data), meta: meta)).proof!;
    await engine.backupSource(MemorySyncSource(noise(1000, 66)), fileId: 'g', meta: meta);
    await sql('delete from log where account_id=? and seq=(select max(seq) from log where account_id=?)', [id.account, id.account]);
    await expectLater(engine.liveFiles(), throwsA(isA<RollbackException>()));
    expect(await collect(engine.fetchReleased(proof)), data);
  });
}
