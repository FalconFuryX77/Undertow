import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/vault/shells/parity.dart';
import 'package:gesture_unlock/vault/shells/piece_sizes.dart';

/// Stage 4e: the parity maths (SHELLS_DESIGN §4) and the split rule (§2.1).
void main() {
  group('GF(256)', () {
    test('every non-zero element has an inverse, and division undoes multiplication', () {
      for (var a = 0; a < 256; a++) {
        for (var b = 1; b < 256; b++) {
          expect(Gf256.div(Gf256.mul(a, b), b), a);
        }
      }
    });

    test('the powers of g are 255 different elements (so every gʲ ⊕ gᵏ is non-zero)', () {
      expect({for (var j = 0; j < 255; j++) Gf256.pow2(j)}.length, 255);
    });
  });

  Uint8List bytes(Random r, int n) => Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));

  group('dual parity', () {
    for (final m in [1, 2, 3, 4, 7]) {
      test('$m data pieces of different lengths: every combination of up to two lost pieces is rebuilt byte for byte', () {
        final r = Random(m);
        const n = 1000;
        // Different lengths: a shorter piece counts as zeros beyond its end.
        final data = [for (var j = 0; j < m; j++) bytes(r, n - 37 * j)];
        final (p, q) = DualParity.encode(data, n);
        final all = m + 2; // data, then P (m), then Q (m + 1)
        var cases = 0;
        for (var a = 0; a < all; a++) {
          for (var b = a; b < all; b++) {
            final lost = {a, b};
            final d = [for (var j = 0; j < m; j++) lost.contains(j) ? null : data[j]];
            final got = DualParity.rebuild(d, lost.contains(m) ? null : p, lost.contains(m + 1) ? null : q, n);
            for (var j = 0; j < m; j++) {
              final want = Uint8List(n)..setRange(0, data[j].length, data[j]);
              expect(got[j], want, reason: 'lost $lost, piece $j');
            }
            final (p2, q2) = DualParity.encode(got, n);
            expect(p2, p, reason: 'P again, lost $lost');
            expect(q2, q, reason: 'Q again, lost $lost');
            cases++;
          }
        }
        expect(cases, all * (all + 1) ~/ 2);
      });
    }

    test('three lost pieces are refused, not guessed', () {
      final r = Random(9);
      final data = [bytes(r, 64), bytes(r, 64), bytes(r, 64)];
      final (p, _) = DualParity.encode(data, 64);
      expect(() => DualParity.rebuild([null, null, data[2]], p, null, 64), throwsStateError);
    });

    test('updating P and Q with the change of one write gives what encoding everything again gives', () {
      final r = Random(3);
      final data = [bytes(r, 500), bytes(r, 500), bytes(r, 500), bytes(r, 500)];
      final (p, q) = DualParity.encode(data, 500);
      for (var round = 0; round < 50; round++) {
        final j = r.nextInt(4);
        final at = r.nextInt(400);
        final fresh = bytes(r, 1 + r.nextInt(99));
        final delta = Uint8List.fromList(fresh);
        DualParity.xorInto(delta, Uint8List.sublistView(data[j], at, at + fresh.length));
        data[j].setRange(at, at + fresh.length, fresh);
        DualParity.xorInto(Uint8List.sublistView(p, at, at + fresh.length), delta);
        DualParity.mulXorInto(Uint8List.sublistView(q, at, at + fresh.length), delta, j);
      }
      final (p2, q2) = DualParity.encode(data, 500);
      expect(p, p2);
      expect(q, q2);
    });
  });

  group('the split rule and the 4 GB cap', () {
    const gb = 1000000000;
    final prod = PieceSizes.production;

    test('production: the cap is at most 4,000,000,000 bytes and the fill is 3 GB', () {
      expect(prod.cap, lessThanOrEqualTo(4 * gb));
      expect(prod.cap % PieceSizes.chunk, 0);
      expect((prod.fill / gb).round(), 3);
    });

    test('7 GB is split as 3 + 3 + 1', () {
      expect([for (final s in prod.split(7 * gb)) (s / gb).round()], [3, 3, 1]);
      expect(prod.split(7 * gb).fold<int>(0, (a, b) => a + b), 7 * gb);
    });

    test('no piece can exceed the cap: every vault size, every piece-size choice', () {
      final r = Random(4);
      for (final choice in PieceSizes.choices) {
        final sizes = choice == null ? prod : prod.withFill(choice);
        for (var k = 0; k < 400; k++) {
          final v = k < 100 ? k * 250 * 1000 * 1000 : r.nextInt(60000) * 1000 * 1000 + r.nextInt(1000000);
          final pieces = sizes.split(v);
          // The main piece is chunk 0 plus the first part; P and Q are as
          // large as the largest data shell.
          final main = PieceSizes.chunk + pieces.first;
          final parity = pieces.length > 1 ? pieces.skip(1).reduce(max) : 0;
          for (final size in [main, ...pieces.skip(1), parity, parity]) {
            expect(size, lessThanOrEqualTo(sizes.cap), reason: 'vault $v, choice $choice');
            expect(size, lessThanOrEqualTo(4 * gb));
          }
          expect(pieces.fold<int>(0, (a, b) => a + b), max(0, v));
          expect(pieces.length, max(1, (v + sizes.fill - 1) ~/ sizes.fill), reason: 'fewest pieces');
        }
      }
    });

    test('a fill that would not leave room under the cap is refused', () {
      expect(() => prod.withFill(4 * gb), throwsArgumentError);
      expect(() => PieceSizes(capBytes: 8 << 20, fillBytes: 8 << 20), throwsArgumentError);
    });

    test('tests and the debug build use a small cap: 8 MiB gives a 6 MiB fill', () {
      final small = PieceSizes(capBytes: 8 << 20);
      expect(small.cap, 8 << 20);
      expect(small.fill, 6 << 20);
    });
  });
}
