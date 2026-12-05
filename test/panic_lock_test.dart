import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/services/export_store.dart';
import 'package:gesture_unlock/vault/bulk_crypto.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'support/pins.dart';

/// A lock (a shake above all) must not wait for a long copy to finish
/// (P7): imports, exports and moving the vault out stop at their next step.
/// Nothing half-written may be left readable, and the vault must open
/// afterwards as it was before the interrupted operation.

VaultItem _meta(String id) => VaultItem(
      id: id,
      title: id,
      category: VaultCategory.document,
      mimeType: 'application/octet-stream',
      fileSizeBytes: 0,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );

/// The real (Dart) bulk crypto, which can be made to stop and wait in the
/// middle of a long operation, the way a big file keeps the phone busy.
class _GatedBulk implements BulkCrypto {
  final _inner = const DartBulkCrypto();
  int opens = 0;
  int seals = 0;

  /// While set, the [holdAt]-th call (counted from when it was set) waits.
  Completer<void>? gate;
  int holdAt = 2;
  final reached = Completer<void>();

  Future<void> _maybeHold(int n) async {
    final g = gate;
    if (g != null && n == holdAt) {
      if (!reached.isCompleted) reached.complete();
      await g.future;
    }
  }

  @override
  Future<List<Uint8List>> openChunks(Uint8List key, List<Uint8List> sealed, List<List<int>> aads) async {
    if (gate != null) await _maybeHold(++opens);
    return _inner.openChunks(key, sealed, aads);
  }

  @override
  Future<List<Uint8List>> sealChunks(Uint8List key, List<Uint8List> plains, List<List<int>> aads, int chunkSize) async {
    if (gate != null) await _maybeHold(++seals);
    return _inner.sealChunks(key, plains, aads, chunkSize);
  }

  @override
  Future<void> fillRandom(RandomAccessFile raf, File file, int offset, int length, {void Function(double progress)? onProgress}) =>
      _inner.fillRandom(raf, file, offset, length, onProgress: onProgress);
}

void main() {
  late Directory tmp;
  late File containerFile;
  late _GatedBulk bulk;
  late VaultCrypto crypto;
  const pin = '482913';

  // 40 chunks of 64 KB: three batches of 16 and a bit.
  const bigSize = 40 * ContainerLayout.chunkPayload - 100;

  Future<File> sourceFile(String name, int size) async {
    final r = Random(7);
    final f = File('${tmp.path}/$name');
    await f.writeAsBytes(List.generate(size, (_) => r.nextInt(256)));
    return f;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('panic_lock');
    containerFile = File('${tmp.path}/c.bin');
    bulk = _GatedBulk();
    crypto = VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8, bulk: bulk);
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  Future<VaultSession> open() async => (await VaultContainer(containerFile, crypto).unlockWithPin(pb(pin)))!;

  test('a lock stops an export at its next batch and deletes the half-written copy before the lock is done', () async {
    final s = await VaultContainer.create(containerFile, crypto, pin: pb(pin), initialChunks: 64);
    final src = await sourceFile('big.bin', bigSize);
    final entry = await s.importFile(src, _meta('big'));

    final out = File('${tmp.path}/export.bin');
    bulk.gate = Completer<void>();
    bulk.opens = 0;
    final export = s.exportTo(entry, FileExportSink(out));
    final exportResult = export.then<Object?>((_) => null, onError: (Object e) => e);
    await bulk.reached.future; // the second batch is being decrypted
    expect(await out.exists(), isTrue, reason: 'the first batch was written');

    final closing = s.close();
    bulk.gate!.complete();
    var existedWhenLocked = true;
    await closing.then((_) async => existedWhenLocked = await out.exists());

    expect(existedWhenLocked, isFalse, reason: 'no plaintext left once the lock has completed');
    expect(await exportResult, isA<StateError>());
    expect(bulk.opens, lessThanOrEqualTo(2), reason: 'no batch decrypted after the lock');
  });

  test('an export the vault listed before writing is taken off the list again when a lock stops it', () async {
    final s = await VaultContainer.create(containerFile, crypto, pin: pb(pin), initialChunks: 64);
    final src = await sourceFile('big.bin', bigSize);
    final entry = await s.importFile(src, _meta('big'));
    final out = File('${tmp.path}/export2.bin');
    final record = ExportRecord(id: 'e1', location: out.uri.toString(), title: 'big', at: DateTime(2026), size: bigSize);
    bulk.gate = Completer<void>();
    bulk.opens = 0;
    final export = s.exportTo(
      entry,
      FileExportSink(out),
      before: () => ExportLog.add(s, record),
      onFailed: () => ExportLog.remove(s, record.id),
    );
    final exportResult = export.then<Object?>((_) => null, onError: (Object e) => e);
    await bulk.reached.future;
    expect(ExportLog.records(s).single.id, 'e1', reason: 'listed before the first byte was written');

    final closing = s.close();
    bulk.gate!.complete();
    await closing;
    expect(await exportResult, isA<StateError>());
    expect(await out.exists(), isFalse);
    bulk.gate = null;
    final again = await open();
    expect(ExportLog.records(again), isEmpty, reason: 'the deleted copy is not listed');
    await again.close();
  });

  test('a lock stops moving the vault out at once, and the code is never handed out', () async {
    final s = await VaultContainer.create(containerFile, crypto, pin: pb(pin), initialChunks: 32);
    final copying = Completer<void>();
    final started = Completer<void>();
    var aborted = 0;
    final move = s.exportForTransfer(
      (offset, slot) {
        started.complete();
        return copying.future; // a copy of several GB, still running
      },
      abort: () {
        aborted++;
        copying.completeError(StateError('cancelled'));
      },
    );
    final result = move.then<Object?>((c) => c, onError: (Object e) => e);
    await started.future;
    await s.close().timeout(const Duration(seconds: 5), onTimeout: () => fail('the lock waited for the copy'));
    expect(aborted, 1);
    expect(await result, isNot(isA<Uint8List>()), reason: 'no transfer code after a lock');

    final again = await open();
    expect(again.entries, isEmpty);
    await again.close();
  });

  test('a copy out queued behind a lock never starts', () async {
    final s = await VaultContainer.create(containerFile, crypto, pin: pb(pin), initialChunks: 32);
    final src = await sourceFile('a.bin', 3 * ContainerLayout.chunkPayload);
    // Something long in the queue first, then the copy out, then the lock.
    final import = s.importFile(src, _meta('a')).then((_) {}, onError: (Object _) {});
    var wrote = false;
    final move = s.exportForTransfer((offset, slot) async => wrote = true);
    final result = move.then<Object?>((c) => c, onError: (Object e) => e);
    await s.close();
    await import;
    expect(wrote, isFalse);
    expect(await result, isA<StateError>());
  });

  test('a lock stops a long import at its next batch; the vault opens as before', () async {
    final s = await VaultContainer.create(containerFile, crypto, pin: pb(pin), initialChunks: 64);
    await s.upsertItem(_meta('note').copyWith(content: 'kept'));
    final src = await sourceFile('big.bin', bigSize);

    bulk.gate = Completer<void>();
    bulk.seals = 0;
    final import = s.importFile(src, _meta('big'));
    final importResult = import.then<Object?>((e) => e, onError: (Object e) => e);
    await bulk.reached.future; // the second batch is being encrypted
    final closing = s.close();
    bulk.gate!.complete();
    await closing.timeout(const Duration(seconds: 5), onTimeout: () => fail('the lock waited for the import'));
    expect(await importResult, isA<StateError>());
    expect(bulk.seals, lessThanOrEqualTo(2), reason: 'no batch encrypted after the lock');

    bulk.gate = null;
    final again = await open();
    expect(again.entries.map((e) => e.item.id), ['note'], reason: 'the interrupted import left no entry');
    await again.close();
  });
}
