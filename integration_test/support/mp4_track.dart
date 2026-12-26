import 'dart:typed_data';

/// When a track of an MP4 starts, in milliseconds after the earliest one, and
/// how long each of its pictures (or blocks of sound) lasts.
class Track {
  final double starts;
  final List<double> steps;
  double get lasts => steps.fold(0, (a, b) => a + b);
  const Track(this.starts, this.steps);

  static Track of(Uint8List mp4, String kind) {
    final d = ByteData.sublistView(mp4);
    Iterable<(int, int)> boxes(String type, int from, int to) sync* {
      for (var at = from; at + 8 <= to;) {
        final size = d.getUint32(at) == 1 ? d.getUint64(at + 8) : d.getUint32(at);
        if (String.fromCharCodes(mp4, at + 4, at + 8) == type) yield (at + 8, at + size);
        at += size;
      }
    }

    (int, int) box(List<String> path, (int, int) within) =>
        path.fold(within, (w, type) => boxes(type, w.$1, w.$2).first);
    for (final trak in boxes('trak', boxes('moov', 0, mp4.length).first.$1, boxes('moov', 0, mp4.length).first.$2)) {
      final hdlr = box(['mdia', 'hdlr'], trak).$1;
      if (String.fromCharCodes(mp4, hdlr + 8, hdlr + 12) != kind) continue;
      final scale = d.getUint32(box(['mdia', 'mdhd'], trak).$1 + 12), elst = box(['edts', 'elst'], trak).$1;
      final stts = box(['mdia', 'minf', 'stbl', 'stts'], trak).$1;
      return Track(d.getInt32(elst + 12) == -1 ? d.getUint32(elst + 8).toDouble() : 0, [
        for (var i = 0; i < d.getUint32(stts + 4); i++)
          ...List.filled(d.getUint32(stts + 8 + 8 * i), d.getUint32(stts + 12 + 8 * i) * 1000 / scale),
      ]);
    }
    throw StateError('no track of $kind');
  }
}
