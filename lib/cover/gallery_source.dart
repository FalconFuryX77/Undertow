import 'package:flutter/services.dart';

/// One photo or video on the phone (from Android's MediaStore).
class MediaItem {
  final int id;
  final String uri;
  final String name;
  final String mime;
  final bool isVideo;

  /// When it was added to the phone: the gallery is sorted and grouped by it.
  final DateTime added;
  final Duration duration;
  final int width;
  final int height;
  final int size;

  const MediaItem({
    required this.id,
    required this.uri,
    required this.name,
    required this.mime,
    required this.isVideo,
    required this.added,
    this.duration = Duration.zero,
    this.width = 0,
    this.height = 0,
    this.size = 0,
  });

  factory MediaItem.fromMap(Map<Object?, Object?> m) {
    int n(String k) => (m[k] as num?)?.toInt() ?? 0;
    return MediaItem(
      id: n('id'),
      uri: m['uri'] as String,
      name: m['name'] as String? ?? '',
      mime: m['mime'] as String? ?? '',
      isVideo: m['video'] == true,
      added: DateTime.fromMillisecondsSinceEpoch(n('added')),
      duration: Duration(milliseconds: n('durationMs')),
      width: n('width'),
      height: n('height'),
      size: n('size'),
    );
  }

  @override
  bool operator ==(Object other) => other is MediaItem && other.uri == uri;
  @override
  int get hashCode => uri.hashCode;
}

/// What the gallery may read.
enum MediaAccess {
  /// Every photo and video.
  all,

  /// Only those the user picked (Android 14 and later).
  some,

  /// Not given (it can be asked for).
  none,

  /// Refused for good: only the phone's Settings can give it now.
  blocked,
}

/// The phone's photos and videos, and what the gallery does with them.
abstract class GallerySource {
  Future<MediaAccess> access();

  /// Shows Android's own prompt.
  Future<MediaAccess> askAccess();

  /// The app's page in the phone's Settings.
  Future<void> openSettings();

  /// Newest first.
  Future<List<MediaItem>> page(int offset, int limit);

  /// A square-ish JPEG about [size] pixels a side; null if there is none.
  Future<Uint8List?> thumbnail(MediaItem item, int size);

  /// The picture, turned upright, at most [maxSide] pixels a side.
  Future<Uint8List?> image(MediaItem item, int maxSide);

  /// Android's share sheet.
  Future<void> share(List<MediaItem> items);

  /// Deletes with Android's own confirmation where it has one (Android 11
  /// and later); [systemConfirms] says whether it does. True if deleted.
  Future<bool> delete(List<MediaItem> items);
  Future<bool> get systemConfirms;

  /// Saves a photo from the cover's camera into DCIM/Camera.
  Future<void> savePhoto(Uint8List jpeg);
}

/// The real one (Gallery.kt).
class MediaStoreGallery implements GallerySource {
  static const MethodChannel _ch = MethodChannel('app.trim/gallery');

  static MediaAccess _parse(String? s) => switch (s) {
        'all' => MediaAccess.all,
        'some' => MediaAccess.some,
        'blocked' => MediaAccess.blocked,
        _ => MediaAccess.none,
      };

  @override
  Future<MediaAccess> access() async => _parse(await _ch.invokeMethod<String>('access'));

  @override
  Future<MediaAccess> askAccess() async => _parse(await _ch.invokeMethod<String>('askAccess'));

  @override
  Future<void> openSettings() => _ch.invokeMethod('openSettings');

  @override
  Future<List<MediaItem>> page(int offset, int limit) async {
    final list = await _ch.invokeListMethod<Object?>('page', {'offset': offset, 'limit': limit}) ?? const [];
    return [for (final m in list.cast<Map<Object?, Object?>>()) MediaItem.fromMap(m)];
  }

  @override
  Future<Uint8List?> thumbnail(MediaItem item, int size) =>
      _ch.invokeMethod<Uint8List>('thumb', {'uri': item.uri, 'id': item.id, 'video': item.isVideo, 'size': size});

  @override
  Future<Uint8List?> image(MediaItem item, int maxSide) =>
      _ch.invokeMethod<Uint8List>('image', {'uri': item.uri, 'maxSide': maxSide});

  @override
  Future<void> share(List<MediaItem> items) => _ch.invokeMethod('share', {
        'uris': [for (final i in items) i.uri],
        'mimes': [for (final i in items) i.mime],
      });

  @override
  Future<bool> delete(List<MediaItem> items) async =>
      await _ch.invokeMethod<bool>('delete', {
        'uris': [for (final i in items) i.uri],
      }) ??
      false;

  @override
  Future<bool> get systemConfirms async => await _ch.invokeMethod<bool>('systemConfirmsDelete') ?? false;

  @override
  Future<void> savePhoto(Uint8List jpeg) => _ch.invokeMethod('savePhoto', {'data': jpeg});
}

/// The gallery's source; tests put a fake in its place.
class Gallery {
  static GallerySource source = MediaStoreGallery();
}
