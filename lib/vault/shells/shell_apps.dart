/// The bundled shell apps, in shell-number order (docs/SHELLS_DESIGN.md
/// §6): package suffix (after the app's own id) and label. Placeholders for
/// the owner to choose. The same lists are in android/shell/build.gradle.kts
/// and Shells.kt; test/shells_apps_test.dart checks they match.
class ShellApps {
  ShellApps._();

  static const List<String> suffixes = [
    'fx',
    'codecs',
    'filters',
    'fonts',
    'stickers',
    'transitions',
    'music',
    'titles',
    'overlays',
    'presets',
  ];

  static const List<String> labels = [
    'Effects Pack',
    'Codec Pack',
    'Filters Pack',
    'Fonts Pack',
    'Stickers Pack',
    'Transitions Pack',
    'Music Pack',
    'Titles Pack',
    'Overlays Pack',
    'Presets Pack',
  ];
}
