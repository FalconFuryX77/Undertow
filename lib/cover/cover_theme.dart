import 'package:flutter/material.dart';

import '../theme/app_fonts.dart';

/// The cover's three looks. They change colours only: every screen keeps
/// the same layout, controls and places in each.
enum GalleryTheme {
  night('Night'),
  paper('Paper'),
  moss('Moss');

  final String label;
  const GalleryTheme(this.label);

  static GalleryTheme byName(String? name) =>
      GalleryTheme.values.firstWhere((t) => t.name == name, orElse: () => GalleryTheme.night);

  CoverPalette get palette => switch (this) {
        GalleryTheme.night => const CoverPalette(
            brightness: Brightness.dark,
            background: Color(0xFF111316),
            surface: Color(0xFF1B1E23),
            raised: Color(0xFF252931),
            ink: Color(0xFFECEEF1),
            ink2: Color(0xFF9BA2AD),
            accent: Color(0xFF8AB4F8),
            onAccent: Color(0xFF0C1626),
            empty: Color(0xFF22262D),
          ),
        GalleryTheme.paper => const CoverPalette(
            brightness: Brightness.light,
            background: Color(0xFFF7F5F0),
            surface: Color(0xFFFFFFFF),
            raised: Color(0xFFEDEAE3),
            ink: Color(0xFF1E1C19),
            ink2: Color(0xFF6A665E),
            accent: Color(0xFF2F5E8C),
            onAccent: Color(0xFFFFFFFF),
            empty: Color(0xFFE6E2DA),
          ),
        GalleryTheme.moss => const CoverPalette(
            brightness: Brightness.dark,
            background: Color(0xFF131913),
            surface: Color(0xFF1C241D),
            raised: Color(0xFF263127),
            ink: Color(0xFFE6ECE3),
            ink2: Color(0xFF9EAA9A),
            accent: Color(0xFFA5C98F),
            onAccent: Color(0xFF142010),
            empty: Color(0xFF222B23),
          ),
      };
}

class CoverPalette {
  final Brightness brightness;
  final Color background;
  final Color surface;
  final Color raised;
  final Color ink;
  final Color ink2;
  final Color accent;
  final Color onAccent;

  /// A place in the grid or the strip that has no picture.
  final Color empty;

  const CoverPalette({
    required this.brightness,
    required this.background,
    required this.surface,
    required this.raised,
    required this.ink,
    required this.ink2,
    required this.accent,
    required this.onAccent,
    required this.empty,
  });

  static CoverPalette of(BuildContext context) =>
      Theme.of(context).extension<CoverColors>()?.palette ?? GalleryTheme.night.palette;

  ThemeData themeData() {
    final scheme = ColorScheme(
      brightness: brightness,
      primary: accent,
      onPrimary: onAccent,
      secondary: accent,
      onSecondary: onAccent,
      error: const Color(0xFFE5574F),
      onError: Colors.white,
      surface: surface,
      onSurface: ink,
      onSurfaceVariant: ink2,
      outline: raised,
      outlineVariant: raised,
      surfaceContainerLowest: background,
      surfaceContainerLow: surface,
      surfaceContainer: surface,
      surfaceContainerHigh: raised,
      surfaceContainerHighest: raised,
      inverseSurface: ink,
      onInverseSurface: background,
    );
    final base = ThemeData(useMaterial3: true, brightness: brightness, colorScheme: scheme);
    return base.copyWith(
      scaffoldBackgroundColor: background,
      textTheme: base.textTheme.apply(bodyColor: ink, displayColor: ink),
      appBarTheme: AppBarTheme(
        backgroundColor: background,
        foregroundColor: ink,
        elevation: 0,
        scrolledUnderElevation: 0,
        titleTextStyle: AppFonts.ui(fontSize: 20, fontWeight: FontWeight.w600, color: ink),
      ),
      popupMenuTheme: PopupMenuThemeData(color: raised, textStyle: AppFonts.ui(fontSize: 15, color: ink)),
      bottomSheetTheme: BottomSheetThemeData(backgroundColor: surface),
      dialogTheme: DialogThemeData(backgroundColor: surface),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: ink,
        contentTextStyle: AppFonts.ui(fontSize: 14, color: background),
      ),
      extensions: [CoverColors(this)],
    );
  }
}

/// Carries the palette through the theme, for the cover's own widgets.
class CoverColors extends ThemeExtension<CoverColors> {
  final CoverPalette palette;
  const CoverColors(this.palette);

  @override
  CoverColors copyWith({CoverPalette? palette}) => CoverColors(palette ?? this.palette);

  @override
  CoverColors lerp(ThemeExtension<CoverColors>? other, double t) =>
      other is CoverColors && t >= 0.5 ? other : this;
}
