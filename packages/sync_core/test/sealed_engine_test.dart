// Sealed mode in the engine (docs/SEALED_DESIGN.md), against the real
// server (python + uvicorn): the phone backs up sealed, can't read it back,
// and the reader can.
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:sync_core/src/crypto.dart' show open;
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
  late ReaderKeyPair reader;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('sync_sealed');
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
    reader = await ReaderKeyPair.generate();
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

  Future<SyncEngine> engineFor(SyncIdentity id, {JournalStore? journal, Uint8List? sealTo, List<ReaderKeyPair> readers = const []}) async {
    final a = SyncApi(direct, timeout: const Duration(seconds: 10));
    await useIdentity(a, id);
    return SyncEngine.create(
      api: a,
      keys: await id.keys(),
      journal: journal ?? MemoryJournalStore(),
      sealTo: sealTo,
      readers: readers,
      retry: const RetryPolicy(maxAttempts: 3, initialBackoff: Duration(milliseconds: 50), maxBackoff: Duration(milliseconds: 200)),
    );
  }

  /// The reader program: a device of its own, registered with the code.
  Future<SyncEngine> readerEngine(String account, Uint8List code) async {
    final api = SyncApi(direct);
    final id = await recoverAccess(api, account, code);
    api.close();
    return engineFor(id, readers: [reader]);
  }

  Future<Uint8List> collect(Stream<Uint8List> s) async {
    final b = BytesBuilder(copy: false);
    await for (final p in s) {
      b.add(p);
    }
    return b.takeBytes();
  }

  const meta = {'title': 'source interview.mp4', 'mime': 'video/mp4', 'tags': ['river']};

  test('sealed backup: the phone cannot read it back, the reader can, byte for byte', () async {
    final (id, code) = await newAccount();
    final phone = await engineFor(id, sealTo: reader.publicKey);
    final data = noise(2600 * 1024, 1);
    await phone.backupSource(MemorySyncSource(data), fileId: 'f', meta: meta);

    // The phone: the manifest it can read says nothing about the file.
    final live = (await phone.liveFiles()).single;
    final m = await phone.manifestOf(live.manifestId);
    expect(m.isSealed, isTrue);
    expect(m.meta, {'sealed': 1});
    expect(jsonEncode(m.meta).contains('interview'), isFalse);
    await expectLater(phone.metaOf(m), throwsA(isA<SealedException>()));
    await expectLater(collect(phone.contentOf(m)), throwsA(isA<SealedException>()));
    // Nor can any engine with this account's keys open a piece.
    final plain = await engineFor(id);
    final m2 = Manifest(file: m.file, version: m.version, meta: const {}, size: m.size, mac: m.mac, pieces: m.pieces);
    await expectLater(collect(plain.contentOf(m2)), throwsA(isA<IntegrityException>()));
    // Every piece is at most the largest size.
    for (final (_, len) in m.pieces) {
      expect(len, lessThanOrEqualTo(sealedMaxPiece));
    }

    // The reader: its own device, the recovery code, its private key.
    final r = await readerEngine(id.account, code);
    final rm = await r.manifestOf((await r.liveFiles()).single.manifestId);
    expect(await r.metaOf(rm), meta);
    expect(await collect(r.contentOf(rm)), data);
    final out = await Directory('${tmp.path}/out1').create();
    final files = await r.restoreAll(out);
    expect(files.single.uri.pathSegments.last, 'source interview.mp4');
    expect(await files.single.readAsBytes(), data);
  });

  test('a mixed archive (before and after sealed mode) reads in full on the reader', () async {
    final (id, code) = await newAccount();
    final before = await engineFor(id);
    final a = noise(300000, 2);
    await before.backupSource(MemorySyncSource(a), fileId: 'old', meta: {'title': 'old.bin'});
    final phone = await engineFor(id, sealTo: reader.publicKey);
    final b = noise(300000, 3);
    await phone.backupSource(MemorySyncSource(b), fileId: 'new', meta: {'title': 'new.bin'});
    final r = await readerEngine(id.account, code);
    final out = await Directory('${tmp.path}/out2').create();
    final files = await r.restoreAll(out);
    final byName = {for (final f in files) f.uri.pathSegments.last: await f.readAsBytes()};
    expect(byName['old.bin'], a);
    expect(byName['new.bin'], b);
  });

  test('the same content again is sent once (deterministic sealing): resume and dedup hold', () async {
    final (id, _) = await newAccount();
    final phone = await engineFor(id, sealTo: reader.publicKey);
    final data = noise(1500 * 1024, 4);
    await phone.backupSource(MemorySyncSource(data), fileId: 'a', meta: {'title': 'a'});
    final again = await engineFor(id, sealTo: reader.publicKey); // a fresh engine, as after a restart
    final rep = await again.backupSource(MemorySyncSource(data), fileId: 'b', meta: {'title': 'b'});
    expect(rep.piecesUploaded, 0);
    expect(again.junkPieces, isEmpty);
  });

  test('a readable piece already stored under a name the sealed backup uses is not relied on', () async {
    // Fails without the sealed branch in _verifyStored: the phone would open
    // the piece with its own keys, take it as genuine, and the file would
    // count as backed up while its content stayed readable by the phone.
    final (id, _) = await newAccount();
    final data = noise(200000, 5);
    final plainPhone = await engineFor(id);
    await plainPhone.backupSource(MemorySyncSource(data), fileId: 'x', meta: {'title': 'x'});
    final sealedPhone = await engineFor(id, sealTo: reader.publicKey);
    await expectLater(
      sealedPhone.backupSource(MemorySyncSource(data), fileId: 'y', meta: {'title': 'y'}),
      throwsA(isA<UntrustedPieceException>()),
    );
    expect(sealedPhone.junkPieces, isNotEmpty);
  });

  test('release check passes for a sealed file, and a metadata-only version stays sealed', () async {
    final (id, code) = await newAccount();
    final phone = await engineFor(id, sealTo: reader.publicKey);
    final data = noise(3584 * 1024, 6);
    await phone.backupSource(MemorySyncSource(data), fileId: 'f', meta: meta);
    final check = await phone.verifyForRelease('f', MemorySyncSource(data), meta: meta);
    expect(check.ok, isTrue, reason: '$check');
    final renamed = {...meta, 'title': 'renamed.mp4'};
    final proof = await phone.commitMetaOnly('f', renamed);
    expect(proof.size, data.length);
    final r = await readerEngine(id.account, code);
    final m = await r.manifestOf((await r.liveFiles()).single.manifestId);
    expect(m.isSealed, isTrue);
    expect(await r.metaOf(m), renamed);
    expect(await collect(r.contentOf(m)), data);
  });

  test('queue settling (checkStored): a readable piece where a sealed one should be is junk', () async {
    final (id, _) = await newAccount();
    final data = noise(150000, 7);
    final plainPhone = await engineFor(id);
    await plainPhone.backupSource(MemorySyncSource(data), fileId: 'x', meta: {'title': 'x'});
    final pid = (await plainPhone.manifestOf((await plainPhone.liveFiles()).single.manifestId)).pieces.first.$1;
    final sealedPhone = await engineFor(id, sealTo: reader.publicKey);
    final expected = {pid: 'not-what-the-server-holds'};
    final r = await sealedPhone.checkStored(expected);
    expect(r.junk, [pid]);
    final r2 = await plainPhone.checkStored(expected);
    expect(r2.junk, isEmpty, reason: 'a phone not sealing still takes it as genuine');
  });

  test('reader-key announcement: published by the reader, checked against the recovery key', () async {
    final (id, code) = await newAccount();
    final rk = await RecoveryKeys.fromSecret(code);
    final r = await readerEngine(id.account, code);
    final forged = await ReaderAnnouncement.make(key: await Ed25519().newKeyPair(), account: id.account, publicKey: (await ReaderKeyPair.generate()).publicKey);
    await r.publishReaderKey(forged);
    final phone = await engineFor(id);
    expect(await phone.currentReaderKey(recoveryPublicKey: rk.publicKey, account: id.account), isNull,
        reason: 'one not signed with the recovery key is ignored');
    final good = await ReaderAnnouncement.make(key: rk.signing, account: id.account, publicKey: reader.publicKey);
    await r.publishReaderKey(good);
    final cur = await phone.currentReaderKey(recoveryPublicKey: rk.publicKey, account: id.account);
    expect(cur!.announcement.publicKey, reader.publicKey);
    expect(cur.device, r.api.device);
    // Off, later.
    final off = await ReaderAnnouncement.make(key: rk.signing, account: id.account, now: DateTime.now().add(const Duration(seconds: 2)));
    await r.publishReaderKey(off);
    expect((await phone.currentReaderKey(recoveryPublicKey: rk.publicKey, account: id.account))!.announcement.on, isFalse);
    // The announcement doesn't disturb the log for anything else.
    expect(await phone.liveFiles(), isEmpty);
  });

  test('the manifest the phone can read holds no title: checked on the raw bytes', () async {
    final (id, _) = await newAccount();
    final keys = await id.keys();
    final phone = await engineFor(id, sealTo: reader.publicKey);
    await phone.backupSource(MemorySyncSource(noise(1000, 8)), fileId: 'f', meta: meta);
    final mid = (await phone.liveFiles()).single.manifestId;
    final raw = await phone.api.getPiece(mid);
    final inner = await open(keys.manifest, raw, utf8.encode('manifest:$mid'));
    expect(utf8.decode(inner, allowMalformed: true).contains('interview'), isFalse);
    expect(utf8.decode(inner, allowMalformed: true).contains('river'), isFalse);
  });
}
