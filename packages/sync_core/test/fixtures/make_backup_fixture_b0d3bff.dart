// Writes test/fixtures/backup_b0d3bff.json: a small backup (log, pieces,
// one phone's journal) made by the sync engine as it was at commit b0d3bff,
// the last code before Stage 4b changed how pieces are sealed (no more
// compression; bucket padding instead of Padme). The fixture test checks
// that such a backup still restores, that the phone carries on with it, and
// that pieces it sealed count as genuine when the new code meets them.
//
// Run from packages/sync_core, on a checkout of b0d3bff:
//   dart run test/fixtures/make_backup_fixture_b0d3bff.dart
// (it was run once, there; running it on later code would make a fixture of
// the later code, which is not the point).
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
  final srk = Uint8List.fromList(List.generate(32, (i) => 200 - i));
  final keys = await SyncKeys.derive(srk);
  final server = MemoryServer();
  final journalA = MemoryJournalStore();
  final a = await SyncEngine.create(api: MemoryApi(server, 'devA'), keys: keys, journal: journalA);
  a.partSize = SyncEngine.maxPart * 4; // whole pieces only

  // A note (text: compressed then), a document, a photo-sized file of
  // several pieces, and a file that is deleted again.
  final note = text('Meeting notes. Names, places, what was said. ' * 400);
  final doc = text('<?xml version="1.0"?><doc>${'<p>paragraph</p>' * 3000}</doc>');
  final photo = noise(400 * 1024, 11);
  final gone = noise(30 * 1024, 12);

  await a.backupSource(MemorySyncSource(note), fileId: 'note', meta: {'title': 'note.txt', 'mime': 'text/plain'});
  await a.backupSource(MemorySyncSource(doc), fileId: 'doc', meta: {'title': 'doc.xml', 'mime': 'application/xml'});
  await a.backupSource(MemorySyncSource(photo), fileId: 'photo', meta: {'title': 'photo.jpg', 'mime': 'image/jpeg'});
  await a.backupSource(MemorySyncSource(gone), fileId: 'gone', meta: {'title': 'gone.bin', 'mime': 'application/octet-stream'});
  final goneVersion = (await a.history())['gone']!.single.version;
  await a.deleteFile('gone', goneVersion);
  final live = await a.liveFiles();

  final out = {
    'made_by': 'sync_core at commit b0d3bff (test/fixtures/make_backup_fixture_b0d3bff.dart)',
    'srk': hex(srk),
    'server': server.toJson(),
    'journal_devA': journalA.data,
    'live': {for (final e in live) e.fileId: e.version},
    'content_sha256': {
      'note': hex(await sha256(note)),
      'doc': hex(await sha256(doc)),
      'photo': hex(await sha256(photo)),
    },
    'titles': {'note': 'note.txt', 'doc': 'doc.xml', 'photo': 'photo.jpg'},
    // To make the same content again in the test, without storing it twice.
    'recipe': {'note': 'Meeting notes. Names, places, what was said. x400', 'photo': 'noise(400 KiB, seed 11)'},
  };
  final f = File('test/fixtures/backup_b0d3bff.json');
  await f.writeAsString(const JsonEncoder.withIndent(' ').convert(out));
  stdout.writeln('wrote ${f.path}: ${server.log.length} records, ${server.pieces.length} pieces, '
      'live ${live.map((e) => e.fileId).toList()}');
}
