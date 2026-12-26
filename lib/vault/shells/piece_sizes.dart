/// How large the pieces of a vault spread over shells may be
/// (docs/SHELLS_DESIGN.md §2.1).
class PieceSizes {
  static const int chunk = 64 * 1024;

  /// The hard limit for every piece file, in bytes (whole chunks).
  final int cap;

  /// How far a piece is filled before the next one starts (whole chunks,
  /// at most [cap] less the header).
  final int fill;

  const PieceSizes._(this.cap, this.fill);

  /// [capBytes] is rounded down to whole chunks; the fill is three quarters
  /// of it, unless given. Production: 4,000,000,000 → cap 3,999,989,760,
  /// fill 2,999,975,936 (3 GB as Settings shows it).
  factory PieceSizes({required int capBytes, int? fillBytes}) {
    final cap = capBytes ~/ chunk * chunk;
    final fill = (fillBytes ?? capBytes * 3 ~/ 4) ~/ chunk * chunk;
    if (cap < 4 * chunk) throw ArgumentError('cap too small');
    if (fill < chunk || fill > cap - chunk) throw ArgumentError('fill must leave room for the header under the cap');
    return PieceSizes._(cap, fill);
  }

  static final PieceSizes production = PieceSizes(capBytes: 4000000000);

  /// The advanced setting's choices for the fill (bytes, before rounding);
  /// null is automatic ([production]'s fill).
  static const List<int?> choices = [null, 2000000000, 1000000000, 500000000];

  /// The same cap with another fill (the advanced setting).
  PieceSizes withFill(int fillBytes) => PieceSizes(capBytes: cap, fillBytes: fillBytes);

  /// The split rule: the sizes of the data pieces (the main piece first)
  /// for [dataBytes] of vault data: as many full pieces as fit, the rest in
  /// the last. 7 GB → 3 + 3 + 1.
  List<int> split(int dataBytes) {
    if (dataBytes <= 0) return [0];
    final out = <int>[];
    var left = dataBytes;
    while (left > 0) {
      final n = left < fill ? left : fill;
      out.add(n);
      left -= n;
    }
    return out;
  }

  @override
  String toString() => 'PieceSizes(cap: $cap, fill: $fill)';
}
