import 'dart:math';

/// What a vault can still take, at one moment: what is free in its own
/// space, and what the container may still grow by, in the smallest steps,
/// with the storage pieces it has. Growing also takes storage from the phone.
class VaultRoom {
  /// Bytes of files that fit without growing.
  final int free;

  /// How many steps it may still grow by, and the bytes of files in each.
  final int steps;
  final int stepBytes;

  /// The phone's storage that growing by so many steps takes.
  final int Function(int steps) cost;

  const VaultRoom({required this.free, required this.steps, required this.stepBytes, required this.cost});

  /// Left free on the phone when the container grows.
  static const int spareBytes = 32 * 1024 * 1024;

  /// Whatever the phone has: the most the vault can take.
  int get total => max(0, free + steps * stepBytes);

  int _stepsFor(int bytes) => bytes <= free ? 0 : (bytes - free + stepBytes - 1) ~/ stepBytes;

  /// Whether a file of [bytes] can move in now, with [phoneFree] bytes free
  /// on the phone (null: not known).
  bool fits(int bytes, int? phoneFree) {
    final n = _stepsFor(bytes);
    if (n > steps) return false;
    return n == 0 || phoneFree == null || cost(n) + spareBytes <= phoneFree;
  }

  /// The largest recording, in bytes, of which all can move in. It is on
  /// the phone first, in parts of [partBytes]; each moves in while it is
  /// still there and is deleted then. [phoneFree]: before it began.
  int longestRecording({required int phoneFree, required int partBytes}) {
    bool movesIn(int bytes) {
      var phone = phoneFree - bytes;
      if (phone < 0 || bytes > total) return false;
      var grown = 0;
      for (var before = 0; before < bytes; before += partBytes) {
        final part = min(partBytes, bytes - before);
        final n = max(0, _stepsFor(before + part) - grown);
        if (n > 0) {
          final takes = cost(grown + n) - cost(grown);
          if (takes + spareBytes > phone) return false;
          phone -= takes;
          grown += n;
        }
        phone += part;
      }
      return true;
    }

    // What moves in shorter also does if there is less of it.
    var fits = 0, over = max(0, min(phoneFree, total)) + 1;
    while (over - fits > 1) {
      final half = fits + (over - fits) ~/ 2;
      movesIn(half) ? fits = half : over = half;
    }
    return fits;
  }
}
