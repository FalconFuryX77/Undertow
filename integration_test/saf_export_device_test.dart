// Exports into a document picked with Android's "save as" (a content://
// address, the storage access framework), on a device. Driven by
// tool/saf_export_test.sh, which presses "Save" in the system picker each
// time this prints "[saf] picker".
//
//   1. a whole export into a picked document, read back, then deleted from
//      the vault's list ("deleted"), then deleted again ("gone");
//   2. a lock during an export into a picked document: the half-written
//      document is gone before the lock completes, and not listed.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/services/export_store.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

import 'support/pins.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  void say(String s) {
    // ignore: avoid_print
    print('[saf] $s');
  }

  testWidgets('exports into picked documents: listed, deleted, and removed by a lock', (t) async {
    final base = await getTemporaryDirectory();
    final dir = await Directory('${base.path}/saf_${DateTime.now().microsecondsSinceEpoch}').create();
    final svc = VaultService(storageDir: () async => dir);
    final s = await svc.create(pin: pb('saf-test-pin-1'), initialChunks: 400);
    final now = DateTime.now();
    final data = Uint8List.fromList(List.generate(16 * 1024 * 1024, (i) => (i * 7) & 0xff));
    final entry = await s.importBytes(data, VaultItem(id: 'x', title: 'saf-test.bin', category: VaultCategory.document,
        mimeType: 'application/octet-stream', fileSizeBytes: data.length, createdAt: now, updatedAt: now));
    const ch = MethodChannel('app.vault/export');

    // 1. A whole export.
    say('picker 1');
    final uri1 = await SafExports.pick('undertow-saf-test-1.bin', 'application/octet-stream');
    say('picked $uri1');
    expect(uri1, isNotNull, reason: 'the script presses Save');
    expect(uri1!.startsWith('content://'), isTrue);
    final rec1 = ExportRecord(id: 'one', location: uri1, title: 'saf-test.bin', at: now, size: data.length);
    await s.exportTo(entry, SafExportSink(uri1), before: () => ExportLog.add(s, rec1), onFailed: () => ExportLog.remove(s, rec1.id));
    expect(ExportLog.records(s).single.location, uri1);
    expect(await SafExports.exists(uri1), isTrue);
    expect(await ch.invokeMethod<bool>('exists', {'uri': uri1}), isTrue);
    expect(await SafExports.delete(uri1), DeleteOutcome.deleted);
    expect(await SafExports.exists(uri1), isFalse);
    expect(await SafExports.delete(uri1), DeleteOutcome.gone, reason: 'honest when it is no longer there');
    say('whole export written, read back as existing, deleted, then reported gone');

    // 2. A lock during an export.
    say('picker 2');
    final uri2 = await SafExports.pick('undertow-saf-test-2.bin', 'application/octet-stream');
    say('picked $uri2');
    expect(uri2, isNotNull);
    final rec2 = ExportRecord(id: 'two', location: uri2!, title: 'saf-test.bin', at: now, size: data.length);
    var opened = false;
    final sink = _Watching(SafExportSink(uri2), () => opened = true);
    final export = s
        .exportTo(entry, sink, before: () => ExportLog.add(s, rec2), onFailed: () => ExportLog.remove(s, rec2.id))
        .then<Object?>((_) => null, onError: (Object e) => e);
    final until = DateTime.now().add(const Duration(seconds: 20));
    while (sink.writes < 2) {
      if (DateTime.now().isAfter(until)) fail('the export never got going');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    await svc.lock();
    final existsAfterLock = await SafExports.exists(uri2);
    expect(opened, isTrue);
    expect(await export, isA<StateError>(), reason: 'stopped by the lock');
    expect(existsAfterLock, isFalse, reason: 'the half-written document was deleted before the lock completed');
    final back = (await svc.unlockWithPin(pb('saf-test-pin-1')))!;
    expect(ExportLog.records(back).map((r) => r.id), ['one'], reason: 'the stopped export is not listed');
    await svc.lock();
    say('lock during export: document gone when the lock completed, not listed');
    await dir.delete(recursive: true);
    say('done');
  });
}

class _Watching implements ExportSink {
  final ExportSink inner;
  final void Function() onOpen;
  int writes = 0;
  _Watching(this.inner, this.onOpen);

  @override
  Future<void> open() async {
    await inner.open();
    onOpen();
  }

  @override
  Future<void> write(Uint8List bytes) async {
    await inner.write(bytes);
    writes++;
  }

  @override
  Future<void> close() => inner.close();

  @override
  Future<void> discard() => inner.discard();
}
