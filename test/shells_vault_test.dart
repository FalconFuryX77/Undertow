@Timeout(Duration(minutes: 10))
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/shells/piece_io.dart';
import 'package:gesture_unlock/vault/shells/piece_sizes.dart';
import 'package:gesture_unlock/vault/shells/piece_store.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'support/pins.dart';

/// Stage 4e: a vault spread over shells (SHELLS_DESIGN §2–§5), with small
/// pieces (cap 2 MiB, fill 1.5 MiB) so a few MB span many shells.
void main() {
  late Directory tmp;
  late File file;
  late FolderShellHost host;
  late VaultCrypto crypto;
  const pin = '48291377';
  const mb = 1024 * 1024;

  VaultItem meta(String id) => VaultItem(
        id: id,
        title: id,
        category: VaultCategory.document,
        mimeType: 'application/octet-stream',
        fileSizeBytes: 0,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );

  Uint8List data(int seed, int n) {
    final r = Random(seed);
    return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('shells_test');
    file = File('${tmp.path}/thumbnails.cache');
    host = FolderShellHost(Directory('${tmp.path}/shells'));
    crypto = VaultCrypto(
      binding: FixedDeviceBinding(),
      pinParams: KdfParams.testing,
      growChunks: 4, // 256 KiB steps
      shells: host,
      pieceSizes: PieceSizes(capBytes: 2 * mb),
    );
    PieceStore.debugBeforePieceWrite = null;
    PieceStore.debugSkipDirtyMarks = false;
  });

  tearDown(() async {
    PieceStore.debugBeforePieceWrite = null;
    PieceStore.debugSkipDirtyMarks = false;
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<VaultSession> open() async => (await VaultContainer(file, crypto).unlockWithPin(pb(pin)))!;

  /// Imports [items] (id → bytes), adding shells when the vault asks.
  Future<void> fill(VaultSession s, Map<String, Uint8List> items) async {
    for (final MapEntry(key: id, value: bytes) in items.entries) {
      while (true) {
        try {
          await s.importBytes(bytes, meta(id));
          break;
        } on NeedsMoreShellsException catch (e) {
          final free = await s.freeShells();
          var want = s.hasShells ? e.shells : max(3, e.shells + 2);
          for (var i = 0; free.length < want && i < host.count; i++) {
            if (!(await host.installed()).contains(i)) {
              host.install(i);
              free.add(i);
            }
          }
          want = min(want, free.length);
          expect(want, greaterThan(0), reason: 'ran out of shells');
          await s.attachShells(free.take(want).toList());
        }
      }
    }
  }

  Future<void> checkAll(VaultSession s, Map<String, Uint8List> items) async {
    for (final MapEntry(key: id, value: bytes) in items.entries) {
      final e = s.entries.firstWhere((e) => e.item.id == id);
      expect(await s.readAll(e), bytes, reason: id);
    }
  }

  void checkSizes() {
    final cap = crypto.pieceSizes.cap;
    expect(file.lengthSync(), lessThanOrEqualTo(cap), reason: 'main piece');
    for (var i = 0; i < host.count; i++) {
      final f = host.file(i);
      if (f.existsSync()) expect(f.lengthSync(), lessThanOrEqualTo(cap), reason: 'shell $i');
    }
  }

  final items = {for (var i = 0; i < 6; i++) 'f$i': data(i, 700 * 1000 + 1000 * i)};

  Future<VaultSession> makeSpread() async {
    final s = await VaultContainer.create(file, crypto, pin: pb(pin), initialChunks: 2);
    await fill(s, items);
    return s;
  }

  test('without shells the main piece stops at its fill: the vault asks for shells, nothing is lost', () async {
    final s = await VaultContainer.create(file, crypto, pin: pb(pin), initialChunks: 2);
    await s.importBytes(data(1, mb), meta('a'));
    await expectLater(s.importBytes(data(2, mb), meta('b')), throwsA(isA<NeedsMoreShellsException>()));
    expect(file.lengthSync(), lessThanOrEqualTo(PieceSizes.chunk + crypto.pieceSizes.fill));
    expect(await s.readAll(s.entries.single), data(1, mb));
    await s.close();
  });

  test('a vault spread over shells reads back the same, before and after locking, and no piece is over the cap', () async {
    final s = await makeSpread();
    expect(s.hasShells, isTrue);
    final pieces = s.storagePieces;
    expect(pieces.where((p) => p.role == 'data').length, greaterThanOrEqualTo(2), reason: '${[for (final p in pieces) '${p.role}:${p.bytes}']}');
    await checkAll(s, items);
    await s.close();
    checkSizes();
    final again = await open();
    expect(again.hasShells, isTrue);
    expect(again.lostShells, isEmpty);
    await checkAll(again, items);
    await again.close();
  });

  test('any two shells lost: the vault opens, reads the same, takes new writes; rebuilt, it is whole again', () async {
    final s = await makeSpread();
    final used = [for (final p in s.storagePieces) if (p.shell >= 0) p.shell];
    await s.close();
    var cases = 0;
    for (var a = 0; a < used.length; a++) {
      for (var b = a + 1; b < used.length; b++) {
        host.uninstall(used[a]);
        host.uninstall(used[b]);
        final d = await open();
        expect(d.lostShells.toSet(), {used[a], used[b]});
        await checkAll(d, items);
        // Written while two are missing: kept right by the parity left.
        final extra = data(100 + cases, 100 * 1000);
        await d.importBytes(extra, meta('extra$cases'));
        items['extra$cases'] = extra;
        // Installed again (empty), then rebuilt.
        host.install(used[a]);
        host.install(used[b]);
        expect(await d.rebuildShells(), isEmpty);
        expect(d.lostShells, isEmpty);
        await checkAll(d, items);
        await d.close();
        final whole = await open();
        expect(whole.lostShells, isEmpty);
        await checkAll(whole, items);
        await whole.close();
        cases++;
      }
    }
    expect(cases, used.length * (used.length - 1) ~/ 2);
    checkSizes();
  });

  test('a lost shell can be rebuilt into another installed shell', () async {
    final s = await makeSpread();
    final victim = s.storagePieces.firstWhere((p) => p.role == 'data').shell;
    await s.close();
    host.uninstall(victim);
    final spare = [for (var i = 0; i < host.count; i++) i].firstWhere((i) => !host.folder(i).existsSync() && i != victim);
    host.install(spare);
    final d = await open();
    expect(await d.rebuildShells(), isEmpty);
    expect([for (final p in d.storagePieces) p.shell], contains(spare));
    await d.close();
    final whole = await open();
    expect(whole.lostShells, isEmpty);
    await checkAll(whole, items);
    await whole.close();
  });

  test('shells taken in one at a time, after the first three, as the vault grows', () async {
    final s = await VaultContainer.create(file, crypto, pin: pb(pin), initialChunks: 2);
    for (final i in [0, 1, 2]) {
      host.install(i);
    }
    await s.attachShells([0, 1, 2]);
    var next = 3;
    for (final MapEntry(key: id, value: bytes) in items.entries) {
      while (true) {
        try {
          await s.importBytes(bytes, meta(id));
          break;
        } on NeedsMoreShellsException {
          host.install(next);
          await s.attachShells([next++]);
        }
      }
    }
    expect(next, greaterThan(3), reason: 'more shells were taken in later');
    await s.close();
    final r = await open();
    await checkAll(r, items);
    await r.close();
    checkSizes();
  });

  test('three shells lost: the vault does not open, and says so', () async {
    final s = await makeSpread();
    final used = [for (final p in s.storagePieces) if (p.shell >= 0) p.shell];
    await s.close();
    for (final x in used.take(3)) {
      host.uninstall(x);
    }
    await expectLater(open(), throwsA(isA<ShellsMissingException>()));
  });

  /// Killed at the [n]th piece write of an import: the vault opens with
  /// everything committed before; then two shells go, and it still reads.
  Future<bool> killAndLose(int n, {bool skipDirty = false}) async {
    PieceStore.debugSkipDirtyMarks = skipDirty;
    final s = await makeSpread();
    final used = [for (final p in s.storagePieces) if (p.role == 'data' || p.role == 'P') p.shell];
    var count = 0;
    var dead = false;
    PieceStore.debugBeforePieceWrite = (shell) {
      if (dead || ++count >= n) {
        dead = true;
        throw StateError('killed');
      }
    };
    try {
      // Rewrites inside the shells' range: shred and reuse after a delete.
      await s.delete('f1');
      await s.importBytes(data(77, 600 * 1000), meta('late'));
    } catch (_) {}
    PieceStore.debugBeforePieceWrite = null;
    s.debugDropFiles();
    final committed = Map.of(items);
    final r = await open();
    final hasF1 = r.entries.any((e) => e.item.id == 'f1');
    if (!hasF1) committed.remove('f1');
    final late = r.entries.where((e) => e.item.id == 'late').isNotEmpty;
    if (late) committed['late'] = data(77, 600 * 1000);
    await checkAll(r, committed);
    await r.close();
    // Two shells lost after the restart: the parity must be right.
    host.uninstall(used[0]);
    host.uninstall(used[1]);
    final d = await open();
    var ok = true;
    try {
      await checkAll(d, committed);
    } catch (_) {
      ok = false;
    }
    await d.close();
    PieceStore.debugSkipDirtyMarks = false;
    return ok;
  }

  test('killed in the middle of writes: the vault opens, and two shells lost afterwards still read right', () async {
    for (final n in [1, 2, 3, 5, 8, 13, 40, 90]) {
      expect(await killAndLose(n), isTrue, reason: 'killed at write $n');
      await tmp.delete(recursive: true);
      await tmp.create();
    }
  });

  test('killed while the shells are first taken in: the container is still the plain one, and opens', () async {
    final s = await VaultContainer.create(file, crypto, pin: pb(pin), initialChunks: 2);
    await s.importBytes(data(1, mb), meta('a'));
    for (final i in [0, 1, 2]) {
      host.install(i);
    }
    PieceStore.debugBeforePieceWrite = (_) => throw StateError('killed');
    await expectLater(s.attachShells([0, 1, 2]), throwsStateError);
    PieceStore.debugBeforePieceWrite = null;
    s.debugDropFiles();
    final r = await open();
    expect(r.hasShells, isFalse);
    expect(await r.readAll(r.entries.single), data(1, mb));
    await r.close();
  });

  test('moving a vault spread over shells out is refused before anything is written, and says the route that works', () async {
    final s = await makeSpread();
    var wrote = false;
    await expectLater(s.exportForTransfer((_, _) async => wrote = true), throwsA(isA<MoveSpreadVaultException>()));
    expect(wrote, isFalse, reason: 'no copy started');
    expect(MoveSpreadVaultException.message, contains('recovery code'));
    expect(MoveSpreadVaultException.message, contains('Restore from a backup'), reason: "the setup screen's words");
    expect(MoveSpreadVaultException.message, contains('Restore files from the backup'), reason: "the Backup screen's words");
    await s.close();
  });
}
