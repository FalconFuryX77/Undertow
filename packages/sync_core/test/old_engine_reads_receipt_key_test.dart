// A backup whose log holds the Stage 4d record kind (an erase-receipt
// public key) restores, and its phone carries on. Run here on this code;
// tool/old_engine_reads_new_log.sh runs this same file on the engine of
// stage-4c-release, which does not know the record kind.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sync_core/src/crypto.dart' show sha256;
import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';

import 'support/memory_server.dart';

void main() {
  test('a log with an erase-receipt key restores, and its phone carries on', () async {
    final fx = jsonDecode(await File('test/fixtures/backup_receipt_key.json').readAsString()) as Map<String, dynamic>;
    final keys = await SyncKeys.derive(unhex(fx['srk'] as String));
    final server = MemoryServer.fromJson(Map<String, dynamic>.from(fx['server'] as Map));
    final tmp = await Directory.systemTemp.createTemp('rk_fixture');
    try {
      final b = await SyncEngine.create(api: MemoryApi(server, 'devB'), keys: keys, journal: MemoryJournalStore());
      final files = await b.restoreAll(tmp);
      final titles = Map<String, String>.from(fx['titles'] as Map);
      final sums = Map<String, String>.from(fx['content_sha256'] as Map);
      expect(files.map((f) => f.uri.pathSegments.last).toSet(), titles.values.toSet());
      for (final id in titles.keys) {
        final f = files.firstWhere((f) => f.uri.pathSegments.last == titles[id]);
        expect(hex(await sha256(await f.readAsBytes())), sums[id], reason: id);
      }
      // The phone that wrote it carries on: one more file, then a restore
      // elsewhere has all three.
      final j = MemoryJournalStore()..data.addAll(Map<String, dynamic>.from(fx['journal_devA'] as Map));
      final a = await SyncEngine.create(api: MemoryApi(server, 'devA'), keys: keys, journal: j);
      await a.backupSource(MemorySyncSource(Uint8List.fromList(utf8.encode('after the key'))), fileId: 'after', meta: {'title': 'after.txt'});
      final c = await SyncEngine.create(api: MemoryApi(server, 'devC'), keys: keys, journal: MemoryJournalStore());
      expect((await c.liveFiles()).map((f) => f.fileId).toSet(), {'note', 'photo', 'after'});
    } finally {
      await tmp.delete(recursive: true);
    }
  });
}
