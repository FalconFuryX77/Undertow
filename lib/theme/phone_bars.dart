import 'package:flutter/services.dart';

/// The phone's own bars: status bar at the top, navigation bar at the bottom.
abstract final class PhoneBars {
  /// Neither of them, for a video that fills the screen.
  static Future<void> hide() => _ask(() => SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky));

  /// As little light as an app can ask for: no status bar, and what is in the
  /// navigation bar dark on black. That bar is not hidden: Android would lay
  /// its own bright panel over the screen, each time until "Got it" was
  /// pressed on it. The line that gestures have instead of buttons gets its
  /// colour from Android alone.
  static Future<void> dark() => _ask(() {
        SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
          systemNavigationBarIconBrightness: Brightness.dark,
          // Android may put something light behind dark buttons otherwise.
          systemNavigationBarContrastEnforced: false,
        ));
        return SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: const [SystemUiOverlay.bottom]);
      });

  /// Both, as they are when the app starts: the cover has to look the same
  /// whatever was open in the vault. "Edge to edge" would not do: it looks
  /// different on phones before Android 15, and before Android 10 Flutter
  /// leaves it undone, so that what was hidden stays hidden.
  static Future<void> asAtStart() => _ask(() {
        SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
          systemNavigationBarIconBrightness: Brightness.light,
          systemNavigationBarContrastEnforced: true,
        ));
        return SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values);
      });

  /// How the bars look never stops what it was asked for.
  static Future<void> _ask(Future<void> Function() what) => what().catchError((Object _) {});
}
