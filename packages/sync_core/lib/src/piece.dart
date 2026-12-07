import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'crypto.dart';
import 'crypto.dart' as c;
import 'keys.dart';
import 'sealed.dart';

/// Padmé padding (Nikitin et al., 2019): pads length L so the result leaks
/// O(log log L) bits about L, with at most ~12% overhead.
int padme(int length) {
  if (length < 2) return length;
  final e = length.bitLength - 1; // floor(log2 L)
  final s = e.bitLength; // floor(log2 e) + 1
  final lastBits = e - s;
  final mask = (1 << lastBits) - 1;
  return (length + mask) & ~mask;
}

/// The padded size of a piece's data (Stage 4b, docs/SYNC_DESIGN.md §4):
/// one of few sizes, so a piece's size says little about what it holds.
///
/// * up to 4 KiB: 4 KiB;
/// * up to 64 KiB: the next power of two (8, 16, 32, 64 KiB);
/// * above: four sizes per doubling, 1, 1.25, 1.5 and 1.75 times a power of
///   two (80, 96, 112, 128, 160, ... KiB), at most 25% more.
///
/// That is 21 sizes up to the largest piece (1 MiB).
int pieceBucket(int length) {
  const small = 4 * 1024;
  const pow2Up = 64 * 1024;
  if (length <= small) return small;
  if (length <= pow2Up) return 1 << (length - 1).bitLength;
  final e = (length - 1).bitLength - 1; // 2^e < length <= 2^(e+1)
  final step = 1 << (e - 2);
  return (length + step - 1) ~/ step * step;
}

/// Encodes pieces: name, padding, encryption. See docs/SYNC_DESIGN.md §4.
///
/// Inside the encryption: `codec(1) ‖ length(4) ‖ data ‖ zeros`. Since
/// Stage 4b data is never compressed (compression made a piece's size
/// depend on what it said: text against media, and more) and the data is
/// padded to [pieceBucket]. Pieces sealed before (deflate for text,
/// Padmé padding) still open: the header says how to read them, and
/// [sealV1] reproduces them exactly so they are recognised as genuine.
class PieceCodec {
  static const int codecNone = 0;

  /// Raw deflate: written before Stage 4b, read forever.
  static const int codecDeflate = 1;
  static const int _header = 5; // codec(1) ‖ length(4)

  final SyncKeys keys;

  /// Sealed mode, on the phone: content pieces are sealed to this reader
  /// public key (docs/SEALED_DESIGN.md §4.2) instead of under `K_piece`.
  /// Manifests stay under `K_manifest`.
  final Uint8List? sealTo;

  /// The reader program: the private keys it opens sealed pieces with.
  final List<ReaderKeyPair> readers;

  PieceCodec(this.keys, {this.sealTo, this.readers = const []});

  bool get sealed => sealTo != null;

  /// `HMAC-SHA256(K_id, plaintext)` as hex: the server can't compute names
  /// for content it wants to look for.
  Future<String> idFor(List<int> plain) async => hex(await hmacSha256(keys.id, plain));

  /// Seals [plain] under its name [id]: uncompressed, padded to its bucket.
  Future<Uint8List> seal(String id, Uint8List plain, {bool manifest = false}) async {
    final to = sealTo;
    if (to != null && !manifest) {
      final inner = Uint8List(_header + sealedDataSize(plain.length));
      inner[0] = codecNone;
      ByteData.sublistView(inner).setUint32(1, plain.length);
      inner.setRange(_header, _header + plain.length, plain);
      return sealBox(keys: keys, readerPublic: to, aad: sealedPieceAad(id), label: 'piece', inner: inner);
    }
    final inner = Uint8List(_header + pieceBucket(plain.length));
    inner[0] = codecNone;
    ByteData.sublistView(inner).setUint32(1, plain.length);
    inner.setRange(_header, _header + plain.length, plain);
    return _sealInner(id, inner, manifest);
  }

  /// Seals as the code before Stage 4b did (optional deflate, Padmé), byte
  /// for byte: only to recognise pieces it stored (see SyncEngine).
  Future<Uint8List> sealV1(String id, Uint8List plain, {bool compress = false, bool manifest = false}) async {
    var codec = codecNone;
    var body = plain;
    if (compress && plain.isNotEmpty) {
      final z = Uint8List.fromList(ZLibCodec(raw: true, level: 6).encode(plain));
      // It kept it only if it saved at least 10%.
      if (z.length <= plain.length * 0.9) {
        codec = codecDeflate;
        body = z;
      }
    }
    final inner = Uint8List(padme(_header + body.length));
    inner[0] = codec;
    ByteData.sublistView(inner).setUint32(1, body.length);
    inner.setRange(_header, _header + body.length, body);
    return _sealInner(id, inner, manifest);
  }

  Future<Uint8List> _sealInner(String id, Uint8List inner, bool manifest) async {
    // Deterministic, SIV-style nonce: a keyed hash of the AAD *and the exact
    // bytes being encrypted* (after padding). Sealing the same input again
    // gives identical ciphertext, so an interrupted upload resumes
    // byte-for-byte even after a restart. Any difference in the input (other
    // content, or the same content sealed another way) gives a different
    // nonce, so a nonce is never reused for different plaintext.
    final aad = _aad(id, manifest);
    final nonce = (await hmacSha256(keys.nonce, [...aad, ...await sha256(inner)])).sublist(0, 12);
    return c.seal(manifest ? keys.manifest : keys.piece, inner, aad, nonce: nonce);
  }

  /// Opens a piece or manifest. With [readers], a content piece sealed to
  /// one of them is opened first; otherwise (and on the phone, always) as
  /// a non-sealed piece, so a phone can't open a sealed piece.
  Future<Uint8List> open(String id, Uint8List sealed, {bool manifest = false}) async {
    if (!manifest && readers.isNotEmpty) {
      try {
        final inner = await openBox(keys: keys, readers: readers, aad: sealedPieceAad(id), label: 'piece', sealed: sealed);
        return _unpack(id, inner);
      } on IntegrityException {
        // Not sealed to a key held here: perhaps a piece from before
        // sealed mode.
      }
    }
    final inner = await c.open(manifest ? keys.manifest : keys.piece, sealed, _aad(id, manifest));
    return _unpack(id, inner);
  }

  Future<Uint8List> _unpack(String id, Uint8List inner) async {
    if (inner.length < _header) throw IntegrityException('piece too short');
    final codec = inner[0];
    final len = ByteData.sublistView(inner).getUint32(1);
    if (_header + len > inner.length) throw IntegrityException('bad piece length');
    final body = Uint8List.sublistView(inner, _header, _header + len);
    final plain = switch (codec) {
      codecNone => Uint8List.fromList(body),
      codecDeflate => Uint8List.fromList(ZLibCodec(raw: true).decode(body)),
      _ => throw IntegrityException('unknown codec $codec'),
    };
    // The name commits to the content: check it, so a valid ciphertext of
    // *other* content stored under this name is still caught.
    if (await idFor(plain) != id) throw IntegrityException('piece content does not match its name');
    return plain;
  }

  static List<int> _aad(String id, bool manifest) => utf8.encode('${manifest ? 'manifest' : 'piece'}:$id');
}
