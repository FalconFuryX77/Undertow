import 'dart:io';

import 'package:flutter/services.dart';

/// What the opened camera offers (from VaultCamera.kt).
class CameraInfo {
  final int textureId;

  /// Preview buffer size, in the sensor's orientation (usually landscape).
  final int width;
  final int height;
  final int sensorOrientation;

  /// Whether Flutter applies the buffer's rotation itself; if not, the
  /// preview is turned by [sensorOrientation] (and mirrored for the front
  /// camera) in Dart.
  final bool handlesRotation;
  final bool front;
  final bool canSwitch;
  final bool hasFlash;
  final bool video;

  const CameraInfo({
    required this.textureId,
    required this.width,
    required this.height,
    required this.sensorOrientation,
    required this.handlesRotation,
    required this.front,
    required this.canSwitch,
    required this.hasFlash,
    required this.video,
  });

  factory CameraInfo.fromMap(Map<String, Object?> m) => CameraInfo(
        textureId: (m['textureId'] as num).toInt(),
        width: (m['width'] as num).toInt(),
        height: (m['height'] as num).toInt(),
        sensorOrientation: (m['sensorOrientation'] as num?)?.toInt() ?? 90,
        handlesRotation: m['handlesRotation'] == true,
        front: m['front'] == true,
        canSwitch: m['canSwitch'] == true,
        hasFlash: m['hasFlash'] == true,
        video: m['video'] == true,
      );
}

/// The in-vault camera. Photos come back as JPEG bytes with all their
/// metadata (time, camera, settings, and where, if the location permission
/// is given); videos are encrypted to the vault's recording key as they're
/// recorded and staged like hidden recordings, then moved in by
/// [VaultProvider.importRecordings].
class VaultCamera {
  static const MethodChannel _channel = MethodChannel('app.media/camera');

  static bool get isAvailable => Platform.isAndroid;

  /// [located]: whether photos say where they were taken (the vault's
  /// camera); the cover's camera never does.
  static Future<CameraInfo> open({bool front = false, bool video = false, bool located = true}) async {
    final m = await _channel.invokeMapMethod<String, Object?>('open', {'front': front, 'video': video, 'located': located});
    return CameraInfo.fromMap(m!);
  }

  /// Waits until the exposure has settled, 0.7 s at most: a photo taken the
  /// instant the camera opens is dark. Only for one asked for before that
  /// ([photo] itself never waits). Returns whether it settled in time; if it
  /// can't be told, the photo is taken all the same.
  static Future<bool> settle() async {
    try {
      return await _channel.invokeMethod<bool>('settle') ?? false;
    } on PlatformException {
      return false;
    }
  }

  /// Takes a photo. The JPEG keeps the camera's EXIF, and [located] says
  /// whether it also says where it was taken.
  static Future<({Uint8List data, int width, int height, bool located})> photo() async {
    final m = (await _channel.invokeMapMethod<String, Object?>('photo'))!;
    return (
      data: m['data'] as Uint8List,
      width: (m['width'] as num).toInt(),
      height: (m['height'] as num).toInt(),
      located: m['located'] == true,
    );
  }

  /// Starts recording video, encrypted to [publicKey] (the vault's
  /// recording key). Returns the staged file's id and whether there's sound.
  static Future<({String id, bool audio})> startVideo(Uint8List publicKey, {bool audio = true}) async {
    final m = (await _channel.invokeMapMethod<String, Object?>('startVideo', {'key': publicKey, 'audio': audio}))!;
    return (id: m['id'] as String, audio: m['audio'] == true);
  }

  /// Stops and finishes the staged file. [error] says why it ended early.
  static Future<({String id, Duration duration, String? error})?> stopVideo() async {
    final m = await _channel.invokeMapMethod<String, Object?>('stopVideo');
    if (m == null) return null;
    return (
      id: m['id'] as String,
      duration: Duration(milliseconds: (m['durationMs'] as num?)?.toInt() ?? 0),
      error: m['error'] as String?,
    );
  }

  /// The cover's camera: an ordinary video, straight into DCIM/Camera on
  /// the phone (not the vault). Returns whether it has sound.
  static Future<bool> startPlainVideo({bool audio = true}) async {
    final m = (await _channel.invokeMapMethod<String, Object?>('startPlainVideo', {'audio': audio}))!;
    return m['audio'] == true;
  }

  /// Stops it and makes it visible in the phone's gallery.
  static Future<void> stopPlainVideo() => _channel.invokeMethod('stopPlainVideo');

  static Future<bool> torch(bool on) async => await _channel.invokeMethod<bool>('torch', {'on': on}) ?? false;

  /// Stops any video (it's kept) and releases the camera.
  static Future<void> close() => _channel.invokeMethod('close');
}
