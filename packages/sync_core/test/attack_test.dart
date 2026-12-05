// The backup server is not trusted: it may drop, reorder, replay or
// pre-fill what it stores. Each test here plays such a server (in memory,
// see support/memory_server.dart) and checks the client is not fooled.
// Stage 4a: N1 (rollback of a phone's own history), N2 (order between
// phones), N10 (pieces pre-filled with junk).
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sync_core/src/crypto.dart' as c show seal, sha256;
import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';

import 'support/memory_server.dart';

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

Uint8List text(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  late SyncKeys keys;
  setUpAll(() async => keys = await SyncKeys.derive(Uint8List.fromList(List.generate(32, (i) => 100 + i))));

  Future<SyncEngine> phone(MemoryServer s, String device, {JournalStore? journal}) async {
    final e = await SyncEngine.create(api: MemoryApi(s, device), keys: keys, journal: journal ?? MemoryJournalStore());
    e.partSize = SyncEngine.maxPart * 4;
    return e;
  }

  Future<void> put(SyncEngine e, String file, String content, {int v = 1}) =>
      e.backupSource(MemorySyncSource(text(content)), fileId: file, meta: {'title': '$file.txt', 'mime': 'text/plain', 'v': v});

  group('N1: the server rolls back this phone\'s own history', () {
    test('the newest record is dropped: the next backup refuses, and the journal is left as it was', () async {
      final s = MemoryServer();
      final journal = MemoryJournalStore();
      final a = await phone(s, 'A', journal: journal);
      for (var i = 0; i < 3; i++) {
        await put(a, 't$i', 'item $i');
      }
      // The server forgets the third record. The phone's next record is
      // refused (its counter is one ahead of what the server now has).
      s.log.removeWhere((r) => r.device == 'A' && r.counter == 3);
      final before = jsonEncode([journal.data['heads'], journal.data['chain']]);
      await expectLater(put(a, 't3', 'item 3'), throwsA(isA<RollbackException>()));
      expect(jsonEncode([journal.data['heads'], journal.data['chain']]), before,
          reason: 'nothing about the confirmed position may be forgotten');
      expect(s.log.where((r) => r.device == 'A').length, 2, reason: 'nothing appended on top of the rollback');
      await expectLater(a.liveFiles(), throwsA(isA<IntegrityException>()));
    });

    test('a record before the newest one is swapped for junk: refused', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      for (var i = 0; i < 3; i++) {
        await put(a, 't$i', 'item $i');
      }
      expect(await a.liveFiles(), hasLength(3));
      // Junk keeps its place in the chain, and the record after junk is
      // taken without the link check (Stage 2 design for junk from a
      // stolen upload login). A record this phone saw must not be
      // replaceable that way.
      final i = s.log.indexWhere((r) => r.device == 'A' && r.counter == 2);
      s.log[i] = (seq: s.log[i].seq, device: 'A', counter: 2, record: noise(1100, 9));
      await expectLater(a.liveFiles(), throwsA(isA<RollbackException>()));
      // A phone that never saw it can't tell (the limit without a trusted
      // third party), and is told a record could not be read.
      final fresh = await phone(s, 'C');
      expect(await fresh.liveFiles(), hasLength(2));
      expect(fresh.unreadableRecords, 1);
    });

    test('settling the locked queue does not excuse a rollback of what the server had confirmed', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      await put(a, 't0', 'item 0');
      await put(a, 't1', 'item 1');
      s.log.removeWhere((r) => r.device == 'A' && r.counter == 2);
      await expectLater(a.syncOwnChain(), throwsA(isA<RollbackException>()));
    });

    test('records only queued (never confirmed) may be missing at settling; confirmed ones may not', () async {
      final s = MemoryServer();
      final journal = MemoryJournalStore();
      final a = await phone(s, 'A', journal: journal);
      await put(a, 't0', 'item 0');
      // Records 2 and 3 go into a queue that never delivers them.
      final q = await SyncEngine.create(api: _QueueOnly(s, 'A'), keys: keys, journal: journal);
      q.partSize = SyncEngine.maxPart * 4;
      await put(q, 't1', 'queued 1');
      await put(q, 't2', 'queued 2');
      expect((journal.data['chain'] as Map)['c'], 3);
      expect(((journal.data['heads'] as Map)['A'] as Map)['c'], 1, reason: 'queued is not confirmed');
      final arrived = await a.syncOwnChain();
      expect(arrived.puts, hasLength(1));
      expect((journal.data['chain'] as Map)['c'], 1, reason: 'the chain goes on from what the server has');
      await put(a, 't3', 'item 3');
      expect((await a.liveFiles()).map((e) => e.fileId).toSet(), {'t0', 't3'});
    });

    test('a journal kept before Stage 4a, with records still queued, settles as it did then (once)', () async {
      final s = MemoryServer();
      final journal = MemoryJournalStore();
      final a = await phone(s, 'A', journal: journal);
      await put(a, 't0', 'item 0');
      // As the old code left it: its own head counted a queued record, and
      // the job is marked queued.
      final j = journal.data;
      j.remove('hv');
      (j['heads'] as Map)['A'] = {'c': 2, 'h': 'ab' * 32};
      j['chain'] = {'c': 2, 'h': 'ab' * 32};
      ((j['jobs'] as Map)['t0'] as Map)['queued'] = true;
      final arrived = await a.syncOwnChain();
      expect(arrived.puts, hasLength(1));
      expect(journal.data['hv'], 2);
      // From now on a rollback is a rollback.
      s.log.clear();
      await expectLater(a.syncOwnChain(), throwsA(isA<RollbackException>()));
    });

    test('another phone\'s records this phone saw cannot be dropped either', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      final b = await phone(s, 'B');
      await put(b, 'b0', 'from b');
      await put(b, 'b1', 'from b again');
      await put(a, 'a0', 'from a');
      expect(await a.liveFiles(), hasLength(3));
      s.log.removeWhere((r) => r.device == 'B' && r.counter == 2);
      await expectLater(a.liveFiles(), throwsA(isA<IntegrityException>()));
    });
  });

  group('N2: order between phones is what the records say, not what the server says', () {
    Future<String> versionOf(SyncEngine e, String file) async =>
        (await e.liveFiles()).firstWhere((x) => x.fileId == file).version;

    void moveToFront(MemoryServer s, String device, int counter) {
      final r = s.log.firstWhere((r) => r.device == device && r.counter == counter);
      s.log
        ..remove(r)
        ..insert(0, r);
    }

    /// Lists the record last, and dates it after everything else: a server
    /// that lies about the order lies about its clock too.
    void moveToEnd(MemoryServer s, String device, int counter) {
      final r = s.log.firstWhere((r) => r.device == device && r.counter == counter);
      s.log
        ..remove(r)
        ..add(r);
      s.times[r.seq] = DateTime.now().toUtc().add(const Duration(hours: 1));
    }

    test('a deleted file does not come back when the server puts the deletion first', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      final b = await phone(s, 'B');
      await put(a, 'f', 'secret plan');
      final v = await versionOf(b, 'f');
      await b.deleteFile('f', v);
      expect(await b.liveFiles(), isEmpty);
      moveToFront(s, 'B', 1);
      final c = await phone(s, 'C');
      expect(await c.liveFiles(), isEmpty, reason: 'the deleted file came back');
    });

    test('an edit is not undone when the server puts it before the version it replaces', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      final b = await phone(s, 'B');
      await put(a, 'f', 'first');
      // B learns of the first version (as after a restore) and edits it.
      final v1 = await versionOf(b, 'f');
      final bj = await b.journal.load();
      bj['jobs'] = {
        'f': {'version': v1, 'parent': null, 'size': 5, 'mac': '', 'meta': {}, 'state': 'committed'},
      };
      await b.journal.save(bj);
      await put(b, 'f', 'second', v: 2);
      moveToFront(s, 'B', 1);
      final c = await phone(s, 'C');
      final out = await c.restoreAll(await Directory.systemTemp.createTemp('n2'));
      expect(await out.single.readAsString(), 'second');
      expect(c.conflictedFiles, 0, reason: 'an edit of a version is not a conflict with it');
    });

    test('an edit replaces what it names even when the editing phone\'s clock is behind', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      await put(a, 'f', 'first');
      final v1 = await versionOf(a, 'f');
      // Phone B's clock is an hour behind: its edit says it was made before
      // the version it edits. What it names as its parent decides.
      final body = LogBody(
        device: 'B',
        counter: 1,
        prevHash: '',
        time: DateTime.now().subtract(const Duration(hours: 1)),
        ops: [LogOp.put(file: 'f', version: 'v2', manifestId: 'm' * 64, parent: v1)],
      );
      s.append('B', 1, await c.seal(keys.log, body.encode(), utf8.encode('log:B:1')));
      final reader = await phone(s, 'C');
      expect(await versionOf(reader, 'f'), 'v2');
      expect(reader.conflictedFiles, 0);
    });

    test('a true concurrent edit on two phones: the same winner whatever the order, the other kept', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      final b = await phone(s, 'B');
      await put(a, 'f', 'base');
      final v1 = await versionOf(b, 'f');
      final bj = await b.journal.load();
      bj['jobs'] = {
        'f': {'version': v1, 'parent': null, 'size': 4, 'mac': '', 'meta': {}, 'state': 'committed'},
      };
      await b.journal.save(bj);
      await put(b, 'f', 'edited on B', v: 2);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await put(a, 'f', 'edited on A, later', v: 2);
      final winners = <String>{};
      // The server's order is A1 B1 A2; then A1 A2 B1.
      for (final order in [false, true]) {
        if (order) moveToEnd(s, 'B', 1);
        final c = await phone(s, 'C$order');
        winners.add(await versionOf(c, 'f'));
        expect(c.conflictedFiles, 1);
        final h = (await c.history())['f']!;
        expect(h, hasLength(3), reason: 'both edits stay in the history');
        expect(h.where((v) => v.conflict), hasLength(1));
        expect(h.where((v) => v.retired == null), hasLength(2), reason: 'neither edit is retired');
      }
      expect(winners, hasLength(1), reason: 'the server chose the winner by its order');
      final d = await phone(s, 'D');
      final out = await d.restoreAll(await Directory.systemTemp.createTemp('n2c'));
      expect(await out.single.readAsString(), 'edited on A, later', reason: 'the later edit, by the sealed time');
    });

    test('a delete and an edit made at the same time on two phones: the edit wins, in either order', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      final b = await phone(s, 'B');
      await put(a, 'f', 'base');
      final v1 = await versionOf(b, 'f');
      await b.deleteFile('f', v1);
      await put(a, 'f', 'edited', v: 2);
      for (final first in ['A', 'B']) {
        // B's deletion last, then first.
        first == 'A' ? moveToEnd(s, 'B', 1) : moveToFront(s, 'B', 1);
        final c = await phone(s, 'C$first');
        expect((await c.liveFiles()).map((e) => e.fileId), ['f'], reason: 'order: $first first');
      }
    });
  });

  group('N10: pieces pre-filled with junk', () {
    test('junk under a piece name before the phone uploads: caught, sent again, and the file restores', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      final data = noise(200 * 1024, 5);
      // Someone who saw the piece names (the locked queue's files) puts
      // junk under them first, with the upload-only login.
      final codec = PieceCodec(keys);
      final plan = a.chunker.chunkBytes(data);
      for (final r in plan) {
        s.pieces[await codec.idFor(Uint8List.sublistView(data, r.offset, r.end))] = noise(r.length + 64, r.offset);
      }
      await a.backupSource(MemorySyncSource(data), fileId: 'v', meta: {'title': 'v.bin'});
      final fresh = await phone(s, 'C');
      final out = await fresh.restoreAll(await Directory.systemTemp.createTemp('n10'));
      expect(await out.single.readAsBytes(), data);
      expect(a.junkPieces, hasLength(plan.length), reason: 'every piece was junk, and each was raised');
    });

    test('the junk is counted, and what was there is set aside, not deleted', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      final data = text('a note that someone wants to spoil ' * 50);
      final id = await PieceCodec(keys).idFor(data);
      final junk = noise(900, 3);
      s.pieces[id] = junk;
      await a.backupSource(MemorySyncSource(data), fileId: 'n', meta: {'title': 'n.txt', 'mime': 'application/octet-stream'});
      expect(a.junkPieces, [id]);
      expect(s.asides[id]!.values.single, junk);
      // A second backup of the same content finds nothing wrong.
      final b = await phone(s, 'B');
      await b.backupSource(MemorySyncSource(data), fileId: 'n2', meta: {'title': 'n2.txt', 'mime': 'application/octet-stream'});
      expect(b.junkPieces, isEmpty);
    });

    test('a server that will not replace the junk: the file is not marked backed up', () async {
      final s = MemoryServer()..replaceable = {};
      final journal = MemoryJournalStore();
      final a = await phone(s, 'A', journal: journal);
      final data = text('evidence ' * 100);
      s.pieces[await PieceCodec(keys).idFor(data)] = noise(900, 4);
      await expectLater(
        a.backupSource(MemorySyncSource(data), fileId: 'e', meta: {'title': 'e.txt', 'mime': 'application/octet-stream'}),
        throwsA(isA<UntrustedPieceException>()),
      );
      expect(((journal.data['jobs'] as Map)['e'] as Map)['state'], isNot('committed'));
      expect(s.log, isEmpty);
    });

    test('a server that does not report digests: present pieces are opened to check them', () async {
      final s = MemoryServer()..reportsDigests = false;
      final a = await phone(s, 'A');
      final data = text('checked the slow way ' * 40);
      s.pieces[await PieceCodec(keys).idFor(data)] = noise(900, 5);
      await expectLater(
        a.backupSource(MemorySyncSource(data), fileId: 'x', meta: {'title': 'x.txt', 'mime': 'application/octet-stream'}),
        throwsA(isA<UntrustedPieceException>()),
      );
      expect(a.junkPieces, hasLength(1));
    });

    test('a genuine piece replaced by junk later is still restored from what was set aside', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      final data = noise(100 * 1024, 6);
      await a.backupSource(MemorySyncSource(data), fileId: 'g', meta: {'title': 'g.bin'});
      // Someone with a full login (a phone in the wrong hands) replaces a
      // piece with junk; the server keeps the original aside.
      final id = s.pieces.keys.firstWhere((k) => s.pieces[k]!.length > 50 * 1024);
      final api = MemoryApi(s, 'X');
      await api.replacePiece(id, noise(s.pieces[id]!.length, 7), replacing: hex(await c.sha256(s.pieces[id]!)));
      final fresh = await phone(s, 'C');
      final out = await fresh.restoreAll(await Directory.systemTemp.createTemp('aside'));
      expect(await out.single.readAsBytes(), data);
    });
  });

  group('T7, N7: pruning and removing', () {
    /// A record from a phone whose clock says [time].
    Future<void> appendDated(MemoryServer s, String device, int counter, DateTime time, List<LogOp> ops) async {
      final body = LogBody(device: device, counter: counter, prevHash: '', time: time, ops: ops);
      s.append(device, counter, await c.seal(keys.log, body.encode(), utf8.encode('log:$device:$counter')));
    }

    test('a phone with its clock years back cannot make a deletion old enough to prune', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      await a.backupSource(MemorySyncSource(noise(90 * 1024, 8)), fileId: 'p', meta: {'title': 'p.bin'});
      final v = (await a.liveFiles()).single.version;
      await appendDated(s, 'B', 1, DateTime.utc(2001), [LogOp.del(file: 'p', version: v)]);
      final before = s.pieces.length;
      final r = await a.prune(retention: const Duration(days: 30));
      expect(r.versionsDropped, 0, reason: 'dated 2001 by the phone, today by the server');
      expect(s.pieces.length, before);
      final later = await a.prune(retention: const Duration(days: 30), now: DateTime.now().add(const Duration(days: 31)));
      expect(later.versionsDropped, 1);
      expect(s.pieces, isEmpty);
    });

    test('a version the server did not date is kept', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      await put(a, 'k', 'keep me');
      await a.deleteFile('k', (await a.history())['k']!.single.version);
      s.times.clear(); // an older server sends no dates
      final fresh = await phone(s, 'B');
      final r = await fresh.prune(retention: Duration.zero, now: DateTime.now().add(const Duration(days: 400)));
      expect(r.versionsDropped, 0);
    });

    test('remove now: a deleted file\'s pieces go at once, shared and current ones stay', () async {
      final s = MemoryServer();
      final a = await phone(s, 'A');
      final shared = noise(80 * 1024, 9);
      await a.backupSource(MemorySyncSource(Uint8List.fromList([...shared, ...noise(80 * 1024, 10)])),
          fileId: 'gone', meta: {'title': 'gone.bin'});
      await a.backupSource(MemorySyncSource(Uint8List.fromList([...shared, ...noise(80 * 1024, 11)])),
          fileId: 'stays', meta: {'title': 'stays.bin'});
      await expectLater(a.removeFile('gone'), throwsStateError, reason: 'still current');
      await a.deleteFile('gone', (await a.history())['gone']!.single.version);
      final before = s.pieces.length;
      final r = await a.removeFile('gone');
      expect(r.versions, 1);
      expect(r.piecesDeleted, greaterThan(0));
      expect(s.pieces.length, before - r.piecesDeleted);
      expect(await a.api.missing([(await a.history())['gone']!.single.manifestId]), hasLength(1));
      final out = await (await phone(s, 'C')).restoreAll(await Directory.systemTemp.createTemp('rm'));
      expect(out.single.uri.pathSegments.last, 'stays.bin');
    });
  });
}

/// The locked queue as the engine sees it: appends go nowhere (never
/// delivered) and confirm nothing.
class _QueueOnly extends MemoryApi {
  _QueueOnly(super.server, super.device);
  @override
  bool get confirmsAppends => false;
  @override
  Future<int> appendLog(int counter, Uint8List record) async => 0;
}
