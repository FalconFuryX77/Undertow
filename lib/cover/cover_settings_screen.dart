import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/app_fonts.dart';
import 'cover_settings.dart';
import 'cover_theme.dart';
import 'gallery_source.dart';

/// The cover app's own settings: its look, and its access to the phone's
/// photos and videos.
class CoverSettingsScreen extends StatefulWidget {
  const CoverSettingsScreen({super.key});

  @override
  State<CoverSettingsScreen> createState() => _CoverSettingsScreenState();
}

class _CoverSettingsScreenState extends State<CoverSettingsScreen> {
  MediaAccess? _access;

  @override
  void initState() {
    super.initState();
    unawaited(_readAccess());
  }

  Future<void> _readAccess() async {
    MediaAccess a;
    try {
      a = await Gallery.source.access();
    } catch (_) {
      a = MediaAccess.none;
    }
    if (mounted) setState(() => _access = a);
  }

  @override
  Widget build(BuildContext context) {
    final settings = CoverSettings.instance;
    return ListenableBuilder(
      listenable: settings,
      builder: (context, _) => Theme(
        data: settings.theme.palette.themeData(),
        child: Builder(builder: (context) {
          final p = CoverPalette.of(context);
          return Scaffold(
            appBar: AppBar(title: const Text('Settings')),
            body: ListView(
              padding: const EdgeInsets.symmetric(vertical: 8),
              children: [
                _label(p, 'Theme'),
                for (final t in GalleryTheme.values)
                  ListTile(
                    key: Key('cover-theme-${t.name}'),
                    leading: _swatch(t.palette),
                    title: Text(t.label, style: AppFonts.ui(fontSize: 16, color: p.ink)),
                    trailing: settings.theme == t ? Icon(Icons.check_rounded, color: p.accent) : null,
                    onTap: () => settings.setTheme(t),
                  ),
                const SizedBox(height: 12),
                _label(p, 'Photos and videos'),
                ListTile(
                  title: Text('Access', style: AppFonts.ui(fontSize: 16, color: p.ink)),
                  subtitle: Text(
                    switch (_access) {
                      MediaAccess.all => 'All photos and videos',
                      MediaAccess.some => 'Only the ones you picked',
                      null => '',
                      _ => 'Not allowed',
                    },
                    style: AppFonts.ui(fontSize: 13, color: p.ink2),
                  ),
                  trailing: Icon(Icons.open_in_new_rounded, size: 18, color: p.ink2),
                  onTap: () async {
                    try {
                      await Gallery.source.openSettings();
                    } catch (_) {}
                  },
                ),
              ],
            ),
          );
        }),
      ),
    );
  }

  Widget _label(CoverPalette p, String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: Text(text, style: AppFonts.ui(fontSize: 13, fontWeight: FontWeight.w600, color: p.accent)),
      );

  Widget _swatch(CoverPalette t) => Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          color: t.background,
          shape: BoxShape.circle,
          border: Border.all(color: t.raised, width: 2),
        ),
        alignment: Alignment.center,
        child: Container(width: 12, height: 12, decoration: BoxDecoration(color: t.accent, shape: BoxShape.circle)),
      );
}
