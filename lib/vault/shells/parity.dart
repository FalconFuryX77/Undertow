import 'dart:typed_data';

/// Dual parity over GF(2⁸) (docs/SHELLS_DESIGN.md §4): the RAID-6
/// Reed-Solomon construction, polynomial 0x11D, generator g = 2.
///
/// For data pieces `D0 … Dm-1` and every byte offset:
///   P = D0 ⊕ D1 ⊕ … ⊕ Dm-1
///   Q = g⁰·D0 ⊕ g¹·D1 ⊕ … ⊕ gᵐ⁻¹·Dm-1
/// Any two of the m + 2 pieces can be rebuilt from the others.
class Gf256 {
  Gf256._();

  static final Uint8List exp = _exp();
  static final Uint8List log = _log();

  static Uint8List _exp() {
    final e = Uint8List(512);
    var x = 1;
    for (var i = 0; i < 255; i++) {
      e[i] = x;
      x <<= 1;
      if (x & 0x100 != 0) x ^= 0x11D;
    }
    for (var i = 255; i < 512; i++) {
      e[i] = e[i - 255];
    }
    return e;
  }

  static Uint8List _log() {
    final l = Uint8List(256);
    for (var i = 0; i < 255; i++) {
      l[exp[i]] = i;
    }
    return l;
  }

  static int mul(int a, int b) => (a == 0 || b == 0) ? 0 : exp[log[a] + log[b]];

  static int div(int a, int b) {
    if (b == 0) throw ArgumentError('division by zero');
    if (a == 0) return 0;
    return exp[(log[a] + 255 - log[b]) % 255];
  }

  /// gʲ
  static int pow2(int j) => exp[j % 255];

  /// A table of `c·x` for every x.
  static Uint8List table(int c) {
    final t = Uint8List(256);
    for (var x = 1; x < 256; x++) {
      t[x] = mul(c, x);
    }
    return t;
  }
}

/// Parity arithmetic on byte buffers. Pieces may have different lengths: a
/// piece shorter than an offset counts as zeros there (pass `null` for a
/// piece that has nothing in the range).
class DualParity {
  DualParity._();

  /// The most data pieces: their coefficients gʲ must all differ.
  static const int maxData = 253;

  static final List<Uint8List?> _tables = List.filled(256, null);
  static Uint8List _t(int c) => _tables[c] ??= Gf256.table(c);

  /// `dst ⊕= src` (lengths equal, or src shorter: zeros beyond).
  static void xorInto(Uint8List dst, Uint8List src) {
    final n = src.length < dst.length ? src.length : dst.length;
    var i = 0;
    if (dst.offsetInBytes % 8 == 0 && src.offsetInBytes % 8 == 0) {
      final w = n ~/ 8;
      final d = dst.buffer.asUint64List(dst.offsetInBytes, w);
      final s = src.buffer.asUint64List(src.offsetInBytes, w);
      for (var k = 0; k < w; k++) {
        d[k] ^= s[k];
      }
      i = w * 8;
    }
    for (; i < n; i++) {
      dst[i] ^= src[i];
    }
  }

  /// `dst ⊕= gʲ·src`.
  static void mulXorInto(Uint8List dst, Uint8List src, int j) {
    final t = _t(Gf256.pow2(j));
    final n = src.length < dst.length ? src.length : dst.length;
    for (var i = 0; i < n; i++) {
      dst[i] ^= t[src[i]];
    }
  }

  /// `buf = c·buf` in place.
  static void scale(Uint8List buf, int c) {
    final t = _t(c);
    for (var i = 0; i < buf.length; i++) {
      buf[i] = t[buf[i]];
    }
  }

  /// P and Q of [data] (each null or up to [length] bytes) over [length] bytes.
  static (Uint8List, Uint8List) encode(List<Uint8List?> data, int length) {
    if (data.length > maxData) throw ArgumentError('too many data pieces');
    final p = Uint8List(length);
    final q = Uint8List(length);
    for (var j = 0; j < data.length; j++) {
      final d = data[j];
      if (d == null) continue;
      xorInto(p, d);
      mulXorInto(q, d, j);
    }
    return (p, q);
  }

  /// Rebuilds what is missing over [length] bytes. [data] has one entry per
  /// data piece: its bytes, or null if lost; [p] and [q] likewise. At most
  /// two of all of them may be null. Returns the data pieces, all filled in.
  /// (A lost P or Q is not returned: compute it again with [encode].)
  static List<Uint8List> rebuild(List<Uint8List?> data, Uint8List? p, Uint8List? q, int length) {
    final lost = [for (var j = 0; j < data.length; j++) if (data[j] == null) j];
    final missing = lost.length + (p == null ? 1 : 0) + (q == null ? 1 : 0);
    if (missing > 2) throw StateError('more than two pieces lost');
    Uint8List full(Uint8List? b) {
      if (b != null && b.length == length) return b;
      final out = Uint8List(length);
      if (b != null) out.setRange(0, b.length < length ? b.length : length, b);
      return out;
    }

    final out = [for (final d in data) d == null ? null : full(d)];
    if (lost.isEmpty) return out.cast<Uint8List>();
    if (lost.length == 1) {
      final x = lost.single;
      if (p != null) {
        // D_x = P ⊕ (every other data piece)
        final r = Uint8List.fromList(full(p));
        for (var j = 0; j < out.length; j++) {
          if (j != x) xorInto(r, out[j]!);
        }
        out[x] = r;
      } else {
        // P lost too: D_x = (Q ⊕ Σ gʲ·D_j) / gˣ
        final r = Uint8List.fromList(full(q));
        for (var j = 0; j < out.length; j++) {
          if (j != x) mulXorInto(r, out[j]!, j);
        }
        scale(r, Gf256.div(1, Gf256.pow2(x)));
        out[x] = r;
      }
      return out.cast<Uint8List>();
    }
    // Two data pieces lost: P and Q both present.
    final x = lost[0], y = lost[1];
    final pxy = Uint8List.fromList(full(p)); // D_x ⊕ D_y
    final qxy = Uint8List.fromList(full(q)); // gˣ·D_x ⊕ gʸ·D_y
    for (var j = 0; j < out.length; j++) {
      if (j == x || j == y) continue;
      xorInto(pxy, out[j]!);
      mulXorInto(qxy, out[j]!, j);
    }
    // D_x = (Qxy ⊕ gʸ·Pxy) / (gˣ ⊕ gʸ)
    mulXorInto(qxy, pxy, y);
    scale(qxy, Gf256.div(1, Gf256.pow2(x) ^ Gf256.pow2(y)));
    final dx = qxy;
    xorInto(pxy, dx); // now D_y
    out[x] = dx;
    out[y] = pxy;
    return out.cast<Uint8List>();
  }
}
