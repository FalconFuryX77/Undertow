// Sealed mode, the format (docs/SEALED_DESIGN.md §4): sealed pieces, sealed
// details, the reader-key announcement.
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:sync_core/src/crypto.dart' show sha256;
import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';


void main() {
  late SyncKeys keys;
  late ReaderKeyPair reader;
  late PieceCodec phone, readerCodec, plainCodec;

  setUpAll(() async {
    keys = await SyncKeys.derive(Uint8List(32)..fillRange(0, 32, 7));
    reader = await ReaderKeyPair.fromPrivate(Uint8List(32)..fillRange(0, 32, 9));
    phone = PieceCodec(keys, sealTo: reader.publicKey);
    readerCodec = PieceCodec(keys, readers: [reader]);
    plainCodec = PieceCodec(keys);
  });

  Uint8List bytes(int n, [int seed = 1]) => Uint8List.fromList([for (var i = 0; i < n; i++) (i * 31 + seed) & 0xff]);

  group('fixed vectors (the same on the phone: integration_test/sealed_device_test.dart)', () {
    test('reader key, fingerprint, piece and details', () async {
      final v = await sealedVectors();
      expect(v, expectedSealedVectors);
    });
  });

  group('sealed pieces', () {
    test('sealing twice gives the same bytes (resume, dedup, digest checks)', () async {
      final p = bytes(5000);
      final id = await phone.idFor(p);
      expect(await phone.seal(id, p), await phone.seal(id, p));
    });

    test('the reader opens; a codec with every phone key but no reader key cannot', () async {
      final p = bytes(70000);
      final id = await phone.idFor(p);
      final s = await phone.seal(id, p);
      expect(await readerCodec.open(id, s), p);
      await expectLater(phone.open(id, s), throwsA(isA<IntegrityException>()));
      await expectLater(plainCodec.open(id, s), throwsA(isA<IntegrityException>()));
    });

    test('a reader with another key cannot open it', () async {
      final other = await ReaderKeyPair.generate();
      final p = bytes(100);
      final id = await phone.idFor(p);
      final s = await phone.seal(id, p);
      await expectLater(PieceCodec(keys, readers: [other]).open(id, s), throwsA(isA<IntegrityException>()));
    });

    test('every sealed size is one of the non-sealed sizes, none over 1 MiB of data', () async {
      final plainSizes = <int>{};
      final sealedSizes = <int>{};
      final lengths = <int>[1, 7, 4064, 4065, 4096, 5000, 8160, 8192, 20000, 65504, 65536, 70000, 81920, 100000, 131072, 200000, 262144, 300000, 524288, 700000, 900000, sealedMaxPiece];
      for (final n in lengths) {
        final p = bytes(n);
        final id = await phone.idFor(p);
        sealedSizes.add((await phone.seal(id, p)).length);
      }
      // Every possible non-sealed size, up to the largest piece.
      for (var n = 1; n <= 1024 * 1024; n = n < 4096 ? 4096 : n + 1024) {
        plainSizes.add(12 + 5 + pieceBucket(n) + 16);
      }
      expect(sealedSizes.difference(plainSizes), isEmpty);
      expect(sealedSizes.reduce((a, b) => a > b ? a : b), lessThanOrEqualTo(12 + 5 + 1024 * 1024 + 16));
    });

    test('one flipped bit anywhere is refused', () async {
      final p = bytes(3000);
      final id = await phone.idFor(p);
      final s = await phone.seal(id, p);
      for (final at in [0, 11, 12, 43, 44, 100, s.length - 17, s.length - 1]) {
        final t = Uint8List.fromList(s)..[at] ^= 1;
        await expectLater(readerCodec.open(id, t), throwsA(isA<IntegrityException>()), reason: 'byte $at');
      }
    });

    test('a sealed piece does not open under another name, nor as details', () async {
      final p = bytes(3000);
      final id = await phone.idFor(p);
      final s = await phone.seal(id, p);
      final other = await phone.idFor(bytes(3000, 2));
      await expectLater(readerCodec.open(other, s), throwsA(isA<IntegrityException>()));
      await expectLater(openMeta(keys, [reader], id, 'v', s), throwsA(isA<IntegrityException>()));
    });

    test('a manifest is still sealed under K_manifest, readable by the phone', () async {
      final m = utf8.encode('{"file":"x"}');
      final id = await phone.idFor(m);
      final s = await phone.seal(id, Uint8List.fromList(m), manifest: true);
      expect(await plainCodec.open(id, s, manifest: true), m);
    });

    test('a low-order reader key is refused', () async {
      final p = bytes(10);
      final id = await phone.idFor(p);
      final bad = PieceCodec(keys, sealTo: Uint8List(32)); // u = 0
      await expectLater(bad.seal(id, p), throwsA(isA<IntegrityException>()));
    });
  });

  group('sealed details', () {
    test('open with the reader; bound to file and version; padded', () async {
      final meta = {'title': 'meeting notes.m4a', 'mime': 'audio/mp4', 'tags': ['a']};
      final s = await sealMeta(keys, reader.publicKey, 'f1', 'v1', meta);
      expect(await openMeta(keys, [reader], 'f1', 'v1', s), meta);
      expect(s.length, 12 + 32 + 512 + 16);
      await expectLater(openMeta(keys, [reader], 'f1', 'v2', s), throwsA(isA<IntegrityException>()));
      await expectLater(openMeta(keys, [reader], 'f2', 'v1', s), throwsA(isA<IntegrityException>()));
      expect(utf8.decode(s, allowMalformed: true).contains('meeting'), isFalse);
    });
  });

  group('reader-key announcement', () {
    late SimpleKeyPair recovery;
    late Uint8List recoveryPub;
    const account = '00112233445566778899aabbccddeeff';
    setUpAll(() async {
      recovery = await Ed25519().newKeyPair();
      recoveryPub = Uint8List.fromList((await recovery.extractPublicKey()).bytes);
    });

    test('verifies for its account and key', () async {
      final a = await ReaderAnnouncement.make(key: recovery, account: account, publicKey: reader.publicKey);
      final v = await ReaderAnnouncement.verify(a.bytes, recoveryPublicKey: recoveryPub, account: account);
      expect(v, isNotNull);
      expect(v!.on, isTrue);
      expect(v.publicKey, reader.publicKey);
      final off = await ReaderAnnouncement.make(key: recovery, account: account);
      final vo = await ReaderAnnouncement.verify(off.bytes, recoveryPublicKey: recoveryPub, account: account);
      expect(vo!.on, isFalse);
    });

    test('refused: another signer, another account, any changed byte, dated in the future', () async {
      final a = await ReaderAnnouncement.make(key: recovery, account: account, publicKey: reader.publicKey);
      final other = await Ed25519().newKeyPair();
      final forged = await ReaderAnnouncement.make(key: other, account: account, publicKey: reader.publicKey);
      expect(await ReaderAnnouncement.verify(forged.bytes, recoveryPublicKey: recoveryPub, account: account), isNull);
      expect(await ReaderAnnouncement.verify(a.bytes, recoveryPublicKey: recoveryPub, account: 'ff112233445566778899aabbccddeeff'), isNull);
      for (var i = 0; i < a.bytes.length; i += 7) {
        final t = Uint8List.fromList(a.bytes)..[i] ^= 1;
        expect(await ReaderAnnouncement.verify(t, recoveryPublicKey: recoveryPub, account: account), isNull, reason: 'byte $i');
      }
      final later = await ReaderAnnouncement.make(
          key: recovery, account: account, publicKey: reader.publicKey, now: DateTime.now().add(const Duration(days: 3)));
      expect(await ReaderAnnouncement.verify(later.bytes, recoveryPublicKey: recoveryPub, account: account), isNull);
    });
  });

  test('fingerprint format', () async {
    expect(await readerFingerprint(reader.publicKey), matches(RegExp(r'^[0-9a-f]{4}(-[0-9a-f]{4}){4}$')));
    expect(hex(await sha256(reader.publicKey)), isNot(isEmpty));
  });
}
