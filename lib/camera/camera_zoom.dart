import 'dart:math';

import 'vault_camera.dart';

/// The zoom of the camera that is open, as the screen counts it: from the
/// phone's usual lens, whichever camera is open. [CameraOffers] counts from
/// the open camera's own.
class CameraZoom {
  final CameraOffers offers;
  const CameraZoom(this.offers);

  double get min => offers.zoomMin * offers.zoomBase;
  double get max => offers.zoomMax * offers.zoomBase;

  /// There is something to zoom.
  bool get canZoom => max > min * 1.01;

  /// The lenses the open camera changes to by itself.
  List<double> get stops => [for (final s in offers.zoomStops) s * offers.zoomBase];

  /// From here on nothing more is seen, the picture is only enlarged.
  double get longestLens => stops.fold(min, (a, b) => a > b ? a : b);
  bool onlyEnlarges(double zoom) => zoom > longestLens * 1.01;

  double clamp(double zoom) => zoom.clamp(min, max);

  /// What [VaultCamera.zoom] takes.
  double ratio(double zoom) => clamp(zoom) / offers.zoomBase;

  /// Where [zoom] is on a scale from 0 to 1. Each doubling is as long as
  /// the last, so that 0.5 to 1 has as much room as 50 to 100.
  double place(double zoom) => canZoom ? log(clamp(zoom) / min) / log(max / min) : 0;
  double at(double place) => clamp(min * pow(max / min, place.clamp(0.0, 1.0)));

  /// Where the Zoom button goes next from [zoom]: the next lens up, after the
  /// last one the first. [lens]: a camera of its own, to be opened for it.
  /// While a video is [recording] only the open camera's: another one would
  /// end the video. Null: there is no other.
  ({double zoom, String? lens})? next(double zoom, {required bool recording}) {
    final all = <({double zoom, String? lens})>[
      for (final s in stops) (zoom: s, lens: null),
      if (!recording)
        for (final l in offers.lenses) (zoom: l.zoom, lens: l.id),
    ]..sort((a, b) => a.zoom.compareTo(b.zoom));
    final next = all.where((l) => l.zoom > zoom * 1.01).firstOrNull ?? all.firstOrNull;
    return next == null || (next.lens == null && (next.zoom - zoom).abs() < 0.01) ? null : next;
  }

  /// There is more than one lens, of this camera or beside it.
  bool get hasLenses => stops.length + offers.lenses.length > 1;

  /// "0.6", "1", "2.2", "34".
  static String label(double zoom) {
    if (zoom >= 9.95) return '${zoom.round()}';
    final s = zoom.toStringAsFixed(1);
    return s.endsWith('.0') ? s.substring(0, s.length - 2) : s;
  }
}
