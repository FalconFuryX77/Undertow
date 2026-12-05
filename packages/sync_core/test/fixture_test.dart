// A backup written by the sync engine at commit 75cca00 (before Stage 4a)
// must still restore, and the phone that wrote it must be able to carry on.
// The fixture holds the server's log and pieces and that phone's journal;
// see test/fixtures/make_backup_fixture.dart.
import 'dart:convert';
import 'dart:io';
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
}
