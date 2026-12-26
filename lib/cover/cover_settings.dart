import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'cover_theme.dart';
import 'door.dart';
import 'skins.dart';

/// Where the cover's settings are kept.
abstract class CoverStore {
  Future<String?> read(String key);
  Future<void> write(String key, String? value);
}

/// The app's sealed settings store (flutter_secure_storage), as the vault's
/// lock settings. An erase of the phone removes it with everything else.
class SecureCoverStore implements CoverStore {
  final FlutterSecureStorage _s;
  SecureCoverStore([FlutterSecureStorage? s]) : _s = s ?? const FlutterSecureStorage();

  @override
  Future<String?> read(String key) => _s.read(key: key);

  @override
  Future<void> write(String key, String? value) =>
      value == null ? _s.delete(key: key) : _s.write(key: key, value: value);
}

class MemoryCoverStore implements CoverStore {
  final Map<String, String> values = {};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String? value) async {
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }
}

/// The cover's look and its way into the vault.
///
/// The theme is the cover's own setting (its Settings screen). The way in
/// (three taps on the title, or the strip order) is set only inside the
/// vault, and is the same for every vault on the phone.
class CoverSettings extends ChangeNotifier {
  /// The app's one instance; tests put their own in its place.
  static CoverSettings instance = CoverSettings(SecureCoverStore());

  // Neutral names: they are visible (not their values) in the app's files.
  static const String themeKey = 'gallery_theme';
  static const String doorKey = 'grid_order';

  final CoverStore store;
  CoverSettings(this.store);

  GalleryTheme _theme = GalleryTheme.night;
  List<int>? _door;
  Skin _skin = Skin.defaultSkin;
  bool _loaded = false;
  bool _persist = true;

  GalleryTheme get theme => _theme;

  /// The strip order, or null for the default (three taps on the title).
  List<int>? get doorOrder => _door == null ? null : List.unmodifiable(_door!);
  bool get stripDoor => _door != null;

  /// The skin in the launcher now (its name is the cover's title).
  Skin get skin => _skin;

  /// Until loaded, neither way in opens anything: the default must not
  /// work for a moment on a phone where the strip is the way in.
  bool get loaded => _loaded;

  /// [persist] false: on a phone that was erased (Stage 4d), which must
  /// hold nothing in the app's sealed settings store. Its first use would
  /// make a new store key and file; so nothing is read (the defaults: three
  /// taps on the title, which do nothing there anyway) and a theme chosen
  /// lasts only until the app ends.
  Future<void> load({bool askSkin = true, bool persist = true}) async {
    _persist = persist;
    if (persist) {
      try {
        _theme = GalleryTheme.byName(await store.read(themeKey));
        _door = StripDoor.decode(await store.read(doorKey));
      } catch (_) {
        // A store that can't be read leaves the defaults.
      }
    }
    _loaded = true;
    notifyListeners();
    // The skin only names the title: the ways in need not wait for it.
    if (askSkin) {
      _skin = (await Skins.state()).current;
      notifyListeners();
    }
  }

  Future<void> setTheme(GalleryTheme t) async {
    _theme = t;
    notifyListeners();
    if (_persist) await store.write(themeKey, t.name);
  }

  /// [order] null: back to three taps on the title.
  Future<void> setDoor(List<int>? order) async {
    if (order != null && !StripDoor.isValidOrder(order)) throw ArgumentError('not a valid order');
    if (_persist) await store.write(doorKey, order == null ? null : StripDoor.encode(order));
    _door = order == null ? null : List.of(order);
    notifyListeners();
  }

  @visibleForTesting
  void debugSetSkin(Skin s) {
    _skin = s;
    notifyListeners();
  }
}
