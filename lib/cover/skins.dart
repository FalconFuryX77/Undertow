import 'package:gesture_unlock/text/texts.g.dart';
import 'package:flutter/services.dart';

/// A skin: the name and icon the phone's launcher shows for the app. Each
/// is an activity-alias in AndroidManifest.xml (Skins.kt switches them).
/// Only the launcher entry changes: the app's own name in the phone's
/// Settings and in permission prompts stays [Skin.defaultSkin]'s.
class Skin {
  final String id;
  final String label;

  /// The alias's class name, as in the manifest.
  final String alias;

  Skin(this.id, this.label, this.alias);

  static final String _pkg = Tx.comExampleGestureUnlock;

  static List<Skin> all = [
    Skin('pictures', 'Pictures', '$_pkg.Pictures'),
    Skin('album', 'Photo Album', '$_pkg.PhotoAlbum'),
    Skin('snapshots', 'Snapshots', '$_pkg.Snapshots'),
    Skin('camera', 'My Camera', '$_pkg.MyCamera'),
  ];

  /// The app's own name, the same whatever the skin: Android's Settings,
  /// its permission prompts and its list of assistant apps show this one.
  static final String appName = 'Pictures';

  static Skin defaultSkin = Skin('pictures', 'Pictures', '$_pkg.Pictures');

  static Skin byId(String? id) => all.firstWhere((s) => s.id == id, orElse: () => defaultSkin);

  @override
  bool operator ==(Object other) => other is Skin && other.id == id;
  @override
  int get hashCode => id.hashCode;
}

/// Which skin the launcher shows, and switching it (Skins.kt).
///
/// A new choice is not applied at once: Android may close an app whose
/// launcher entry is switched while it is open, so it is applied when the
/// app is next left with the vault locked (or at its next start).
class Skins {
  static const MethodChannel _ch = MethodChannel('app.trim/gallery');

  /// The skin now in the launcher, and one chosen but not yet applied.
  static Future<({Skin current, Skin? pending})> state() async {
    try {
      final m = await _ch.invokeMapMethod<String, Object?>('skin');
      final pending = m?['pending'] as String?;
      return (current: Skin.byId(m?['current'] as String?), pending: pending == null ? null : Skin.byId(pending));
    } catch (_) {
      return (current: Skin.defaultSkin, pending: null);
    }
  }

  /// Chooses [skin]; it shows in the launcher once the app is left.
  static Future<void> choose(Skin skin) => _ch.invokeMethod('chooseSkin', {'id': skin.id});

  /// The launcher icon of [skin], drawn by Android (PNG).
  static Future<Uint8List?> icon(Skin skin, {int size = 144}) async {
    try {
      return await _ch.invokeMethod<Uint8List>('skinIcon', {'id': skin.id, 'size': size});
    } catch (_) {
      return null;
    }
  }

  /// Device tests: apply the chosen skin now.
  static Future<void> applyNow() => _ch.invokeMethod('applySkin');
}
