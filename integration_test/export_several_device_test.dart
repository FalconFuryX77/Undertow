// Exports several items into a folder picked with Android's folder picker,
// on a device. Driven by tool/export_several_test.sh: it makes a folder of
// its own in Download with a "photo.jpg" in it, presses "Use this folder"
// and "Allow" when this prints "[several] picker", compares the files with
// the hashes printed here when it prints "[several] look", and answers by
// putting a file called "go" there.
//
//   1. two items of the same name, a big one, one without an ending and an
//      empty one: bit for bit, under names of their own, listed;
//   2. a copy changed before it is read back is found out;
//   3. the reading back of a big copy ends when told to;
//   4. a lock while writing: the unfinished copy is gone when it completes;
//   5. deleted from the list: gone, and the folder is let go;
//   6. with EXPORT_BIG_MB: how long a file that large takes, and how long
//      Cancel and a lock take while it is read back.
import 'dart:async';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/services/export_pin.dart';
import 'package:gesture_unlock/services/export_store.dart';
import 'package:gesture_unlock/services/security_channel_service.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

import 'support/pins.dart';

const folderName = String.fromEnvironment('EXPORT_FOLDER');
const bigMb = int.fromEnvironment('EXPORT_BIG_MB');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  void say(String s) {
    // ignore: avoid_print
    print('[several] $s');
  }

  Uint8List noise(int n, int seed) {
    var x = seed * 2654435761 + 1;
    final out = Uint8List(n);
    for (var i = 0; i < n; i++) {
      x = (x * 1103515245 + 12345) & 0x7fffffff;
      out[i] = x >> 16;
    }
    return out;
  }

  testWidgets('several items into a picked folder', (t) async {
    expect(folderName, isNotEmpty, reason: 'run it with tool/export_several_test.sh');
    final base = await getTemporaryDirectory();
    final dir = await Directory('${base.path}/several_${DateTime.now().microsecondsSinceEpoch}').create();
    final svc = VaultService(storageDir: () async => dir);
    await svc.create(pin: pb('several-1'), initialChunks: 1200);
    final provider = VaultProvider(vaultService: svc);
    const ch = MethodChannel('app.media/out');

    Future<ExportLeave> leave() async => (await ExportPin.leave(svc.session!, () => fail('not asked')))!;

    Future<VaultItem> put(String id, String title, Uint8List data) async {
      final now = DateTime.now();
      final item = VaultItem(id: id, title: title, category: ItemKind.document, mimeType: 'application/octet-stream',
          fileSizeBytes: data.length, createdAt: now, updatedAt: now);
      await svc.session!.importBytes(data, item);
      return item;
    }

    say('picker 1');
    final folder = await SafExportFolder.pick(
        initial: 'content://com.android.externalstorage.documents/document/primary%3ADownload%2F$folderName');
    say('picked ${folder?.location}');
    expect(folder, isNotNull, reason: 'the script presses "Use this folder"');
    expect(folder!.location, startsWith('content://'));
    expect(folder.location, contains(folderName), reason: 'never another folder');
    expect(await folder.names(), ['photo.jpg']);

    // 1. Whole exports.
    final data = [
      ('a', 'photo.jpg', 'photo (2).jpg', noise(3000001, 1)),
      ('b', 'photo.jpg', 'photo (3).jpg', noise(70000, 2)),
      ('c', 'interview.m4a', 'interview.m4a', noise(40 << 20, 3)),
      ('d', 'no ending', 'no ending', noise(5, 4)),
      ('e', 'empty.txt', 'empty.txt', Uint8List(0)),
    ];
    final items = [for (final (id, title, _, bytes) in data) await put(id, title, bytes)];
    final clock = Stopwatch()..start();
    final r = await provider.exportFiles(items, folder, await leave());
    say('exported in ${clock.elapsedMilliseconds} ms');
    expect([for (final x in r) (x.item.id, x.error, x.left)], [for (final (id, _, _, _) in data) (id, null, false)]);
    expect({for (final x in ExportLog.records(svc.session!)) x.title}, {for (final (_, _, name, _) in data) name});
    expect((await folder.names()).toSet(), {'photo.jpg', for (final (_, _, name, _) in data) name});
    for (final (_, _, name, bytes) in data) {
      final hash = (await Sha256().hash(bytes)).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      say('expect $hash ${bytes.length} $name');
    }
    say('look');
    final until = DateTime.now().add(const Duration(seconds: 60));
    while (!(await folder.names()).contains('go')) {
      if (DateTime.now().isAfter(until)) fail('the script never answered');
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }

    // 2. Changed behind its back, to the same length.
    final spoiled = folder.copy('spoiled.bin');
    await spoiled.create();
    await spoiled.open();
    await spoiled.write(noise(100000, 5));
    final other = await ch.invokeMethod<int>('open', {'uri': spoiled.made!.location});
    await ch.invokeMethod('write', {'handle': other, 'data': noise(100000, 6)});
    await ch.invokeMethod('close', {'handle': other});
    await expectLater(spoiled.close(), throwsA(isA<ExportDiffers>()));
    await spoiled.discard();
    expect(spoiled.removed, isTrue);
    expect(await folder.names(), isNot(contains('spoiled.bin')));
    say('a changed copy was found out and deleted');

    // 3. Told to end while it reads back.
    final big = folder.copy('big.bin');
    await big.create();
    await big.open();
    for (var i = 0; i < 24; i++) {
      await big.write(noise(4 << 20, i));
    }
    clock.reset();
    final closing = big.close().then<Object?>((_) => null, onError: (Object e) => e);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    big.stop();
    expect(await closing, isA<ExportStopped>());
    expect(clock.elapsedMilliseconds, lessThan(1500), reason: 'a lock waits for this');
    say('the reading back of 96 MB ended after ${clock.elapsedMilliseconds} ms');
    await big.discard();
    expect(big.removed, isTrue);

    // 4. A lock while writing.
    final watched = _Watched(folder);
    final export = provider.exportFiles([items[3], items[2]], watched, await leave());
    final late = DateTime.now().add(const Duration(seconds: 20));
    while (watched.last?.name != 'interview (2).m4a' || watched.last!.writes < 2) {
      if (DateTime.now().isAfter(late)) fail('the export never got going');
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    await svc.lock();
    final left = (await folder.names()).toSet();
    await export;
    expect(left, contains('no ending (2)'));
    expect(left, isNot(contains('interview (2).m4a')), reason: 'gone before the lock completed');
    final s = (await svc.unlockWithPin(pb('several-1')))!;
    expect({for (final x in ExportLog.records(s)) x.title}, {for (final (_, _, name, _) in data) name, 'no ending (2)'});
    say('lock during export: the unfinished copy was gone when it completed, the finished one is listed');

    // 5. Deleted from the list. (Android lets the app into the folder until
    // it is closed all the same: that came with the picker's answer.)
    Future<bool?> held() => ch.invokeMethod<bool>('holdsFolder', {'folder': folder.location});
    for (final x in ExportLog.records(s)) {
      expect(await held(), isTrue);
      expect(await SafExports.exists(x.location), isTrue, reason: x.title);
      expect(await SafExports.delete(x.location), DeleteOutcome.deleted, reason: x.title);
      await ExportLog.remove(s, x.id);
      await SafExportFolder.releaseIfEmpty(x.location, ExportLog.records(s));
    }
    expect(await held(), isFalse, reason: 'let go');
    expect((await folder.names()).toSet(), {'photo.jpg', 'go'}, reason: 'only what the script made is left');
    say('all deleted from the list, and the folder let go');

    // 6. A large one. (The app may write there until it is closed.)
    final usable = await SecurityChannelService.usableBytes() ?? 0;
    if (bigMb > 0 && usable < (bigMb * 2 + 700) << 20) {
      say('big: NOT MEASURED, only ${usable >> 20} MB free');
    } else if (bigMb > 0) {
      final block = noise(1 << 20, 9);
      final length = bigMb << 20;
      var made = 0;
      final now = DateTime.now();
      final item = VaultItem(id: 'big', title: 'big.bin', category: ItemKind.document, mimeType: 'application/octet-stream',
          fileSizeBytes: length, createdAt: now, updatedAt: now);
      clock.reset();
      await s.importStream(length, item, (max) async {
        // No two blocks are the same.
        final n = [max, block.length, length - made].reduce((a, b) => a < b ? a : b);
        final part = Uint8List.fromList(Uint8List.sublistView(block, 0, n));
        ByteData.sublistView(part).setInt64(0, made);
        made += n;
        return part;
      });
      say('big: $bigMb MB moved into the vault in ${clock.elapsedMilliseconds} ms');

      /// Exports it, and does [then] a second after the reading back began.
      Future<({List<ExportResult> results, int written, int? then})> run(Future<void> Function()? then, {Future<void>? stop}) async {
        final checking = Completer<void>();
        var written = 0;
        clock.reset();
        final going = provider.exportFiles([item], folder, await leave(), stop: stop, onProgress: (p) {
          if (!p.checking || checking.isCompleted) return;
          written = clock.elapsedMilliseconds;
          checking.complete();
        });
        int? took;
        if (then != null) {
          await checking.future;
          await Future<void>.delayed(const Duration(seconds: 1));
          final w = Stopwatch()..start();
          await then();
          took = w.elapsedMilliseconds;
          final all = w.elapsedMilliseconds;
          await going;
          say('big: then ${w.elapsedMilliseconds - all} ms more until the export had ended');
        }
        return (results: await going, written: written, then: took);
      }

      final whole = await run(null);
      final total = clock.elapsedMilliseconds;
      expect(whole.results.single.error, isNull);
      say('big: exported in $total ms: written after ${whole.written}, read back in ${total - whole.written}');
      final made1 = ExportLog.records(s).single;
      expect(await SafExports.delete(made1.location), DeleteOutcome.deleted);
      await ExportLog.remove(s, made1.id);

      final cancel = Completer<void>();
      final stopped = Stopwatch();
      final going = run(() async {
        stopped.start();
        cancel.complete();
      }, stop: cancel.future);
      expect((await going).results, isEmpty);
      say('big: Cancel while it was read back: ended, and the copy deleted, after ${stopped.elapsedMilliseconds} ms');
      expect((await folder.names()).toSet(), {'photo.jpg', 'go'});
      expect(ExportLog.records(s), isEmpty);

      final locked = await run(svc.lock);
      say('big: a lock while it was read back took ${locked.then} ms');
      expect((await folder.names()).toSet(), {'photo.jpg', 'go'});
      final after = (await svc.unlockWithPin(pb('several-1')))!;
      expect(ExportLog.records(after), isEmpty);
    }
    await svc.lock();
    await dir.delete(recursive: true);
    say('done');
  });
}

class _Watched implements ExportFolder {
  final ExportFolder inner;
  _WatchedCopy? last;
  _Watched(this.inner);
  @override
  String get location => inner.location;
  @override
  Future<List<String>> names() => inner.names();
  @override
  FolderCopy copy(String name) => last = _WatchedCopy(name, inner.copy(name));
  @override
  Future<void> release() => inner.release();
}

class _WatchedCopy implements FolderCopy {
  final String name;
  final FolderCopy inner;
  int writes = 0;
  _WatchedCopy(this.name, this.inner);
  @override
  ({String location, String name})? get made => inner.made;
  @override
  Future<void> create() => inner.create();
  @override
  Future<void> open() => inner.open();
  @override
  Future<void> write(Uint8List bytes) async {
    await inner.write(bytes);
    writes++;
  }

  @override
  Future<void> close() => inner.close();
  @override
  void stop() => inner.stop();
  @override
  Future<void> discard() => inner.discard();
  @override
  bool get removed => inner.removed;
}
