import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

import 'crypto.dart' as c;
import 'crypto.dart' show IntegrityException, hex, hkdf, hmacSha256, randomBytes, sha256, unhex;
import 'keys.dart';
import 'piece.dart' show PieceCodec, padme, pieceBucket;

/// Sealed mode: what the phone uploads is sealed to a reader's X25519 public
/// key, so the phone can put material in but cannot read the archive back.
/// See docs/SEALED_DESIGN.md §4.
///
/// The pure-Dart X25519 is used on purpose, on the phone as on the
/// computer, so the two can't differ (the app also registers
/// cryptography_flutter, which may route `X25519()` to platform code).
const DartX25519 _x25519 = DartX25519();

/// Thrown when the content asked for is sealed to a reader key this engine
/// doesn't hold (on the phone: always). Not an [IntegrityException]: nothing
/// is wrong with what the server holds.
class SealedException implements Exception {
  final String message;
  SealedException(this.message);
  @override
  String toString() => 'SealedException: $message';
}

/// The extra bytes a sealed piece carries: its (masked) throwaway public key.
const int sealedOverhead = 32;

/// The largest piece a sealed engine cuts, so that a sealed piece, which
/// carries [sealedOverhead] more bytes, stays within the largest size.
const int sealedMaxPiece = 1024 * 1024 - sealedOverhead;

/// The size a sealed piece's data is padded to: [sealedOverhead] bytes
/// less than the bucket of the data plus that overhead, so a sealed piece
/// has one of the same sizes a non-sealed piece has.
int sealedDataSize(int length) => pieceBucket(length + sealedOverhead) - sealedOverhead;

/// A reader's key pair. Only the reader program holds [privateKey].
class ReaderKeyPair {
  final Uint8List privateKey;
  final Uint8List publicKey;
  ReaderKeyPair._(this.privateKey, this.publicKey);

  static Future<ReaderKeyPair> generate() => fromPrivate(randomBytes(32));

  /// From the 32 bytes of a private key (as written on paper). The bytes
  /// are clamped as X25519 requires, so any 32 bytes give a valid key.
  static Future<ReaderKeyPair> fromPrivate(List<int> seed) async {
    if (seed.length != 32) throw ArgumentError('a reader key is 32 bytes');
    final kp = await _x25519.newKeyPairFromSeed(seed);
    final pub = Uint8List.fromList((await kp.extractPublicKey()).bytes);
    return ReaderKeyPair._(Uint8List.fromList(await kp.extractPrivateKeyBytes()), pub);
  }

  /// Overwrites the private key in memory.
  void wipe() => privateKey.fillRange(0, privateKey.length, 0);
}

/// The fingerprint shown on the phone and by the reader, to compare:
/// the first 10 bytes of SHA-256("undertow/reader-fp/v1" ‖ key), as five
/// groups of four hex digits.
Future<String> readerFingerprint(List<int> publicKey) async {
  final h = await sha256([...utf8.encode('undertow/reader-fp/v1'), ...publicKey]);
  final s = hex(h.sublist(0, 10));
  return [for (var i = 0; i < s.length; i += 4) s.substring(i, i + 4)].join('-');
}

Future<Uint8List> _shared(List<int> privateSeed, List<int> peerPublic) async {
  if (peerPublic.length != 32) throw IntegrityException('a reader key is 32 bytes');
  final kp = await _x25519.newKeyPairFromSeed(privateSeed);
  final z = await _x25519.sharedSecretKey(keyPair: kp, remotePublicKey: SimplePublicKey(peerPublic, type: KeyPairType.x25519));
  final bytes = Uint8List.fromList(await z.extractBytes());
  // A low-order public key gives all zeros: refuse it rather than seal
  // under a key anyone can compute.
  if (bytes.every((b) => b == 0)) throw IntegrityException('the reader key is not a usable X25519 key');
  return bytes;
}

final List<int> _ephTag = utf8.encode('undertow/sealed-eph/v1');
final List<int> _maskTag = utf8.encode('undertow/sealed-mask/v1');

/// The sealed box of docs/SEALED_DESIGN.md §4.2. Deterministic: the same
/// [inner] under the same [aad] and keys gives the same bytes.
///
/// `n ‖ (e_pub XOR mask) ‖ AES-GCM(k, n, inner, aad) ‖ tag`
Future<Uint8List> sealBox({
  required SyncKeys keys,
  required List<int> readerPublic,
  required List<int> aad,
  required String label,
  required Uint8List inner,
}) async {
  final d = await sha256(inner);
  final n = (await hmacSha256(keys.nonce, [...aad, ...d])).sublist(0, 12);
  final eSeed = await hmacSha256(keys.nonce, [..._ephTag, ...aad, ...d]);
  final eph = await _x25519.newKeyPairFromSeed(eSeed);
  final ePub = (await eph.extractPublicKey()).bytes;
  final z = await _shared(eSeed, readerPublic);
  final k = await hkdf(z, 'undertow/sealed/v1 $label', salt: [...ePub, ...readerPublic]);
  final mask = await hmacSha256(keys.mask, [..._maskTag, ...n]);
  final box = await c.seal(k, inner, aad, nonce: n);
  final out = Uint8List(box.length + 32);
  out.setRange(0, 12, n);
  for (var i = 0; i < 32; i++) {
    out[12 + i] = ePub[i] ^ mask[i];
  }
  out.setRange(44, out.length, box, 12);
  return out;
}

/// Opens a [sealBox] with one of [readers]. Throws [IntegrityException]
/// if none opens it.
Future<Uint8List> openBox({
  required SyncKeys keys,
  required List<ReaderKeyPair> readers,
  required List<int> aad,
  required String label,
  required Uint8List sealed,
}) async {
  if (sealed.length < 12 + 32 + 16) throw IntegrityException('sealed box too short');
  final n = sealed.sublist(0, 12);
  final mask = await hmacSha256(keys.mask, [..._maskTag, ...n]);
  final ePub = Uint8List(32);
  for (var i = 0; i < 32; i++) {
    ePub[i] = sealed[12 + i] ^ mask[i];
  }
  final box = Uint8List(sealed.length - 32)
    ..setRange(0, 12, n)
    ..setRange(12, sealed.length - 32, sealed, 44);
  for (final r in readers) {
    try {
      final z = await _shared(r.privateKey, ePub);
      final k = await hkdf(z, 'undertow/sealed/v1 $label', salt: [...ePub, ...r.publicKey]);
      return await c.open(k, box, aad);
    } on IntegrityException {
      continue;
    }
  }
  throw IntegrityException('sealed to no reader key held here');
}

/// The additional data of a sealed content piece. Not "piece:", so a
/// sealed piece can never be read as a non-sealed one or as a manifest.
List<int> sealedPieceAad(String id) => utf8.encode('spiece:$id');

/// The additional data of a manifest's sealed details.
List<int> sealedMetaAad(String file, String version) => utf8.encode('smeta:$file:$version');

/// Seals a file's details (title, type, dates, tags) to the reader:
/// `0x01 ‖ u32 length ‖ JSON ‖ zeros` to a Padmé size of at least 512.
Future<Uint8List> sealMeta(SyncKeys keys, List<int> readerPublic, String file, String version, Map<String, dynamic> meta) async {
  final json = utf8.encode(jsonEncode(meta));
  final size = padme(5 + json.length);
  final inner = Uint8List(size < 512 ? 512 : size);
  inner[0] = 1;
  ByteData.sublistView(inner).setUint32(1, json.length);
  inner.setRange(5, 5 + json.length, json);
  return sealBox(keys: keys, readerPublic: readerPublic, aad: sealedMetaAad(file, version), label: 'meta', inner: inner);
}

/// Opens [sealMeta]'s output with one of [readers].
Future<Map<String, dynamic>> openMeta(SyncKeys keys, List<ReaderKeyPair> readers, String file, String version, Uint8List sealed) async {
  final inner = await openBox(keys: keys, readers: readers, aad: sealedMetaAad(file, version), label: 'meta', sealed: sealed);
  if (inner.length < 5 || inner[0] != 1) throw IntegrityException('unknown sealed details format');
  final len = ByteData.sublistView(inner).getUint32(1);
  if (5 + len > inner.length) throw IntegrityException('bad sealed details length');
  return Map<String, dynamic>.from(jsonDecode(utf8.decode(inner.sublist(5, 5 + len))) as Map);
}

/// The reader-key announcement (docs/SEALED_DESIGN.md §4.4): published in
/// the backup log by the reader, signed with the account's recovery key, so
/// neither the server nor anyone holding only the phone can make one.
///
/// `0x01 ‖ on(1) ‖ key(32, zeros when off) ‖ issued (u64 seconds, UTC) ‖ Ed25519 signature(64)`,
/// signed over `"undertow/reader-key/v1" ‖ account(16) ‖ the first 42 bytes`.
class ReaderAnnouncement {
  static const int bodyLength = 42;
  static const int length = bodyLength + 64;
  static final List<int> tag = utf8.encode('undertow/reader-key/v1');

  final bool on;
  final Uint8List publicKey;
  final DateTime issued;
  final Uint8List bytes;
  ReaderAnnouncement._(this.on, this.publicKey, this.issued, this.bytes);

  static Uint8List _account(String account) {
    final b = unhex(account);
    if (b.length != 16) throw ArgumentError('an account id is 16 bytes (32 hex digits)');
    return b;
  }

  /// Signed with the recovery [key]. [publicKey] null: sealed mode off.
  static Future<ReaderAnnouncement> make({
    required SimpleKeyPair key,
    required String account,
    Uint8List? publicKey,
    DateTime? now,
  }) async {
    final issued = (now ?? DateTime.now()).toUtc();
    final body = Uint8List(bodyLength);
    body[0] = 1;
    body[1] = publicKey == null ? 0 : 1;
    if (publicKey != null) {
      if (publicKey.length != 32) throw ArgumentError('a reader key is 32 bytes');
      body.setRange(2, 34, publicKey);
    }
    ByteData.sublistView(body).setUint64(34, issued.millisecondsSinceEpoch ~/ 1000);
    final sig = await Ed25519().sign([...tag, ..._account(account), ...body], keyPair: key);
    return ReaderAnnouncement._(
      publicKey != null,
      Uint8List.fromList(publicKey ?? Uint8List(32)),
      DateTime.fromMillisecondsSinceEpoch((issued.millisecondsSinceEpoch ~/ 1000) * 1000, isUtc: true),
      Uint8List.fromList([...body, ...sig.bytes]),
    );
  }

  /// The announcement in [bytes] if it is well formed, signed by the holder
  /// of [recoveryPublicKey] for [account], and not dated more than a day
  /// after [now]; otherwise null.
  static Future<ReaderAnnouncement?> verify(
    List<int> bytes, {
    required Uint8List recoveryPublicKey,
    required String account,
    DateTime? now,
  }) async {
    if (bytes.length != length || bytes[0] != 1 || (bytes[1] != 0 && bytes[1] != 1)) return null;
    final Uint8List acct;
    try {
      acct = _account(account);
    } on ArgumentError {
      return null;
    } on FormatException {
      return null;
    }
    final b = Uint8List.fromList(bytes);
    final ok = await Ed25519().verify(
      [...tag, ...acct, ...b.sublist(0, bodyLength)],
      signature: Signature(b.sublist(bodyLength), publicKey: SimplePublicKey(recoveryPublicKey, type: KeyPairType.ed25519)),
    );
    if (!ok) return null;
    final on = b[1] == 1;
    final key = b.sublist(2, 34);
    if (!on && key.any((x) => x != 0)) return null;
    if (on && key.every((x) => x == 0)) return null;
    final issued = DateTime.fromMillisecondsSinceEpoch(ByteData.sublistView(b).getUint64(34) * 1000, isUtc: true);
    if (issued.isAfter((now ?? DateTime.now()).toUtc().add(const Duration(days: 1)))) return null;
    return ReaderAnnouncement._(on, key, issued, b);
  }
}

/// Fixed-input results of every sealed-mode step, as hex: run on the PC by
/// test/sealed_test.dart and on Android by
/// integration_test/sealed_device_test.dart, and compared with
/// [expectedSealedVectors], so the phone and the reader are shown to agree.
Future<Map<String, String>> sealedVectors() async {
  final keys = await SyncKeys.derive(Uint8List(32)..fillRange(0, 32, 7));
  final reader = await ReaderKeyPair.fromPrivate(Uint8List(32)..fillRange(0, 32, 9));
  final piece = Uint8List.fromList([for (var i = 0; i < 1000; i++) (i * 31 + 1) & 0xff]);
  final codec = PieceCodec(keys, sealTo: reader.publicKey);
  final id = await codec.idFor(piece);
  final sealed = await codec.seal(id, piece);
  final meta = await sealMeta(keys, reader.publicKey, 'file', 'version', {'title': 'x'});
  return {
    'mask': hex(keys.mask),
    'readerPublic': hex(reader.publicKey),
    'fingerprint': await readerFingerprint(reader.publicKey),
    'pieceId': id,
    'pieceSha256': hex(await sha256(sealed)),
    'metaSha256': hex(await sha256(meta)),
  };
}

/// What [sealedVectors] gives (computed on the PC with the pure-Dart code).
const Map<String, String> expectedSealedVectors = {
  'mask': '8e05025cb4804d4429c73d32cef100da7238eb635e221744da22e23f9eacb06a',
  'readerPublic': '57db4b359f23ae5e146e4e2512056704722506348c150c14753d0c933d04d421',
  'fingerprint': 'eff0-e0cc-6fa9-8dd1-82d6',
  'pieceId': '07fb482ef818318b4075bc27f57fb8486f2ecdcc97b3129ad68a4bf0033c839f',
  'pieceSha256': 'cb9c004f4df063e3364f8be518b50657a0c734cabfd86106fd4aa349c678094d',
  'metaSha256': '2caf69421ba7a0eaeb42dd950090484c3e5989697fcbe2088990dca09de9fc0d',
};
