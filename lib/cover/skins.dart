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

  static const String _pkg = 'com.videotrimmer.local';

  /// The one list: tool/skins.py writes the manifest, Skins.kt and the
  /// icons' wrappers from it (run `python tool/skins.py gen` after a
  /// change). An id or alias in use must not change: a phone keeps its
  /// choice by them. The names fit what opens, a gallery with a camera and
  /// a trimmer, and none is a well-known app's.
  static List<Skin> all = [
    Skin('pictures', 'Pictures', '$_pkg.Pictures'),
    Skin('album', 'Photo Album', '$_pkg.PhotoAlbum'),
    Skin('snapshots', 'Snapshots', '$_pkg.Snapshots'),
    Skin('camera', 'My Camera', '$_pkg.MyCamera'),
    Skin('images', 'Images', '$_pkg.Images'),
    Skin('pic_viewer', 'Pic Viewer', '$_pkg.PicViewer'),
    Skin('my_photos', 'My Photos', '$_pkg.MyPhotos'),
    Skin('albums', 'Albums', '$_pkg.Albums'),
    Skin('big_album', 'Big Album', '$_pkg.BigAlbum'),
    Skin('photo_files', 'Photo Files', '$_pkg.PhotoFiles'),
    Skin('photo_shelf', 'Photo Shelf', '$_pkg.PhotoShelf'),
    Skin('my_frames', 'My Frames', '$_pkg.MyFrames'),
    Skin('picture_wall', 'Picture Wall', '$_pkg.PictureWall'),
    Skin('media_view', 'Media View', '$_pkg.MediaView'),
    Skin('pics_and_clips', 'Pics & Clips', '$_pkg.PicsAndClips'),
    Skin('pocket_pics', 'Pocket Pics', '$_pkg.PocketPics'),
    Skin('film_slides', 'Film Slides', '$_pkg.FilmSlides'),
    Skin('pic_cards', 'Pic Cards', '$_pkg.PicCards'),
    Skin('photo_view', 'Photo View', '$_pkg.PhotoView'),
    Skin('old_photos', 'Old Photos', '$_pkg.OldPhotos'),
    Skin('photo_list', 'Photo List', '$_pkg.PhotoList'),
    Skin('phone_pics', 'Phone Pics', '$_pkg.PhonePics'),
    Skin('day_album', 'Day Album', '$_pkg.DayAlbum'),
    Skin('pic_gallery', 'Pic Gallery', '$_pkg.PicGallery'),
    Skin('media_grid', 'Media Grid', '$_pkg.MediaGrid'),
    Skin('fast_pics', 'Fast Pics', '$_pkg.FastPics'),
    Skin('paper_pics', 'Paper Pics', '$_pkg.PaperPics'),
    Skin('rapid_cam', 'Rapid Cam', '$_pkg.RapidCam'),
    Skin('travel_cam', 'Travel Cam', '$_pkg.TravelCam'),
    Skin('close_ups', 'Close Ups', '$_pkg.CloseUps'),
    Skin('photo_cam', 'Photo Cam', '$_pkg.PhotoCam'),
    Skin('sunny_cam', 'Sunny Cam', '$_pkg.SunnyCam'),
    Skin('basic_cam', 'Basic Cam', '$_pkg.BasicCam'),
    Skin('fun_photos', 'Fun Photos', '$_pkg.FunPhotos'),
    Skin('old_camera', 'Old Camera', '$_pkg.OldCamera'),
    Skin('clip_album', 'Clip Album', '$_pkg.ClipAlbum'),
    Skin('video_shelf', 'Video Shelf', '$_pkg.VideoShelf'),
    Skin('clip_cutter', 'Clip Cutter', '$_pkg.ClipCutter'),
    Skin('short_clips', 'Short Clips', '$_pkg.ShortClips'),
    Skin('home_clips', 'Home Clips', '$_pkg.HomeClips'),
    Skin('film_reel', 'Film Reel', '$_pkg.FilmReel'),
    Skin('video_snips', 'Video Snips', '$_pkg.VideoSnips'),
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
/// app has been left and the vault is locked.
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

  /// The launcher icon of [skin], drawn by Android (PNG), in the phone's own
  /// icon shape.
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
