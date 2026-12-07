// Writes test/fixtures/backup_reader_key.json: a small backup whose log
// holds the sealed-mode record kind (a reader-key announcement, from the
// reader's own device) between ordinary records.
// test/old_engine_reads_reader_key_test.dart reads it, on this code and,
// through tool/old_engine_reads_new_log.sh, on an older engine, which must
// restore it and carry on.
//
// Run from packages/sync_core:
//   dart run test/fixtures/make_reader_key_fixture.dart
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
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
  final recovery = await Ed25519().newKeyPairFromSeed(List.generate(32, (i) => 7 + i));
  final readerKey = await ReaderKeyPair.fromPrivate(Uint8List.fromList(List.generate(32, (i) => 40 + i)));
  final r = await SyncEngine.create(api: MemoryApi(server, 'devR'), keys: keys, journal: MemoryJournalStore());
  final ann = await ReaderAnnouncement.make(
      key: recovery, account: '00112233445566778899aabbccddeeff', publicKey: readerKey.publicKey, now: DateTime.utc(2026, 12, 7));
  await r.publishReaderKey(ann);
  await a.backupSource(MemorySyncSource(photo), fileId: 'photo', meta: {'title': 'photo.jpg', 'mime': 'image/jpeg'});
  final out = {
    'made_by': 'sync_core on stage-6-sealed (test/fixtures/make_reader_key_fixture.dart)',
    'srk': hex(srk),
    'server': server.toJson(),
    'journal_devA': journal.data,
    'reader_announcement_devR': hex(ann.bytes),
    'content_sha256': {'note': hex(await sha256(note)), 'photo': hex(await sha256(photo))},
    'titles': {'note': 'note.txt', 'photo': 'photo.jpg'},
  };
  final f = File('test/fixtures/backup_reader_key.json');
  await f.writeAsString(const JsonEncoder.withIndent(' ').convert(out));
  stdout.writeln('wrote ${f.path}: ${server.log.length} records, ${server.pieces.length} pieces');
}
