// Writes test/fixtures/backup_75cca00.json: a small backup (log, pieces,
// one phone's journal) made by the sync engine as it was at commit 75cca00,
// before Stage 4a changed how the log is read. The fixture test checks that
// such a backup still restores, and that the phone can carry on with it.
//
// Run from packages/sync_core:  dart run test/fixtures/make_backup_fixture.dart
// (it was run once, at 75cca00; running it again on later code would make a
// fixture of the later code, which is not the point).
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sync_core/src/crypto.dart' show sha256;
import 'package:sync_core/sync_core.dart';

import '../support/memory_server.dart';

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

Uint8List text(String s) => Uint8List.fromList(utf8.encode(s));

Future<void> main() async {
  final srk = Uint8List.fromList(List.generate(32, (i) => i + 1));
  final keys = await SyncKeys.derive(srk);
  final server = MemoryServer();
  final journalA = MemoryJournalStore();
  final a = await SyncEngine.create(api: MemoryApi(server, 'devA'), keys: keys, journal: journalA);
  final b = await SyncEngine.create(api: MemoryApi(server, 'devB'), keys: keys, journal: MemoryJournalStore());
  b.piecesPerPart = 1;
  a.partSize = b.partSize = SyncEngine.maxPart * 4; // whole pieces only

  final f1v1 = text('first draft of the plan ' * 100);
  final f1v2 = text('second draft of the plan ' * 100);
  final f2 = noise(70 * 1024, 2);
  final f3v1 = text('tiny');
  final f3v2 = text('tiny, edited');
  final g1 = noise(200 * 1024, 7);

  await a.backupSource(MemorySyncSource(f1v1), fileId: 'f1', meta: {'title': 'f1.txt', 'mime': 'text/plain', 'v': 1});
  await a.backupSource(MemorySyncSource(f2), fileId: 'f2', meta: {'title': 'f2.bin', 'mime': 'application/octet-stream'});
  await a.backupSource(MemorySyncSource(f3v1), fileId: 'f3', meta: {'title': 'f3.txt', 'mime': 'text/plain', 'v': 1});
  await a.backupSource(MemorySyncSource(f1v2), fileId: 'f1', meta: {'title': 'f1.txt', 'mime': 'text/plain', 'v': 2});
  final f2version = (await a.history())['f2']!.single.version;
  await a.deleteFile('f2', f2version);
  await b.backupSource(MemorySyncSource(g1), fileId: 'g1', meta: {'title': 'g1.bin', 'mime': 'application/octet-stream'});
  await a.backupSource(MemorySyncSource(f3v2), fileId: 'f3', meta: {'title': 'f3.txt', 'mime': 'text/plain', 'v': 2});
  // Phone A reads the whole log once more, as it does before a restore, so
  // its journal remembers phone B's chain too.
  final live = await a.liveFiles();

  final out = {
    'made_by': 'sync_core at commit 75cca00 (test/fixtures/make_backup_fixture.dart)',
    'srk': hex(srk),
    'server': server.toJson(),
    'journal_devA': journalA.data,
    'live': {
      for (final e in live) e.fileId: e.version,
    },
    'content_sha256': {
      'f1': hex(await sha256(f1v2)),
      'f3': hex(await sha256(f3v2)),
      'g1': hex(await sha256(g1)),
    },
    'titles': {'f1': 'f1.txt', 'f3': 'f3.txt', 'g1': 'g1.bin'},
  };
  final f = File('test/fixtures/backup_75cca00.json');
  await f.writeAsString(const JsonEncoder.withIndent(' ').convert(out));
  stdout.writeln('wrote ${f.path}: ${server.log.length} records, ${server.pieces.length} pieces, '
      'live ${live.map((e) => e.fileId).toList()}');
}
