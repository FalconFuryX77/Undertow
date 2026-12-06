// Writes test/fixtures/backup_receipt_key.json: a small backup whose log
// holds the Stage 4d record kind (a device's erase-receipt public key)
// between ordinary records. test/old_engine_reads_receipt_key_test.dart
// reads it, on this code and, through tool/old_engine_reads_new_log.sh, on
// the engine of stage-4c-release, which must restore it and carry on.
//
// Run from packages/sync_core:
//   dart run test/fixtures/make_receipt_key_fixture.dart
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

Future<void> main() async {
  final srk = Uint8List.fromList(List.generate(32, (i) => 90 + i));
  final keys = await SyncKeys.derive(srk);
  final server = MemoryServer();
  final journal = MemoryJournalStore();
  final a = await SyncEngine.create(api: MemoryApi(server, 'devA'), keys: keys, journal: journal);
  final note = Uint8List.fromList(utf8.encode('before the key. ' * 200));
  final photo = noise(200 * 1024, 31);
  await a.backupSource(MemorySyncSource(note), fileId: 'note', meta: {'title': 'note.txt', 'mime': 'text/plain'});
  final (_, pub) = await ReceiptKey.generate();
  await a.publishReceiptKey(pub);
  await a.backupSource(MemorySyncSource(photo), fileId: 'photo', meta: {'title': 'photo.jpg', 'mime': 'image/jpeg'});
  final out = {
    'made_by': 'sync_core on stage-4d-remote (test/fixtures/make_receipt_key_fixture.dart)',
    'srk': hex(srk),
    'server': server.toJson(),
    'journal_devA': journal.data,
    'receipt_key_devA': hex(pub),
    'content_sha256': {'note': hex(await sha256(note)), 'photo': hex(await sha256(photo))},
    'titles': {'note': 'note.txt', 'photo': 'photo.jpg'},
  };
  final f = File('test/fixtures/backup_receipt_key.json');
  await f.writeAsString(const JsonEncoder.withIndent(' ').convert(out));
  stdout.writeln('wrote ${f.path}: ${server.log.length} records, ${server.pieces.length} pieces');
}
