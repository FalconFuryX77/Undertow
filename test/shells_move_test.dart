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
import 'package:gesture_unlock/vault/vault_container.dart';
import 'support/pins.dart';

/// A part written to a file, as the phone writes one to a picked document.
class _FileSink implements MovePartSink {
  final File file;
  final RandomAccessFile _raf;
  final bool Function()? failNow;
  _FileSink(this.file, {this.failNow}) : _raf = file.openSync(mode: FileMode.write);

  @override
  Future<void> write(Uint8List bytes) async {
    if (failNow?.call() ?? false) throw const FileSystemException('the card was removed');
    _raf.writeFromSync(bytes);
  }

  @override
  Future<void> close() async {
    _raf.flushSync();
    _raf.closeSync();
  }

  @override
  Future<void> discard() async {
    try {
      _raf.closeSync();
    } catch (_) {}
    if (file.existsSync()) file.deleteSync();
  }
}

/// Stage 4e: moving a vault spread over storage shells, in parts (cap
/// 2 MiB, fill 1.5 MiB: every part at most 1.5 MiB).
void main() {
  late Directory tmp;
  late FolderShellHost hostA, hostB;
  late VaultCrypto a, b;
  const pin = '48291377';
  const mb = 1024 * 1024;

  VaultItem meta(String id) => VaultItem(
        id: id,
        title: id,
        category: ItemKind.document,
        mimeType: 'application/octet-stream',
        fileSizeBytes: 0,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );

  Uint8List data(int seed, int n) {
    final r = Random(seed);
    return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
  }

  final items = {for (var i = 0; i < 5; i++) 'f$i': data(i, 700 * 1000 + 1000 * i)};

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('shells_move');
    hostA = FolderShellHost(Directory('${tmp.path}/a/shells'));
    hostB = FolderShellHost(Directory('${tmp.path}/b/shells'));
    VaultCrypto make(FolderShellHost h, int seed) => VaultCrypto(
          binding: FixedDeviceBinding(Uint8List(32)..fillRange(0, 32, seed)),
          pinParams: KdfParams.testing,
          growChunks: 4,
          shells: h,
          pieceSizes: PieceSizes(capBytes: 2 * mb),
        );
    a = make(hostA, 1);
    b = make(hostB, 2);
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  File fileA() => File('${tmp.path}/a/thumbnails.cache');
  File fileB() => File('${tmp.path}/b/thumbnails.cache');
  File copyB() => File('${tmp.path}/b/thumbnails.cache.move');

  /// The sending phone: a vault spread over five shells.
  Future<VaultSession> spread() async {
    final s = await VaultContainer.create(fileA(), a, pin: pb(pin), initialChunks: 2);
    for (final i in [0, 1, 2, 3, 4, 5]) {
      hostA.install(i);
    }
    await s.attachShells([0, 1, 2, 3, 4, 5]);
    for (final e in items.entries) {
      await s.importBytes(e.value, meta(e.key));
    }
    return s;
  }

  /// Exports into files; returns them (index order) and the code.
  Future<(List<File>, Uint8List)> export(VaultSession s, {bool Function()? failNow}) async {
    final dir = Directory('${tmp.path}/card')..createSync(recursive: true);
    final files = <int, File>{};
    final code = await s.exportPartsForTransfer((k, n) async {
      final f = File('${dir.path}/part$k');
      files[k] = f;
      return _FileSink(f, failNow: failNow);
    });
    return ([for (var k = 0; k < files.length; k++) files[k]!], code);
  }

  /// The receiving phone: part 1 copied in as the copy, the others fetched
  /// as asked (each copied into a temporary file, as the phone does).
  Future<void> receive(List<File> parts, Uint8List code, {Future<File> Function(int k, int n)? fetch}) async {
    copyB().parent.createSync(recursive: true);
    await parts[0].copy(copyB().path);
    await VaultContainer.completePartsTransfer(copyB(), fileB(), b, code, [pb('new-pin-77')], fetch ??
        (k, n) async => parts[k].copy('${tmp.path}/b/thumbnails.cache.part'));
  }

  Future<void> checkB() async {
    final s = (await VaultContainer(fileB(), b).unlockWithPin(pb('new-pin-77')))!;
    expect(s.hasShells, isTrue);
    for (final e in items.entries) {
      expect(await s.readAll(s.entries.firstWhere((x) => x.item.id == e.key)), e.value, reason: e.key);
    }
    await s.close();
  }

  void installB(int n) {
    for (var i = 0; i < n; i++) {
      hostB.install(i);
    }
  }

  test('round trip: parts under the cap, the receiver told how many shells, the vault whole there', () async {
    final s = await spread();
    final (parts, code) = await export(s);
    await s.close();
    expect(parts.length, greaterThan(2));
    // Part 1 is the main piece (chunk 0 and its fill); the others a fill each.
    expect(parts[0].lengthSync(), lessThanOrEqualTo(a.pieceSizes.cap));
    for (final f in parts.skip(1)) {
      expect(f.lengthSync(), lessThanOrEqualTo(a.pieceSizes.fill), reason: f.path);
    }
    final info = await VaultContainer.transferInfo(parts[0], code);
    expect(info.vaults, 1);
    final needed = VaultContainer.shellsNeededFor(info.parts!, b);
    expect(needed, greaterThanOrEqualTo(3));
    installB(needed);
    await receive(parts, code);
    expect(copyB().existsSync(), isFalse, reason: 'the copy became the vault');
    expect(File('${tmp.path}/b/thumbnails.cache.part').existsSync(), isFalse, reason: 'no part left behind');
    await checkB();
    // No piece on the receiver over the cap.
    expect(fileB().lengthSync(), lessThanOrEqualTo(b.pieceSizes.cap));
    for (var i = 0; i < hostB.count; i++) {
      if (hostB.file(i).existsSync()) expect(hostB.file(i).lengthSync(), lessThanOrEqualTo(b.pieceSizes.cap));
    }
    // The sender is unchanged.
    final again = (await VaultContainer(fileA(), a).unlockWithPin(pb(pin)))!;
    expect(again.entries.length, items.length);
    await again.close();
  });

  test('moved in on the same phone (a renamed or reinstalled app): the piece table of the sending install is never used there', () async {
    // The same hardware key on both sides: the sender's table would open.
    b = VaultCrypto(
      binding: FixedDeviceBinding(Uint8List(32)..fillRange(0, 32, 1)),
      pinParams: KdfParams.testing,
      growChunks: 4,
      shells: hostB,
      pieceSizes: PieceSizes(capBytes: 2 * mb),
    );
    final s = await spread();
    final (parts, code) = await export(s);
    await s.close();
    installB(VaultContainer.shellsNeededFor((await VaultContainer.transferInfo(parts[0], code)).parts!, b));
    await receive(parts, code);
    await checkB();
  });

  test('two shells lost on the sending phone: rebuilt on the fly while exporting', () async {
    final s = await spread();
    final used = [for (final p in s.storagePieces) if (p.shell >= 0 && p.bytes > 0) p.shell];
    await s.close();
    hostA.uninstall(used[0]);
    hostA.uninstall(used[1]);
    final d = (await VaultContainer(fileA(), a).unlockWithPin(pb(pin)))!;
    expect(d.lostShells.length, 2);
    final (parts, code) = await export(d);
    await d.close();
    installB(VaultContainer.shellsNeededFor((await VaultContainer.transferInfo(parts[0], code)).parts!, b));
    await receive(parts, code);
    await checkB();
  });

  test('a receiver without enough shells is refused before anything is written', () async {
    final s = await spread();
    final (parts, code) = await export(s);
    await s.close();
    final needed = VaultContainer.shellsNeededFor((await VaultContainer.transferInfo(parts[0], code)).parts!, b);
    installB(needed - 1);
    copyB().parent.createSync(recursive: true);
    await parts[0].copy(copyB().path);
    final before = copyB().readAsBytesSync();
    var fetched = false;
    await expectLater(
      VaultContainer.completePartsTransfer(copyB(), fileB(), b, code, [pb('new-pin-77')], (k, n) async {
        fetched = true;
        return parts[k];
      }),
      throwsA(isA<NeedsMoreShellsException>().having((e) => e.shells, 'missing', 1)),
    );
    expect(fetched, isFalse, reason: 'no part asked for');
    expect(fileB().existsSync(), isFalse, reason: 'no vault made');
    expect(copyB().readAsBytesSync(), before, reason: 'the copy untouched');
    for (var i = 0; i < hostB.count; i++) {
      expect(hostB.file(i).existsSync(), isFalse, reason: 'shell $i untouched');
    }
  });

  test('killed in the middle of taking the parts in: the receiver has no vault, and the move works when tried again', () async {
    final s = await spread();
    final (parts, code) = await export(s);
    await s.close();
    installB(VaultContainer.shellsNeededFor((await VaultContainer.transferInfo(parts[0], code)).parts!, b));
    await expectLater(
      receive(parts, code, fetch: (k, n) async {
        if (k == 2) throw StateError('killed');
        return parts[k].copy('${tmp.path}/b/thumbnails.cache.part');
      }),
      throwsStateError,
    );
    expect(fileB().existsSync(), isFalse, reason: 'no vault until the very end');
    // Tried again from the start, with the same parts and shells.
    await receive(parts, code);
    await checkB();
  });

  test('a part that is not this copy\'s is refused, and leaves no vault', () async {
    final s = await spread();
    final (parts, code) = await export(s);
    await s.close();
    installB(VaultContainer.shellsNeededFor((await VaultContainer.transferInfo(parts[0], code)).parts!, b));
    // The same length, other bytes.
    final wrong = File('${tmp.path}/wrong')..writeAsBytesSync(data(99, parts[1].lengthSync()));
    await expectLater(
      receive(parts, code, fetch: (k, n) async => (k == 1 ? wrong : parts[k]).copy('${tmp.path}/b/thumbnails.cache.part')),
      throwsFormatException,
    );
    expect(fileB().existsSync(), isFalse);
  });

  test('a write that fails half-way discards every part written, and gives no code', () async {
    final s = await spread();
    var writes = 0;
    await expectLater(export(s, failNow: () => ++writes > 3), throwsA(isA<FileSystemException>()));
    expect(Directory('${tmp.path}/card').listSync(), isEmpty, reason: 'nothing half-written left');
    await s.close();
  });
}
