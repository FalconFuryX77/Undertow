// Export of several items at once (VaultProvider.exportFiles): each copy
// byte for byte what is stored, listed before its first byte, never over
// another file; a lock or Cancel takes the unfinished one away and leaves
// the finished ones listed. (The screens: export_several_screens_test.dart;
// Android's side: integration_test/export_several_device_test.dart.)
@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/services/export_pin.dart';
import 'package:gesture_unlock/services/export_store.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';

import 'support/disk_folder.dart';
import 'support/pins.dart';

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late DiskFolder folder;
  late VaultService vault;
  late VaultProvider provider;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('export_several');
    folder = DiskFolder(await Directory('${tmp.path}/out').create());
    vault = VaultService(
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    );
    await vault.create(pin: pb('48291357'), initialChunks: 24);
    provider = VaultProvider(vaultService: vault);
  });

  tearDown(() async {
    provider.dispose();
    await vault.lock();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  Future<VaultItem> put(String id, String title, Uint8List data) async {
    final item = VaultItem(
      id: id,
      title: title,
      category: ItemKind.document,
      mimeType: 'application/octet-stream',
      fileSizeBytes: data.length,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );
    await vault.session!.importBytes(data, item);
    return item;
  }

  /// For one export; asked for on screen (export_several_screens_test.dart).
  Future<ExportLeave> leave() async => (await ExportPin.leave(vault.session!, () => fail('not asked')))!;

  List<ExportRecord> listed([VaultSession? s]) => ExportLog.records(s ?? vault.session!);
  Set<String> names(Iterable<ExportRecord> r) => {for (final x in r) x.title};

  test('each copy is byte for byte what is stored, and listed', () async {
    final sizes = [0, 1, 4095, 65536, 1048576, 1048577, 3000001];
    final data = {for (final n in sizes) 'f$n.bin': noise(n, n)};
    final items = [for (final n in sizes) await put('i$n', 'f$n.bin', data['f$n.bin']!)];
    final seen = <ExportProgress>[];
    final r = await provider.exportFiles(items, folder, await leave(), onProgress: seen.add);

    expect([for (final x in r) (x.item.id, x.ok, x.left)], [for (final n in sizes) ('i$n', true, false)]);
    expect(folder.files.keys.toSet(), data.keys.toSet());
    for (final e in data.entries) {
      expect(folder.files[e.key], e.value, reason: e.key);
    }
    expect(
      {for (final x in listed()) (x.location, x.title, x.size, x.item)},
      {for (final n in sizes) ('${folder.location}/f$n.bin', 'f$n.bin', n, 'i$n')},
    );
    expect(folder.releases, 0, reason: 'the listed copies are deleted through it later');
    expect(seen.first.done, 0);
    expect(seen.last.done, 1);
    for (var i = 1; i < seen.length; i++) {
      expect(seen[i].done, greaterThanOrEqualTo(seen[i - 1].done));
    }
  });

  test('no copy is written over another file, nor over another copy', () async {
    File('${folder.dir.path}/photo.jpg').writeAsStringSync('the user\'s own');
    final items = [
      await put('a', 'photo.jpg', noise(10, 1)),
      await put('b', 'photo.jpg', noise(10, 2)),
      await put('c', 'PHOTO.JPG', noise(10, 3)),
    ];
    final r = await provider.exportFiles(items, folder, await leave());
    expect(r.every((x) => x.ok), isTrue);
    expect(folder.files, {
      'photo.jpg': 'the user\'s own'.codeUnits,
      'photo (2).jpg': noise(10, 1),
      'photo (3).jpg': noise(10, 2),
      'PHOTO (4).JPG': noise(10, 3),
    });
    expect(names(listed()), {'photo (2).jpg', 'photo (3).jpg', 'PHOTO (4).JPG'}, reason: 'listed under the names they have there');
  });

  test('a copy is on the list before its first byte is written', () async {
    // Looked at after the export: a failure in here would only count as a
    // copy that failed.
    final wasListed = <bool>[];
    folder.onWrite = (copy, written) {
      if (written == 0) wasListed.add(listed().any((r) => r.location == copy.made!.location));
    };
    final r = await provider.exportFiles([await put('a', 'a', noise(5, 1)), await put('b', 'b', noise(5, 2))], folder, await leave());
    expect(wasListed, [true, true]);
    expect(r.every((x) => x.ok), isTrue);
  });

  test('Cancel ends it at once: the unfinished copy is deleted, the finished one stays and is listed', () async {
    final items = [for (var i = 0; i < 3; i++) await put('$i', 'f$i', noise(3 << 20, i))];
    final cancel = Completer<void>();
    var pieces = 0;
    folder.onWrite = (copy, written) async {
      if (copy.name != 'f1') return;
      pieces++;
      if (written == 0) return;
      if (!cancel.isCompleted) cancel.complete();
      await copy.stopped;
    };
    final r = await provider.exportFiles(items, folder, await leave(), stop: cancel.future);
    expect([for (final x in r) (x.item.id, x.ok)], [('0', true)]);
    expect(pieces, 2, reason: 'nothing was written after it');
    expect(folder.files.keys, ['f0']);
    expect(names(listed()), {'f0'});
    expect(folder.releases, 0);
  });

  for (final during in ['writing', 'reading back']) {
    test('a lock while $during ends it at once: the unfinished copy is gone when the lock completes', () async {
      final items = [for (var i = 0; i < 3; i++) await put('$i', 'f$i', noise(3 << 20, i))];
      Set<String>? atLock;
      final locked = Completer<void>();
      Future<void> lockNow(DiskCopy copy) async {
        if (copy.name != 'f1') return;
        unawaited(vault.lock().then((_) {
          atLock = folder.files.keys.toSet();
          locked.complete();
        }));
        await copy.stopped; // would hang if a lock didn't end it
      }

      if (during == 'writing') {
        folder.onWrite = (copy, written) => written == 0 ? null : lockNow(copy);
      } else {
        folder.onCheck = lockNow;
      }
      await provider.exportFiles(items, folder, await leave());
      await locked.future;
      expect(atLock, {'f0'});
      expect(folder.releases, 0, reason: 'the finished copy is deleted through it later');
      final again = (await vault.unlockWithPin(pb('48291357')))!;
      expect(names(listed(again)), {'f0'});
    });
  }

  test('a copy that is not the same is deleted, off the list, and said so; the rest go on', () async {
    final items = [for (var i = 0; i < 3; i++) await put('$i', 'f$i', noise(100000, i))];
    folder.onCheck = (copy) {
      if (copy.name != 'f1') return;
      final bytes = copy.file.readAsBytesSync();
      bytes[70000] ^= 1;
      copy.file.writeAsBytesSync(bytes);
    };
    final r = await provider.exportFiles(items, folder, await leave());
    expect([for (final x in r) x.ok], [true, false, true]);
    expect(r[1].error, isA<ExportDiffers>());
    expect(r[1].left, isFalse);
    expect(folder.files.keys.toSet(), {'f0', 'f2'});
    expect(names(listed()), {'f0', 'f2'});
  });

  test('a failed copy that can\'t be deleted stays on the list, and is said to be there', () async {
    folder.stuck = true;
    folder.onCheck = (copy) => throw const FileSystemException('taken away');
    final r = await provider.exportFiles([await put('a', 'a', noise(10, 1))], folder, await leave());
    expect((r.single.ok, r.single.left), (false, true));
    expect(folder.files.keys, ['a']);
    expect(names(listed()), {'a'});
    expect(folder.releases, 0);
  });

  test('a cancelled copy that can\'t be deleted is said to be there too', () async {
    folder.stuck = true;
    final cancel = Completer<void>();
    folder.onWrite = (copy, _) async {
      cancel.complete();
      await copy.stopped;
    };
    final r = await provider.exportFiles([await put('a', 'a', noise(10, 1))], folder, await leave(), stop: cancel.future);
    expect((r.single.ok, r.single.left), (false, true));
    expect(names(listed()), {'a'});
  });

  test('notes and items whose full size is only in the backup are refused, and nothing is made for them', () async {
    final data = noise(200000, 1);
    final released = await put('r', 'released.bin', data);
    final note = released.copyWith(id: 'n', title: 'note', content: 'words');
    final s = vault.session!;
    await s.upsertItem(note);
    final macKey = noise(32, 9);
    final mac = await Hmac.sha256().calculateMac(data, secretKey: SecretKeyData(macKey));
    await s.release(
      'r',
      ReleasedRecord(
        manifestId: 'm',
        version: 'v',
        mac: mac.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
        size: data.length,
      ),
      macKey: macKey,
    );
    final r = await provider.exportFiles([released, note, await put('a', 'a', noise(10, 1))], folder, await leave());
    expect([for (final x in r) (x.item.id, x.error.runtimeType)], [
      ('r', NoFileDataException),
      ('n', NoFileDataException),
      ('a', Null),
    ]);
    expect(folder.files.keys, ['a']);
    expect(folder.made, hasLength(1));
  });

  test('the folder is given back when none of the vault\'s copies is in it, and kept while one is', () async {
    final a = await put('a', 'a', noise(10, 1));
    folder.onCheck = (copy) => throw const FileSystemException('taken away');
    await provider.exportFiles([a], folder, await leave());
    expect(listed(), isEmpty);
    expect(folder.releases, 1);

    folder.onCheck = null;
    await provider.exportFiles([a], folder, await leave());
    folder.onCheck = (copy) => throw const FileSystemException('taken away');
    await provider.exportFiles([a], folder, await leave());
    expect(names(listed()), {'a'});
    expect(folder.releases, 1);
  });

  group('the name of a copy', () {
    String one(String title, [Set<String>? taken]) => ExportNames.free(title, taken ?? {});

    test('is the item\'s, without what a file name can\'t hold', () {
      expect(one('Interview 3 (Köln).m4a'), 'Interview 3 (Köln).m4a');
      expect(one('a/b\\c:d*e?f"g<h>i|j.txt'), 'a_b_c_d_e_f_g_h_i_j.txt');
      expect(one('line\nbreak\x00\x7f.txt'), 'line_break__.txt');
      expect(one('../../etc'), '_.._.._etc');
      expect(one('.hidden'), '_.hidden');
      expect(one('ends with dots.. '), 'ends with dots');
      expect(one('  '), 'file');
      expect(one('...'), 'file');
    });

    test('is new in the folder, whatever the case, and keeps its ending', () {
      final taken = {'a.jpg', 'a (2).jpg'};
      expect(one('A.jpg', taken), 'A (3).jpg');
      expect(one('a.JPG', taken), 'a (4).JPG');
      expect(one('no ending', taken), 'no ending');
      expect(one('no ending', taken), 'no ending (2)');
    });

    test('fits: 255 bytes at most, no character cut in two', () {
      for (final long in ['x' * 400, 'ü' * 200, '😀' * 100]) {
        final taken = <String>{};
        for (var i = 0; i < 3; i++) {
          final name = one('$long.jpeg', taken);
          expect(name, endsWith('.jpeg'));
          expect(utf8.encode(name).length, lessThanOrEqualTo(255));
          expect(name, isNot(contains('\uFFFD')));
        }
        expect(taken, hasLength(3));
      }
    });
  });

  group('a folder picked on the phone', () {
    const ch = MethodChannel('app.media/out');
    late List<MethodCall> calls;
    late Map<String, Object? Function(MethodCall)> answers;
    const tree = 'content://com.android.externalstorage.documents/tree/primary%3ADownload';
    const doc = '$tree/document/primary%3ADownload%2Fa.jpg';

    setUp(() {
      calls = [];
      answers = {
        'createIn': (_) => {'uri': doc, 'name': 'a (1).jpg'},
        'open': (_) => 7,
        'closeChecked': (_) => true,
        'discard': (_) => true,
      };
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (c) async {
        calls.add(c);
        return answers[c.method]?.call(c);
      });
    });
    tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null));

    test('the copy is listed where, and as what, Android made it', () async {
      final copy = const SafExportFolder(tree).copy('a.jpg');
      await copy.create();
      expect(copy.made, (location: doc, name: 'a (1).jpg'));
      expect(SafExportFolder.of(doc), tree);
      expect(doc, startsWith('$tree/'));
      expect(SafExportFolder.of('content://com.android.providers.downloads.documents/document/12'), isNull);
    });

    test('a copy the phone finds different fails', () async {
      answers['closeChecked'] = (_) => false;
      final copy = const SafExportFolder(tree).copy('a.jpg');
      await copy.create();
      await copy.open();
      await copy.write(Uint8List(3));
      await expectLater(copy.close(), throwsA(isA<ExportDiffers>()));
      await copy.discard();
      expect(copy.removed, isTrue);
    });

    test('stopped: nothing more is written, and the reading back is ended', () async {
      final copy = const SafExportFolder(tree).copy('a.jpg');
      await copy.create();
      await copy.open();
      copy.stop();
      expect(calls.last.method, 'stopCheck');
      expect(() => copy.write(Uint8List(3)), throwsA(isA<ExportStopped>()));
      await expectLater(copy.close(), throwsA(isA<ExportStopped>()));
      expect(calls.map((c) => c.method), isNot(contains('write')));
      expect(calls.map((c) => c.method), isNot(contains('closeChecked')));
    });

    test('is let go once none of the copies still listed is in it', () async {
      ExportRecord at(String location) => ExportRecord(id: location, location: location, title: '', at: DateTime(2026), size: 0);
      await SafExportFolder.releaseIfEmpty(doc, [at('$tree/document/primary%3ADownload%2Fb.jpg')]);
      await SafExportFolder.releaseIfEmpty('content://x/document/1', []);
      expect(calls, isEmpty);
      await SafExportFolder.releaseIfEmpty(doc, [at('content://x/tree/other/document/1')]);
      expect(calls.single.method, 'releaseFolder');
      expect(calls.single.arguments, {'folder': tree});
    });
  });
}
