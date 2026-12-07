// Stage 4c: releasing an original (the backup holds it) and bringing it
// back, at the container level. A crash at any step leaves the item whole
// or released with a readable kept copy, never neither.

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';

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

final Uint8List macKey = Uint8List.fromList(List.generate(32, (i) => i * 7));

Future<String> macOf(Uint8List data) async {
  final m = await Hmac.sha256().calculateMac(data, secretKey: SecretKeyData(macKey));
  return m.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

Future<ReleasedRecord> recordFor(Uint8List data) async =>
    ReleasedRecord(manifestId: 'm-${data.length}', version: 'v1', mac: await macOf(data), size: data.length);

/// A reader over [data], in pieces of at most [step] bytes.
Future<Uint8List> Function(int) reader(Uint8List data, {int step = 100000}) {
  var at = 0;
  return (n) async {
    final end = min<int>(data.length, at + min<int>(n, step));
    final out = Uint8List.sublistView(data, at, end);
    at = end;
    return out;
  };
}

Future<Uint8List> all(Stream<Uint8List> s) async {
  final b = BytesBuilder(copy: false);
  await for (final p in s) {
    b.add(p);
  }
  return b.takeBytes();
}

void main() {
  late Directory tmp;
  late VaultCrypto crypto;
  late File file;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('release');
    file = File('${tmp.path}/c.bin');
    crypto = VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 16);
  });

  tearDown(() async {
    VaultSession.debugCrashAfter = null;
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<VaultSession> newVault() => VaultContainer.create(file, crypto, pin: pb('482913'), initialChunks: 64);
  Future<VaultSession> open([String pin = '482913']) async =>
      (await VaultContainer(file, crypto).unlockWithPin(pb(pin)))!;

  final original = noise(3 * 65508 + 999, 1);
  final kept = noise(40000, 2);

  test('release keeps the item and its length, drops the original, keeps a readable copy; fetch brings it back', () async {
    var s = await newVault();
    final e = await s.importBytes(original, item('v', 'clip.mp4', 'video/mp4', VaultCategory.video));
    final before = e.extents.expand((x) => x.chunks).toSet();
    final raw0 = file.readAsBytesSync();
    final rl = await recordFor(original);
    final r = await s.release('v', rl, macKey: macKey, preview: KeptCopy.bytes(kept, 'video/mp4'));
    expect(r.isReleased, isTrue);
    expect(r.missingFileData, isTrue, reason: 'every groundwork guard still applies');
    expect(r.isFile, isTrue);
    expect(r.fileKey, isNull);
    expect(r.byteLength, original.length);
    expect(r.item.title, 'clip.mp4');
    expect(r.released!.manifestId, rl.manifestId);
    expect(r.released!.previewMime, 'video/mp4');
    expect(r.extents.expand((x) => x.chunks).toSet().intersection(before), isEmpty);
    await expectLater(s.read(r).toList(), throwsA(isA<NoFileDataException>()));
    await expectLater(s.readRange(r, 0, 10), throwsA(isA<NoFileDataException>()));
    expect(await all(s.readPreview(r)), kept);
    expect(await s.readPreviewRange(r, 100, 50), kept.sublist(100, 150));
    await expectLater(s.release('v', rl, macKey: macKey), throwsA(isA<NoFileDataException>()), reason: 'released already');
    await s.close();

    // Survives a lock; the old chunks hold nothing of the original.
    final raw = file.readAsBytesSync();
    s = await open();
    final again = s.entryById('v')!;
    expect(again.isReleased, isTrue);
    expect(await all(s.readPreview(again)), kept);
    for (final c in before) {
      final at = c * ContainerLayout.chunkSize;
      expect(raw.sublist(at, at + 4096), isNot(raw0.sublist(at, at + 4096)), reason: 'chunk $c was overwritten');
    }

    // Fetched back: whole again, the kept copy gone.
    final back = await s.rematerialize('v', length: original.length, read: reader(original), macKey: macKey);
    expect(back.isReleased, isFalse);
    expect(await s.readAll(back), original);
    await expectLater(s.readPreview(back).toList(), throwsA(isA<NoFileDataException>()));
    await s.close();
    s = await open();
    expect(await s.readAll(s.entryById('v')!), original);
    await s.close();
  });

  test('a fetched copy that is not the original is refused and leaves the item released', () async {
    final s = await newVault();
    await s.importBytes(original, item('v', 'clip.mp4', 'video/mp4', VaultCategory.video));
    await s.release('v', await recordFor(original), macKey: macKey, preview: KeptCopy.bytes(kept, 'video/mp4'));
    final used = s.usedBytes;
    final wrong = Uint8List.fromList(original)..[5000] ^= 1;
    await expectLater(s.rematerialize('v', length: wrong.length, read: reader(wrong), macKey: macKey),
        throwsA(isA<TamperedDataException>()));
    await expectLater(s.rematerialize('v', length: original.length - 1, read: reader(original), macKey: macKey),
        throwsA(isA<TamperedDataException>()));
    await expectLater(
        s.rematerialize('v', length: original.length, read: reader(original), macKey: Uint8List(32)),
        throwsA(isA<TamperedDataException>()),
        reason: 'the MAC is checked, under the backup key');
    final r = s.entryById('v')!;
    expect(r.isReleased, isTrue);
    expect(await all(s.readPreview(r)), kept);
    expect(s.usedBytes, used, reason: 'the refused copy is not kept');
    await s.close();
  });

  test('release checks the content itself: edited after the backup was checked (same length), it is refused', () async {
    var s = await newVault();
    final e = await s.importBytes(original, item('v', 'clip.mp4', 'video/mp4', VaultCategory.video));
    final rl = await recordFor(original); // the backup's proof, for this content
    final edited = Uint8List.fromList(original)..[70000] ^= 0x40;
    await s.replaceContent('v', edited, e.item);
    expect(s.entryById('v')!.byteLength, rl.size, reason: 'same length: only the content tells');
    await expectLater(s.release('v', rl, macKey: macKey, preview: KeptCopy.bytes(kept, 'video/mp4')),
        throwsA(isA<ReleaseRefusedException>()));
    // And with the wrong key for the MAC, even for the right content.
    await expectLater(s.release('v', await recordFor(edited), macKey: Uint8List(32)), throwsA(isA<ReleaseRefusedException>()));
    final used = s.usedBytes;
    expect(s.entryById('v')!.isReleased, isFalse);
    expect(await s.readAll(s.entryById('v')!), edited, reason: 'the item is intact');
    await s.close();
    s = await open();
    expect(await s.readAll(s.entryById('v')!), edited);
    expect(s.usedBytes, used, reason: 'nothing was written for the refused release');
    await s.close();
  });

  test('a released item can be pointed at a newer version of the same original, nothing else', () async {
    var s = await newVault();
    await s.importBytes(original, item('v', 'clip.mp4', 'video/mp4', VaultCategory.video));
    final rl = await recordFor(original);
    final r = await s.release('v', rl, macKey: macKey, preview: KeptCopy.bytes(kept, 'video/mp4'));
    await expectLater(s.replaceReleaseProof('v', manifestId: 'm2', version: 'v2', mac: '00' * 32, size: rl.size),
        throwsA(isA<ArgumentError>()));
    await expectLater(s.replaceReleaseProof('v', manifestId: 'm2', version: 'v2', mac: rl.mac, size: rl.size + 1),
        throwsA(isA<ArgumentError>()));
    await s.replaceReleaseProof('v', manifestId: 'm2', version: 'v2', mac: rl.mac, size: rl.size);
    await s.close();
    s = await open();
    final e = s.entryById('v')!;
    expect((e.released!.manifestId, e.released!.version, e.released!.mac), ('m2', 'v2', rl.mac));
    expect(e.extents, r.extents, reason: 'the kept copy is untouched');
    expect(await all(s.readPreview(e)), kept);
    await s.close();
  });

  test('released without a kept copy; deleting a released item overwrites its kept copy', () async {
    final s = await newVault();
    await s.importBytes(original, item('a', 'a.mp4', 'video/mp4', VaultCategory.video));
    await s.importBytes(original, item('b', 'b.mp4', 'video/mp4', VaultCategory.video));
    final a = await s.release('a', await recordFor(original), macKey: macKey);
    expect(a.extents, isEmpty);
    expect(a.isNote, isFalse);
    expect(a.missingFileData, isTrue);
    await expectLater(s.readPreview(a).toList(), throwsA(isA<NoFileDataException>()));

    final b = await s.release('b', await recordFor(original), macKey: macKey, preview: KeptCopy.bytes(kept, 'video/mp4'));
    final keptChunks = b.extents.expand((x) => x.chunks).toList();
    final raw0 = file.readAsBytesSync();
    await s.delete('b');
    final raw1 = file.readAsBytesSync();
    for (final c in keptChunks) {
      final at = c * ContainerLayout.chunkSize;
      expect(raw1.sublist(at, at + 64), isNot(raw0.sublist(at, at + 64)), reason: 'chunk $c overwritten');
    }
    expect(s.entryById('b'), isNull);
    await s.close();
  });

  test('refused in a session opened by a duress PIN and in one found rolled back', () async {
    var s = await newVault();
    await s.importBytes(original, item('v', 'clip.mp4', 'video/mp4', VaultCategory.video));
    s.rolledBack = true;
    await expectLater(s.release('v', await recordFor(original), macKey: macKey), throwsA(isA<ReleaseRefusedException>()));
    expect(s.entryById('v')!.isReleased, isFalse);
    await s.createDecoy(pin: pb('111222'));
    await s.setDuressPin(pb('999000'));
    await s.close();

    // The duress PIN opens the decoy, in a session that gives nothing up.
    s = await open('999000');
    expect(s.openedByDuress, isTrue);
    await s.importBytes(kept, item('d', 'd.jpg', 'image/jpeg', VaultCategory.image));
    await expectLater(s.release('d', await recordFor(kept), macKey: macKey), throwsA(isA<ReleaseRefusedException>()));
    expect(s.entryById('d')!.isReleased, isFalse);
    await s.close();
    // Opened normally, the same vault may.
    s = await open('111222');
    expect((await s.release('d', await recordFor(kept), macKey: macKey)).isReleased, isTrue);
    await s.close();
  });

  test('inside a decoy, and in a host with a decoy: neither vault loses anything', () async {
    var host = await newVault();
    final h = noise(200000, 3), d = noise(150000, 4), dk = noise(9000, 5), hk = noise(7000, 6);
    await host.importBytes(h, item('h', 'h.mp4', 'video/mp4', VaultCategory.video));
    await host.createDecoy(pin: pb('111222'));
    await host.close();

    var decoy = await open('111222');
    await decoy.importBytes(d, item('d', 'd.mp4', 'video/mp4', VaultCategory.video));
    await decoy.importBytes(noise(80000, 7), item('d2', 'd2.jpg', 'image/jpeg', VaultCategory.image));
    await decoy.release('d', await recordFor(d), macKey: macKey, preview: KeptCopy.bytes(dk, 'video/mp4'));
    await decoy.close();

    host = await open();
    expect(await host.readAll(host.entryById('h')!), h, reason: 'the decoy wrote only in its own space');
    await host.release('h', await recordFor(h), macKey: macKey, preview: KeptCopy.bytes(hk, 'video/mp4'));
    // New files in the host after that must not land on the decoy's kept copy.
    await host.importBytes(noise(300000, 8), item('h2', 'h2.bin', 'application/octet-stream', VaultCategory.document));
    final hostChunks = host.debugChunks;
    await host.close();

    decoy = await open('111222');
    final dr = decoy.entryById('d')!;
    expect(dr.isReleased, isTrue);
    expect(await all(decoy.readPreview(dr)), dk);
    expect(await decoy.readAll(decoy.entryById('d2')!), noise(80000, 7));
    final decoyChunks = decoy.debugChunks.values.expand((v) => v.all).toSet();
    final hostOwn = hostChunks.entries.firstWhere((e) => e.value.all.any((c) => !decoyChunks.contains(c))).value.all;
    expect(hostOwn.toSet().intersection(decoyChunks), isEmpty);
    // Fetched back inside the decoy.
    await decoy.rematerialize('d', length: d.length, read: reader(d), macKey: macKey);
    expect(await decoy.readAll(decoy.entryById('d')!), d);
    await decoy.close();

    host = await open();
    final hr = host.entryById('h')!;
    expect(await all(host.readPreview(hr)), hk);
    expect(host.entryById('h2'), isNotNull);
    await host.close();
  });

  test('setting up a decoy moves a released item\'s kept copy with it, record and all', () async {
    final s = await newVault();
    await s.importBytes(original, item('v', 'clip.mp4', 'video/mp4', VaultCategory.video));
    final r = await s.release('v', await recordFor(original), macKey: macKey, preview: KeptCopy.bytes(kept, 'video/mp4'));
    final before = r.extents.expand((x) => x.chunks).toSet();
    await s.createDecoy(pin: pb('111222'));
    final moved = s.entryById('v')!;
    expect(moved.extents.expand((x) => x.chunks).toSet().intersection(before), isEmpty, reason: 'it really moved');
    expect(moved.released?.manifestId, r.released!.manifestId);
    expect(await all(s.readPreview(moved)), kept);
    expect(await all(s.readPreview(r)), kept, reason: 'a reader holding the old entry follows it');
    await s.close();
  });

  test('a chunk of the kept copy can not pass as the original, nor the reverse', () async {
    final s = await newVault();
    await s.importBytes(original, item('v', 'clip.mp4', 'video/mp4', VaultCategory.video));
    final r = await s.release('v', await recordFor(original), macKey: macKey, preview: KeptCopy.bytes(kept, 'video/mp4'));
    // Pretend the kept copy is the original: same key, same chunks.
    await s.debugPutEntry(IndexEntry(item: r.item, fileKey: r.released!.previewKey, extents: r.extents, byteLength: kept.length));
    await expectLater(s.readAll(s.entryById('v')!), throwsA(isA<TamperedDataException>()));
    await s.close();
  });

  group('a crash at each step leaves the item whole, or released with its kept copy', () {
    for (final (step, released) in [
      ('release-checked', false),
      ('release-preview', false),
      ('release-commit', true),
      ('release-shred', true),
    ]) {
      test('release, crash after $step', () async {
        var s = await newVault();
        await s.importBytes(original, item('v', 'clip.mp4', 'video/mp4', VaultCategory.video));
        VaultSession.debugCrashAfter = step;
        await expectLater(s.release('v', await recordFor(original), macKey: macKey, preview: KeptCopy.bytes(kept, 'video/mp4')),
            throwsA(isA<StateError>()));
        VaultSession.debugCrashAfter = null;
        await s.close();
        s = await open();
        final e = s.entryById('v')!;
        expect(e.isReleased, released);
        if (released) {
          expect(await all(s.readPreview(e)), kept);
          await expectLater(s.readAll(e), throwsA(isA<NoFileDataException>()));
        } else {
          expect(await s.readAll(e), original);
        }
        await s.close();
      });
    }

    for (final (step, whole) in [
      ('remat-write', false),
      ('remat-commit', true),
      ('remat-shred', true),
    ]) {
      test('fetching back, crash after $step', () async {
        var s = await newVault();
        await s.importBytes(original, item('v', 'clip.mp4', 'video/mp4', VaultCategory.video));
        await s.release('v', await recordFor(original), macKey: macKey, preview: KeptCopy.bytes(kept, 'video/mp4'));
        VaultSession.debugCrashAfter = step;
        await expectLater(s.rematerialize('v', length: original.length, read: reader(original), macKey: macKey),
            throwsA(isA<StateError>()));
        VaultSession.debugCrashAfter = null;
        await s.close();
        s = await open();
        final e = s.entryById('v')!;
        expect(e.isReleased, !whole);
        if (whole) {
          expect(await s.readAll(e), original);
        } else {
          expect(await all(s.readPreview(e)), kept);
        }
        await s.close();
      });
    }
  });

  test('the stored entry: what this version and earlier ones read from it', () async {
    final s = await newVault();
    await s.importBytes(original, item('v', 'clip.mp4', 'video/mp4', VaultCategory.video));
    final r = await s.release('v', await recordFor(original), macKey: macKey, preview: KeptCopy.bytes(kept, 'video/mp4'));
    final j = jsonDecode(jsonEncode(r.toJson())) as Map<String, dynamic>;
    expect(j.containsKey('k'), isFalse);
    expect(j['b'], original.length);
    expect((j['x'] as List), isNotEmpty, reason: 'the kept copy\'s chunks, so every allocator keeps them safe');
    expect((j['rl'] as Map)['m'], r.released!.manifestId);
    final back = IndexEntry.fromJson(j);
    expect(back.isReleased, isTrue);
    expect(back.released!.previewKey, r.released!.previewKey);
    // Code without `rl` (bd67138) reads a file entry with no key.
    final older = IndexEntry.fromJson(Map.of(j)..remove('rl'));
    expect(older.isFile, isTrue);
    expect(older.missingFileData, isTrue);
    await s.close();
  });
}
