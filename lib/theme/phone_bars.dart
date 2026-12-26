import 'package:flutter/services.dart';

/// The phone's own bars: status bar at the top, navigation bar at the bottom.
abstract final class PhoneBars {
  /// Neither of them, for a video that fills the screen.
  static Future<void> hide() => _ask(() => SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky));

  /// Both, as they are when the app starts: the cover has to look the same
  /// whatever was open in the vault. "Edge to edge" would not do: it looks
  /// different on phones before Android 15, and before Android 10 Flutter
  /// leaves it undone, so that what was hidden stays hidden.
  static Future<void> asAtStart() =>
      _ask(() => SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values));

  /// How the bars look never stops what it was asked for.
  static Future<void> _ask(Future<void> Function() what) => what().catchError((Object _) {});
}
