import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Mac, SecretBox, SecretKeyData;
import 'package:cryptography/dart.dart' show DartAesGcm;

/// The piece table (docs/SHELLS_DESIGN.md §3): which shells hold which part
/// of the container, kept in chunk 0 of the main piece in two slots.
class PieceTable {
  static const int slotLen = 4096;
  static const List<int> slotOffsets = [0xA000, 0xB000];
  static const int _plainLen = slotLen - 28;
  static const String info = 'sv/pieces';

  int gen;
  final int cap;

  /// Logical length of the container.
  int length;
  final int regionChunks;

  /// Data pieces in order: (shell, capacity in bytes); the first is the
  /// main piece (shell -1), whose capacity counts after chunk 0.
  final List<(int, int)> data;

  /// The parity shells.
  int p, q;
  final Set<int> dirty;

  /// The slot the last read or write used (the next write goes to the other).
  int slot = 1;

  PieceTable({
    this.gen = 0,
    required this.cap,
    required this.length,
    required this.regionChunks,
    required this.data,
    required this.p,
    required this.q,
    Set<int>? dirty,
  }) : dirty = dirty ?? {};

  List<int> get shells => [for (final (s, _) in data.skip(1)) s, p, q];

  Map<String, Object?> toJson() => {
        'v': 1,
        'cap': cap,
        'L': length,
        'rc': regionChunks,
        'd': [for (final (s, c) in data) [s, c]],
        'p': [p, q],
        'x': (dirty.toList()..sort()),
      };

  static PieceTable fromJson(Map<String, dynamic> j, int gen) {
    if (j['v'] != 1) throw const FormatException('piece table version');
    final pq = (j['p'] as List).cast<int>();
    return PieceTable(
      gen: gen,
      cap: j['cap'] as int,
      length: j['L'] as int,
      regionChunks: j['rc'] as int,
      data: [for (final e in (j['d'] as List)) ((e as List)[0] as int, e[1] as int)],
      p: pq[0],
      q: pq[1],
      dirty: (j['x'] as List).cast<int>().toSet(),
    );
  }

  static final _aes = DartAesGcm();

  static List<int> _aad(int slot) => [...utf8.encode(info), slot];

  /// The table in [main]'s chunk 0, or null if neither slot opens (a
  /// container without shells: both are random bytes).
  static PieceTable? read(RandomAccessFile main, Uint8List key) {
    PieceTable? best;
    for (var s = 0; s < 2; s++) {
      final sealed = Uint8List(slotLen);
      main.setPositionSync(slotOffsets[s]);
      if (main.readIntoSync(sealed) != slotLen) continue;
      try {
        final plain = _aes.decryptSync(
          SecretBox(sealed.sublist(12, slotLen - 16), nonce: sealed.sublist(0, 12), mac: Mac(sealed.sublist(slotLen - 16))),
          secretKeyData: SecretKeyData(key),
          aad: _aad(s),
        );
        final b = ByteData.sublistView(Uint8List.fromList(plain));
        final gen = b.getUint64(0);
        final len = b.getUint16(8);
        final t = fromJson(jsonDecode(utf8.decode(plain.sublist(10, 10 + len))) as Map<String, dynamic>, gen);
        if (best == null || gen > best.gen) {
          t.slot = s;
          best = t;
        }
      } catch (_) {
        // Doesn't open: random bytes, or a slot cut off half-way.
      }
    }
    return best;
  }

  /// Writes the table with the next generation into the other slot, and
  /// syncs [main]: the previous slot stays whole until this one is.
  void write(RandomAccessFile main, Uint8List key) {
    final json = utf8.encode(jsonEncode(toJson()));
    if (json.length > _plainLen - 10) throw StateError('piece table too large');
    final next = gen + 1;
    final s = 1 - slot;
    final plain = Uint8List(_plainLen);
    ByteData.sublistView(plain)
      ..setUint64(0, next)
      ..setUint16(8, json.length);
    plain.setRange(10, 10 + json.length, json);
    final nonce = Uint8List.fromList(List.generate(12, (_) => _rng.nextInt(256)));
    final box = _aes.encryptSync(plain, secretKeyData: SecretKeyData(key), nonce: nonce, aad: _aad(s));
    main.setPositionSync(slotOffsets[s]);
    main.writeFromSync([...nonce, ...box.cipherText, ...box.mac.bytes]);
    main.flushSync();
    gen = next;
    slot = s;
  }

  static final _rng = Random.secure();
}
