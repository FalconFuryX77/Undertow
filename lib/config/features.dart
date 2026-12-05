/// Compile-time switches.
class Features {
  Features._();

  /// `--dart-define=SECURE_WINDOW=false` lets automated test runs take
  /// screenshots of vault screens. Never ship a build with this off.
  static const bool secureWindow = bool.fromEnvironment('SECURE_WINDOW', defaultValue: true);

  /// Every lock ends the app's main process, so nothing of the vault stays
  /// in its memory (see SecurityChannelService.endProcessAfterLock).
  /// `--dart-define=END_PROCESS_ON_LOCK=false` keeps it alive for test runs
  /// inside `flutter test`, which would end with it. Never ship a build with
  /// this off.
  static const bool endProcessOnLock = bool.fromEnvironment('END_PROCESS_ON_LOCK', defaultValue: true);
}
