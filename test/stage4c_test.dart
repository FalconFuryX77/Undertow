// Stage 4c groundwork: a file entry whose key is missing is never read as
// empty, and a reader that holds an entry keeps working when the file
// moves inside the container.

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';
import 'package:gesture_unlock/viewers/vault_media_server.dart';

import 'support/pins.dart';

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

VaultItem item(String id, String title, String mime, VaultCategory c) => VaultItem(
      id: id,
      title: title,
      category: c,
      mimeType: mime,
      fileSizeBytes: 0,
      createdAt: DateTime(2026, 12, 1),
      updatedAt: DateTime(2026, 12, 1),
    );

void main() {
  late Directory tmp;
  late VaultCrypto crypto;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('stage4c');
    crypto = VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 16);
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<VaultSession> newVault() =>
      VaultContainer.create(File('${tmp.path}/c.bin'), crypto, pin: pb('482913'), initialChunks: 64);

  group('a file entry whose key is missing', () {
    test('is a file, not a note; a note is a note', () async {
      final s = await newVault();
      final data = noise(70000, 1);
      final e = await s.importBytes(data, item('f', 'f.jpg', 'image/jpeg', VaultCategory.image));
      await s.upsertItem(item('n', 'Note', 'text/plain', VaultCategory.note).copyWith(content: 'hello'));
      expect(e.isFile, isTrue);
      expect(e.missingFileData, isFalse);
      expect(s.entryById('n')!.isNote, isTrue);
      expect(s.entryById('n')!.missingFileData, isFalse);
      await s.debugPutEntry(IndexEntry(item: e.item, byteLength: e.byteLength));
      final keyless = s.entryById('f')!;
      expect(keyless.isFile, isTrue);
      expect(keyless.missingFileData, isTrue);
      await s.close();
    });

    test('is refused by read, readRange, readAll and export, never read as empty', () async {
      final s = await newVault();
      final e = await s.importBytes(noise(70000, 2), item('f', 'f.jpg', 'image/jpeg', VaultCategory.image));
      await s.debugPutEntry(IndexEntry(item: e.item, byteLength: e.byteLength));
      final keyless = s.entryById('f')!;

      await expectLater(s.read(keyless).toList(), throwsA(isA<NoFileDataException>()));
      await expectLater(s.readAll(keyless), throwsA(isA<NoFileDataException>()));
      await expectLater(s.readRange(keyless, 0, 10), throwsA(isA<NoFileDataException>()));

      final out = File('${tmp.path}/export.jpg');
      var listed = false;
      await expectLater(
        s.exportTo(keyless, FileExportSink(out), before: () async => listed = true),
        throwsA(isA<NoFileDataException>()),
      );
      expect(out.existsSync(), isFalse, reason: 'no empty copy is written');
      expect(listed, isFalse, reason: 'nothing is listed as exported');
      await s.close();
    });
  });

  group('a reader holding an entry while the file moves', () {
    // Setting up a decoy moves the vault's files to the top of the file
    // and overwrites their old chunks. A viewer, an export or a preview
    // that was handed the entry before must still read the right bytes.
    test('a media stream, a read and an export opened before the move still read the file', () async {
      final s = await newVault();
      final data = noise(5 * 65508 + 1234, 3);
      final stale = await s.importBytes(data, item('v', 'clip.mp4', 'video/mp4', VaultCategory.video));
      final before = stale.extents.expand((x) => x.chunks).toSet();

      final media = await VaultMediaServer.start(
        length: stale.byteLength,
        contentType: 'video/mp4',
        extension: 'mp4',
        read: (o, l) => s.readRange(stale, o, l),
      );
      final client = HttpClient();
      Future<Uint8List> get(int from, int to) async {
        final req = await client.getUrl(media.uri);
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$from-$to');
        final res = await req.close();
        final b = BytesBuilder(copy: false);
        await for (final part in res) {
          b.add(part);
        }
        return b.takeBytes();
      }

      try {
        expect(await get(0, 99), data.sublist(0, 100));

        await s.createDecoy(pin: pb('111222'));
        final moved = s.entryById('v')!;
        final after = moved.extents.expand((x) => x.chunks).toSet();
        expect(after.intersection(before), isEmpty, reason: 'the test only means something if the file really moved');

        // Still the same bytes, through the entry handed out before.
        expect(await get(70000, 200000), data.sublist(70000, 200001));
        expect(await s.readRange(stale, data.length - 50, 50), data.sublist(data.length - 50));
        final whole = BytesBuilder(copy: false);
        await for (final part in s.read(stale)) {
          whole.add(part);
        }
        expect(whole.takeBytes(), data);
        final out = File('${tmp.path}/export.mp4');
        await s.exportTo(stale, FileExportSink(out));
        expect(out.readAsBytesSync(), data);
      } finally {
        client.close(force: true);
        await media.close();
        await s.close();
      }
    });

    test('an item edited or deleted meanwhile fails the read instead of returning other bytes', () async {
      final s = await newVault();
      final a = await s.importBytes(noise(1000, 4), item('t', 'a.txt', 'text/plain', VaultCategory.document));
      await s.replaceContent('t', noise(1000, 5), a.item);
      await expectLater(s.readRange(a, 0, 10), throwsA(isA<StateError>()));
      final b = s.entryById('t')!;
      await s.delete('t');
      await expectLater(s.readAll(b), throwsA(isA<StateError>()));
      await s.close();
    });
  });
}
