// The app is killed while a restore from the backup runs: "Stop" in
// Android's list of active apps, a panic stop, the phone switched off by
// hand. Whatever moment that is, the vault opens afterwards with every file
// that had come back whole, and "Restore files from the backup" brings the
// rest. Here every write to the vault's file is noted while a restore runs;
// then the file is put together again as it was after each write, and in the
// middle of it, which are all the states a killed process can leave.
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';

import 'support/pins.dart';
import 'support/real_server.dart';

const pin = '48291357';

/// One write to the vault's file.
typedef Write = (int offset, Uint8List bytes);

/// Notes what is written to the vault's file from [record] on.
final class _Watch extends IOOverrides {
  List<Write>? writes;
  void record() => writes = [];

  @override
  File createFile(String path) {
    final f = super.createFile(path);
    return path.endsWith(VaultService.containerName) ? _WatchedFile(f, this) : f;
  }
}

class _WatchedFile implements File {
  final File f;
  final _Watch log;
  _WatchedFile(this.f, this.log);
  @override
  String get path => f.path;
  @override
  Directory get parent => f.parent;
  @override
  Future<bool> exists() => f.exists();
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _WatchedAccess(await f.open(mode: mode), log);
  @override
  dynamic noSuchMethod(Invocation i) => throw UnimplementedError('File.${i.memberName}');
}

class _WatchedAccess implements RandomAccessFile {
  final RandomAccessFile r;
  final _Watch log;
  _WatchedAccess(this.r, this.log);
  @override
  void setPositionSync(int position) => r.setPositionSync(position);
  @override
  Uint8List readSync(int count) => r.readSync(count);
  @override
  int readIntoSync(List<int> buffer, [int start = 0, int? end]) => r.readIntoSync(buffer, start, end);
  @override
  Future<int> length() => r.length();
  @override
  int lengthSync() => r.lengthSync();
  @override
  Future<RandomAccessFile> flush() => r.flush();
  @override
  Future<void> close() => r.close();
  @override
  void closeSync() => r.closeSync();
  @override
  void writeFromSync(List<int> buffer, [int start = 0, int? end]) {
    log.writes?.add((r.positionSync(), Uint8List.fromList(buffer.sublist(start, end))));
    r.writeFromSync(buffer, start, end);
  }

  // Any other way to write would go unnoticed.
  @override
  dynamic noSuchMethod(Invocation i) => throw UnimplementedError('RandomAccessFile.${i.memberName}');
}

void main() {
  late Directory tmp;
  RealServer? server;

  setUpAll(() async {
    HttpOverrides.global = null;
    server = await RealServer.start();
  });
  tearDownAll(() async => server?.stop());

  setUp(() async {
    HttpOverrides.global = null;
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('restore_killed');
  });
  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold a file for a moment
  });

  VaultService vaultIn(String name) {
    final dir = Directory('${tmp.path}/$name');
    return VaultService(
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 4),
      storageDir: () => dir.create(),
    )..onWrongPin = (_) async {};
  }

  test('killed at any write of a restore: the vault opens, what was back is whole, and the rest comes back', () async {
    if (server == null) return markTestSkipped('python sync server not available');

    // The old phone's backup: three files and a note.
    final files = {
      'a': Uint8List.fromList(List.generate(200000, (i) => i * 7 % 251)),
      'b': Uint8List.fromList(List.generate(30000, (i) => i * 11 % 241)),
      'c': Uint8List.fromList(List.generate(70000, (i) => i * 13 % 239)),
    };
    final old = vaultIn('old');
    final s = await old.create(pin: pb(pin), initialChunks: 24);
    VaultItem item(String id, {String? note}) => VaultItem(
          id: id,
          title: '$id.pdf',
          category: note == null ? ItemKind.document : ItemKind.note,
          mimeType: note == null ? 'application/pdf' : 'text/plain',
          content: note,
          fileSizeBytes: files[id]?.length ?? 0,
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        );
    for (final MapEntry(key: id, value: bytes) in files.entries) {
      await s.importBytes(bytes, item(id));
    }
    await s.upsertItem(item('n', note: 'what the note says'));
    final secret = VaultSync.newRecoverySecret();
    final sync = VaultSync(outbox: MemoryOutbox());
    await sync.connect(s, server: server!.url.toString(), recoverySecret: secret);
    await sync.backupAll(s);
    await old.lock();

    // The new phone: every write of the restore is noted.
    final watch = _Watch();
    final vault = vaultIn('new');
    final into = await IOOverrides.runWithIOOverrides(() => vault.create(pin: pb(pin), initialChunks: 6), watch);
    final before = await File('${tmp.path}/new/${VaultService.containerName}').readAsBytes();
    watch.record();
    await VaultSync(outbox: MemoryOutbox())
        .recoverInto(into, server: server!.url.toString(), recoverySecret: Uint8List.fromList(secret));
    await vault.lock();
    final writes = watch.writes!;
    expect(writes.length, greaterThan(20));

    // The file as [writes] left it, up to where the app was killed.
    final end = writes.fold(before.length, (n, w) => w.$1 + w.$2.length > n ? w.$1 + w.$2.length : n);
    final image = Uint8List(end)..setAll(0, before);
    var length = before.length;
    void apply(Write w, int bytes) {
      image.setRange(w.$1, w.$1 + bytes, w.$2);
      if (w.$1 + bytes > length) length = w.$1 + bytes;
    }

    var copies = 0;
    Future<(VaultService, VaultSession)> openAsKilled(String when) async {
      final v = vaultIn('killed${copies++}');
      await (await v.containerFile()).writeAsBytes(Uint8List.sublistView(image, 0, length));
      final s = await v.unlockWithPin(pb(pin));
      expect(s, isNotNull, reason: 'killed $when: the vault opens');
      return (v, s!);
    }

    /// Everything that is there is whole, and noted as backed up already.
    Future<Set<String>> whole(VaultSession s, String when) async {
      for (final e in s.entries) {
        if (e.item.id == 'n') {
          expect(e.item.content, 'what the note says', reason: 'killed $when');
        } else {
          expect(await s.readAll(e), files[e.item.id], reason: 'killed $when: ${e.item.id}');
        }
      }
      final here = {for (final e in s.entries) e.item.id};
      final noted = ((s.extras[VaultJournalStore.key] as Map?)?['jobs'] as Map?)?.keys.toSet() ?? {};
      expect(noted, here, reason: 'killed $when: what is there, and what is noted as backed up');
      return here;
    }

    /// The first state with each number of files back.
    final firsts = <int>{};
    for (var i = 0; i < writes.length; i++) {
      for (final torn in [true, false]) {
        apply(writes[i], torn ? writes[i].$2.length ~/ 2 : writes[i].$2.length);
        final when = '${torn ? 'in' : 'after'} write ${i + 1} of ${writes.length}';
        final (v, s) = await openAsKilled(when);
        final here = await whole(s, when);
        expect(here.length, greaterThanOrEqualTo(firsts.isEmpty ? 0 : firsts.last), reason: 'killed $when: none lost again');
        if (torn || !firsts.add(here.length)) {
          await v.lock();
          continue;
        }
        // "Restore files from the backup", in the new process.
        final again = VaultSync(outbox: MemoryOutbox());
        if (again.status(s).isConnected) {
          final r = await again.restoreMissing(s);
          expect((r.restored, r.alreadyHere, r.failed.length), (4 - here.length, here.length, 0), reason: 'killed $when');
          expect(await whole(s, when), {'a', 'b', 'c', 'n'});
          final b = await again.backupAll(s);
          expect(b.uploaded, 0, reason: 'killed $when: nothing goes back to the server');
        } else {
          expect(here, isEmpty);
        }
        await v.lock();
      }
    }
    expect(firsts, {0, 1, 2, 3, 4});
  });
}
