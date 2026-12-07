// Backups written by the sync engine at commit 75cca00 (before Stage 4a)
// and at b0d3bff (before Stage 4b changed how pieces are sealed) must still
// restore, and the phone that wrote each must be able to carry on. Each
// fixture holds the server's log and pieces and that phone's journal; see
// test/fixtures/make_backup_fixture*.dart.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sync_core/src/crypto.dart' show sha256;
import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';

import 'support/memory_server.dart';

void main() {
  late Map<String, dynamic> fx;
  late SyncKeys keys;

  setUpAll(() async {
    fx = jsonDecode(await File('test/fixtures/backup_75cca00.json').readAsString()) as Map<String, dynamic>;
    keys = await SyncKeys.derive(unhex(fx['srk'] as String));
  });

  MemoryServer serverCopy() => MemoryServer.fromJson(Map<String, dynamic>.from(fx['server'] as Map));

  Future<void> expectRestores(SyncEngine engine, Directory out) async {
    final files = await engine.restoreAll(out);
    final titles = Map<String, String>.from(fx['titles'] as Map);
    final sums = Map<String, String>.from(fx['content_sha256'] as Map);
    expect(files.map((f) => f.uri.pathSegments.last).toSet(), titles.values.toSet());
    for (final id in titles.keys) {
      final f = files.firstWhere((f) => f.uri.pathSegments.last == titles[id]);
      expect(hex(await sha256(await f.readAsBytes())), sums[id], reason: id);
    }
  }

  test('a backup made by the code of 75cca00 restores on a new phone', () async {
    final tmp = await Directory.systemTemp.createTemp('fixture');
    try {
      final engine = await SyncEngine.create(api: MemoryApi(serverCopy(), 'devNew'), keys: keys, journal: MemoryJournalStore());
      final live = await engine.liveFiles();
      expect({for (final e in live) e.fileId: e.version}, Map<String, String>.from(fx['live'] as Map));
      await expectRestores(engine, Directory('${tmp.path}/new'));
      final h = await engine.history();
      expect(h['f2']!.single.deleted, isTrue);
      expect(h['f1'], hasLength(2));
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('the phone that made it carries on with its old journal', () async {
    final tmp = await Directory.systemTemp.createTemp('fixture');
    try {
      final server = serverCopy();
      final journal = MemoryJournalStore()..data = Map<String, dynamic>.from(fx['journal_devA'] as Map);
      final a = await SyncEngine.create(api: MemoryApi(server, 'devA'), keys: keys, journal: journal);
      expect((await a.liveFiles()).map((e) => e.fileId).toSet(), {'f1', 'f3', 'g1'});
      await a.backupSource(MemorySyncSource(Uint8List.fromList(utf8.encode('after the upgrade'))),
          fileId: 'h1', meta: {'title': 'h1.txt', 'mime': 'text/plain'});
      // An edit of a file it backed up before the upgrade replaces it.
      await a.backupSource(MemorySyncSource(Uint8List.fromList(utf8.encode('tiny, edited again'))),
          fileId: 'f3', meta: {'title': 'f3.txt', 'mime': 'text/plain', 'v': 3});
      final fresh = await SyncEngine.create(api: MemoryApi(server, 'devNew'), keys: keys, journal: MemoryJournalStore());
      final out = await fresh.restoreAll(Directory('${tmp.path}/after'));
      final byName = {for (final f in out) f.uri.pathSegments.last: await f.readAsString(encoding: latin1)};
      expect(byName.keys.toSet(), {'f1.txt', 'f3.txt', 'g1.bin', 'h1.txt'});
      expect(byName['f3.txt'], 'tiny, edited again');
      expect(byName['h1.txt'], 'after the upgrade');
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  group('a backup made at b0d3bff (compressed, Padme-padded pieces)', () {
    late Map<String, dynamic> fx4a;
    late SyncKeys keys4a;
    setUpAll(() async {
      fx4a = jsonDecode(await File('test/fixtures/backup_b0d3bff.json').readAsString()) as Map<String, dynamic>;
      keys4a = await SyncKeys.derive(unhex(fx4a['srk'] as String));
    });
    MemoryServer copy() => MemoryServer.fromJson(Map<String, dynamic>.from(fx4a['server'] as Map));
    Uint8List note() => Uint8List.fromList(utf8.encode('Meeting notes. Names, places, what was said. ' * 400));
    Uint8List photo() {
      final r = Random(11);
      return Uint8List.fromList(List.generate(400 * 1024, (_) => r.nextInt(256)));
    }

    test('restores on a new phone with the new code', () async {
      final tmp = await Directory.systemTemp.createTemp('fixture4a');
      try {
        final engine = await SyncEngine.create(api: MemoryApi(copy(), 'devNew'), keys: keys4a, journal: MemoryJournalStore());
        final files = await engine.restoreAll(Directory('${tmp.path}/new'));
        final titles = Map<String, String>.from(fx4a['titles'] as Map);
        final sums = Map<String, String>.from(fx4a['content_sha256'] as Map);
        expect(files.map((f) => f.uri.pathSegments.last).toSet(), titles.values.toSet());
        for (final id in titles.keys) {
          final f = files.firstWhere((f) => f.uri.pathSegments.last == titles[id]);
          expect(hex(await sha256(await f.readAsBytes())), sums[id], reason: id);
        }
        expect((await engine.history())['gone']!.single.deleted, isTrue);
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('the phone carries on: old pieces dedupe, count as genuine, and are not downloaded', () async {
      final tmp = await Directory.systemTemp.createTemp('fixture4a');
      try {
        final server = copy();
        final before = Map<String, Uint8List>.of(server.pieces);
        final journal = MemoryJournalStore()..data = Map<String, dynamic>.from(fx4a['journal_devA'] as Map);
        final api = _CountingApi(server, 'devA');
        final a = await SyncEngine.create(api: api, keys: keys4a, journal: journal);
        a.partSize = SyncEngine.maxPart * 4;
        // The same content as items already backed up, under new names:
        // every piece is already on the server, sealed the old way (the note
        // compressed, the photo not).
        await a.backupSource(MemorySyncSource(photo()), fileId: 'photo-copy', meta: {'title': 'photo copy.jpg', 'mime': 'image/jpeg'});
        await a.backupSource(MemorySyncSource(note()), fileId: 'note-copy', meta: {'title': 'note copy.txt', 'mime': 'text/plain'});
        expect(api.downloads, 0, reason: 'recognised from their digests, not fetched');
        expect(a.junkPieces, isEmpty);
        expect(a.legacyPieces, 3, reason: 'two photo pieces and the note');
        for (final e in before.entries) {
          expect(server.pieces[e.key], e.value, reason: 'an old piece is kept as it was, never sent again');
        }
        // And something new, sealed the new way.
        await a.backupSource(MemorySyncSource(Uint8List.fromList(utf8.encode('after Stage 4b'))),
            fileId: 'new', meta: {'title': 'new.txt', 'mime': 'text/plain'});
        final fresh = await SyncEngine.create(api: MemoryApi(server, 'devNew'), keys: keys4a, journal: MemoryJournalStore());
        final out = await fresh.restoreAll(Directory('${tmp.path}/after'));
        final byName = {for (final f in out) f.uri.pathSegments.last: await f.readAsBytes()};
        expect(byName.keys.toSet(), {'note.txt', 'doc.xml', 'photo.jpg', 'photo copy.jpg', 'note copy.txt', 'new.txt'});
        expect(byName['photo copy.jpg'], photo());
        expect(utf8.decode(byName['new.txt']!), 'after Stage 4b');
        // The new piece is padded to its bucket (4 KiB), not compressed.
        final newIds = server.pieces.keys.where((k) => !before.containsKey(k));
        expect(newIds.map((k) => server.pieces[k]!.length).toSet(), {5 + 4096 + 28});
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('an old piece that does not open is still junk', () async {
      final server = copy();
      final journal = MemoryJournalStore()..data = Map<String, dynamic>.from(fx4a['journal_devA'] as Map);
      final a = await SyncEngine.create(api: MemoryApi(server, 'devA'), keys: keys4a, journal: journal);
      a.partSize = SyncEngine.maxPart * 4;
      // Junk under the note's name, as an upload login could have put there.
      final noteId = await PieceCodec(keys4a).idFor(note());
      expect(server.pieces, contains(noteId));
      server.pieces[noteId] = Uint8List.fromList(List.filled(220, 7));
      await a.backupSource(MemorySyncSource(note()), fileId: 'note-copy', meta: {'title': 'n.txt', 'mime': 'text/plain'});
      expect(a.junkPieces, [noteId]);
      expect(await PieceCodec(keys4a).open(noteId, server.pieces[noteId]!), note());
    });
  });
}

class _CountingApi extends MemoryApi {
  _CountingApi(super.server, super.device);
  int downloads = 0;
  @override
  Future<Uint8List> getPiece(String id, {int from = 0, String? aside}) {
    downloads++;
    return super.getPiece(id, from: from, aside: aside);
  }
}
