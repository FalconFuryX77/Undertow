import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

void main() {
  late SyncKeys keys;
  setUpAll(() async => keys = await SyncKeys.derive(Uint8List(32)));

  group('Padmé', () {
    test('known values and bounds', () {
      expect(padme(0), 0);
      expect(padme(1), 1);
      expect(padme(9), 10);
      expect(padme(1000), 1024);
      for (final l in [100, 5000, 65541, 262149, 1048581, 3000000]) {
        final p = padme(l);
        expect(p, greaterThanOrEqualTo(l));
        expect((p - l) / l, lessThan(0.12), reason: 'overhead for $l');
      }
    });

    test('collapses many lengths onto few sizes', () {
      final sizes = {for (var l = 262144; l < 262144 + 20000; l++) padme(l)};
      expect(sizes.length, lessThan(5));
    });
  });

  group('keyed content-defined chunking', () {
    test('respects min/max and covers the input exactly', () async {
      final c = await Chunker.keyed(keys.cdc);
      final data = noise(5 * 1024 * 1024, 1);
      final refs = c.chunkBytes(data);
      var pos = 0;
      for (final (i, r) in refs.indexed) {
        expect(r.offset, pos);
        if (i < refs.length - 1) {
          expect(r.length, inInclusiveRange(c.minSize, c.maxSize));
        }
        pos += r.length;
      }
      expect(pos, data.length);
      final avg = data.length / refs.length;
      expect(avg, inInclusiveRange(150 * 1024, 450 * 1024), reason: 'average near 256 KiB');
    });

    test('an insertion near the start leaves later pieces identical (dedup)', () async {
      final c = await Chunker.keyed(keys.cdc);
      final data = noise(4 * 1024 * 1024, 2);
      final edited = Uint8List.fromList([...data.sublist(0, 1000), ...noise(777, 3), ...data.sublist(1000)]);
      List<String> cuts(Uint8List d) => [for (final r in c.chunkBytes(d)) '${d.length - r.offset}:${r.length}'];
      final a = cuts(data).toSet();
      final b = cuts(edited);
      final shared = b.where(a.contains).length;
      expect(shared, greaterThanOrEqualTo(b.length - 2), reason: 'only the edited piece(s) change');
    });

    test('different keys give different boundaries for the same content', () async {
      final other = await SyncKeys.derive(Uint8List(32)..[0] = 1);
      final c1 = await Chunker.keyed(keys.cdc);
      final c2 = await Chunker.keyed(other.cdc);
      final data = noise(3 * 1024 * 1024, 4);
      expect(c1.chunkBytes(data).map((r) => r.length).toList(), isNot(c2.chunkBytes(data).map((r) => r.length).toList()));
    });
  });

  group('pieces', () {
    test('round trip; text is no longer compressed (Stage 4b)', () async {
      final codec = PieceCodec(keys);
      final text = Uint8List.fromList(List.filled(100000, 65));
      final id = await codec.idFor(text);
      final sealed = await codec.seal(id, text);
      // Compressed, this would be a few hundred bytes: its size would say
      // "repetitive text". Now it is the size of any 100 kB piece.
      expect(sealed.length, 5 + pieceBucket(text.length) + 28);
      expect(sealed.length, 5 + pieceBucket(noise(100000, 9).length) + 28);
      expect(await codec.open(id, sealed), text);
    });

    test('pieces sealed before Stage 4b (deflate, Padme) still open', () async {
      final codec = PieceCodec(keys);
      final text = Uint8List.fromList(List.filled(100000, 65));
      final id = await codec.idFor(text);
      final packed = await codec.sealV1(id, text, compress: true);
      final plain = await codec.sealV1(id, text);
      expect(packed.length, lessThan(2000));
      expect(plain.length, padme(5 + text.length) + 28);
      expect(await codec.open(id, packed), text);
      expect(await codec.open(id, plain), text);
      final m = Uint8List.fromList(List.filled(3000, 66));
      final mid = await codec.idFor(m);
      expect(await codec.open(mid, await codec.sealV1(mid, m, compress: true, manifest: true), manifest: true), m);
    });

    test('padded sizes fall into few buckets', () {
      final sizes = <int>{};
      for (var l = 0; l <= 1024 * 1024; l += 97) {
        final b = pieceBucket(l);
        expect(b, greaterThanOrEqualTo(l));
        if (l > 4096) expect(b / l, lessThanOrEqualTo(l <= 64 * 1024 ? 2.0 : 1.25), reason: 'overhead for $l');
        sizes.add(b);
      }
      sizes.add(pieceBucket(1024 * 1024));
      expect(sizes, hasLength(21));
      expect(pieceBucket(0), 4096);
      expect(pieceBucket(4097), 8192);
      expect(pieceBucket(64 * 1024 + 1), 80 * 1024);
      expect(pieceBucket(1024 * 1024), 1024 * 1024, reason: 'the largest piece is not padded past the server limit');
      // Padme gave a quarter-megabyte piece one of 32 sizes per doubling:
      // its size to about 3%. Here, one of 4.
      final quarter = {for (var l = 262145; l <= 524288; l++) pieceBucket(l)};
      expect(quarter, hasLength(4));
    });

    test('tampering, wrong name and swapped pieces are refused', () async {
      final codec = PieceCodec(keys);
      final a = noise(1000, 6), b = noise(1000, 7);
      final ida = await codec.idFor(a), idb = await codec.idFor(b);
      final sa = await codec.seal(ida, a);
      final sb = await codec.seal(idb, b);
      final flipped = Uint8List.fromList(sa)..[40] ^= 1;
      await expectLater(codec.open(ida, flipped), throwsA(isA<IntegrityException>()));
      await expectLater(codec.open(ida, sb), throwsA(isA<IntegrityException>()), reason: 'server serves B under A\'s name');
      await expectLater(codec.open(ida, sa, manifest: true), throwsA(isA<IntegrityException>()));
    });

    test('sealing is deterministic for identical input (resumable), distinct otherwise', () async {
      final codec = PieceCodec(keys);
      final text = Uint8List.fromList(List.filled(20000, 66));
      final id = await codec.idFor(text);
      expect(await codec.seal(id, text), await codec.seal(id, text));
      final now = await codec.seal(id, text);
      final plain = await codec.sealV1(id, text);
      final packed = await codec.sealV1(id, text, compress: true);
      // Same content, different encoding: must not share a nonce.
      expect(plain.sublist(0, 12), isNot(packed.sublist(0, 12)));
      expect(now.sublist(0, 12), isNot(plain.sublist(0, 12)));
    });

    test('names are keyed: another account cannot compute them', () async {
      final other = PieceCodec(await SyncKeys.derive(Uint8List(32)..[5] = 9));
      final data = noise(100, 8);
      expect(await PieceCodec(keys).idFor(data), isNot(await other.idFor(data)));
    });
  });

  group('log chains', () {
    Future<List<({int seq, String device, int counter, Uint8List record})>> chain(int n) async {
      final sealer = LogSealer(keys);
      final st = ChainState();
      final out = <({int seq, String device, int counter, Uint8List record})>[];
      for (var i = 0; i < n; i++) {
        final (c, rec) = await sealer.next('devA', st, [LogOp.put(file: 'f$i', version: 'v$i', manifestId: 'm$i')]);
        out.add((seq: i + 1, device: 'devA', counter: c, record: rec));
      }
      return out;
    }

    test('a complete chain verifies', () async {
      expect((await verifyLog(LogSealer(keys), await chain(5))).length, 5);
    });

    test('a dropped record is detected', () async {
      final c = await chain(5)..removeAt(2);
      await expectLater(verifyLog(LogSealer(keys), c), throwsA(isA<IntegrityException>()));
    });

    test('reordered records are detected', () async {
      final c = await chain(4);
      final swapped = [c[0], c[2], c[1], c[3]];
      await expectLater(verifyLog(LogSealer(keys), swapped), throwsA(isA<IntegrityException>()));
    });

    test('a record moved to another device or counter is never taken as genuine', () async {
      final c = await chain(2);
      // Relabelled by the server: it no longer opens, so nothing in it is
      // used, and it is reported as unreadable.
      final moved = [(seq: 1, device: 'devB', counter: 1, record: c[0].record)];
      final unreadable = <({String device, int counter})>[];
      expect(await verifyLog(LogSealer(keys), moved, unreadableOut: unreadable), isEmpty);
      expect(unreadable.single, (device: 'devB', counter: 1));
      // Moved to another place in its own chain: the counters no longer run.
      final shifted = [(seq: 1, device: c[1].device, counter: 2, record: c[1].record)];
      await expectLater(verifyLog(LogSealer(keys), shifted), throwsA(isA<IntegrityException>()));
    });
  });

  test('derived keys are unchanged by the explicit zero salt (RFC 5869)', () async {
    // Keys derived before the Android fix must stay valid. This is the
    // well-known value for these inputs with an absent salt.
    final srk = Uint8List.fromList(List.generate(32, (i) => i));
    final a = await SyncKeys.derive(srk);
    final b = await SyncKeys.derive(srk);
    expect(a.id, b.id);
    // Independent check: HKDF-SHA256(ikm, salt = 32 zero bytes, info) computed with the raw primitives.
    final viaHmac = await hkdfReference(srk, 'sync/id/e0');
    expect(a.id, viaHmac);
  });

  group('recovery', () {
    test('escrow slot unwraps only with the right secret', () async {
      final rs = randomBytes(32);
      final rk = await RecoveryKeys.fromSecret(rs);
      final srk = randomBytes(32);
      final slot = await rk.wrapSrk(srk, 3);
      expect(slot.length, 128);
      final back = await rk.unwrapSrk(slot);
      expect(back!.$1, srk);
      expect(back.$2, 3);
      expect(await (await RecoveryKeys.fromSecret(randomBytes(32))).unwrapSrk(slot), isNull);
      expect(await rk.unwrapSrk(randomBytes(128)), isNull);
    });

    test('recovery keys are deterministic from the secret', () async {
      final rs = randomBytes(32);
      expect((await RecoveryKeys.fromSecret(rs)).publicKey, (await RecoveryKeys.fromSecret(rs)).publicKey);
    });
  });
}

/// HKDF-SHA256 with an absent salt, written out from RFC 5869 using plain
/// HMAC with an EMPTY key for the extract step (pure Dart accepts that).
Future<Uint8List> hkdfReference(List<int> ikm, String info) async {
  final hmac = Hmac.sha256();
  final prk = (await hmac.calculateMac(ikm, secretKey: SecretKeyData(const []))).bytes;
  final okm = (await hmac.calculateMac([...info.codeUnits, 1], secretKey: SecretKeyData(prk))).bytes;
  return Uint8List.fromList(okm);
}
