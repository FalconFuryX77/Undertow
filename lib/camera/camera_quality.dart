import 'dart:math';

import '../vault/vault_container.dart';

/// What the vault's owner chose for the vault's camera and the capture
/// keys. Kept in the vault, so the cover's camera knows nothing of it. The
/// defaults are the camera as it was before there was a choice.
///
/// The names of the levels are those of VideoLevel and PhotoLevel in
/// CameraPlan.kt, which says what each means on this phone.
class CameraQuality {
  static const List<String> videoLevels = ['small', 'standard', 'high', 'best'];
  static const List<String> photoLevels = ['small', 'standard', 'full'];

  final String video;
  final String photo;

  /// A raw photo (DNG) beside each JPEG. Not from the capture keys.
  final bool raw;

  /// 10 bits a colour (HLG) at the levels that use H.265.
  final bool tenBit;

  /// The phone's noise reduction and sharpening off.
  final bool lessProcessed;

  const CameraQuality({
    this.video = 'standard',
    this.photo = 'standard',
    this.raw = false,
    this.tenBit = false,
    this.lessProcessed = false,
  });

  static const CameraQuality standard = CameraQuality();
  static const String extraKey = 'camera.quality';

  static CameraQuality of(VaultSession s) {
    final m = s.extras[extraKey];
    if (m is! Map) return standard;
    String known(Object? v, List<String> names) => names.contains(v) ? v as String : 'standard';
    return CameraQuality(
      video: known(m['video'], videoLevels),
      photo: known(m['photo'], photoLevels),
      raw: m['raw'] == true,
      tenBit: m['tenBit'] == true,
      lessProcessed: m['less'] == true,
    );
  }

  Future<void> save(VaultSession s) => s.putExtra(extraKey, {
        'video': video,
        'photo': photo,
        if (raw) 'raw': true,
        if (tenBit) 'tenBit': true,
        if (lessProcessed) 'less': true,
      });

  /// As the native side takes it (Quality.kt).
  Map<String, Object?> toArguments() => {
        'videoLevel': video,
        'photoLevel': photo,
        'raw': raw,
        'tenBit': tenBit,
        'lessProcessed': lessProcessed,
      };

  CameraQuality copyWith({String? video, String? photo, bool? raw, bool? tenBit, bool? lessProcessed}) => CameraQuality(
        video: video ?? this.video,
        photo: photo ?? this.photo,
        raw: raw ?? this.raw,
        tenBit: tenBit ?? this.tenBit,
        lessProcessed: lessProcessed ?? this.lessProcessed,
      );

  @override
  bool operator ==(Object other) =>
      other is CameraQuality &&
      other.video == video &&
      other.photo == photo &&
      other.raw == raw &&
      other.tenBit == tenBit &&
      other.lessProcessed == lessProcessed;

  @override
  int get hashCode => Object.hash(video, photo, raw, tenBit, lessProcessed);
}

/// The most a photo of this [size] can take, kept outside the vault: a JPEG
/// is never larger than the same picture not packed at all, nor than the
/// largest that is kept there. (RecordingRoom in CameraPlan.kt has the same.)
int photoBytes(({int width, int height}) size) => min(size.width * size.height * 3 ~/ 2, 64 * 1024 * 1024) + 1024 * 1024;
