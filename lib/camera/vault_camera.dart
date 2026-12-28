import 'dart:io';

import 'package:flutter/services.dart';

import 'camera_quality.dart';
import 'time_left.dart';

/// What a level of video quality means with the camera that is open.
class VideoLevelInfo {
  final int width;
  final int height;
  final int fps;

  /// H.265 rather than H.264.
  final bool hevc;
  final bool tenBit;

  /// Of the picture, in bits a second.
  final int bitRate;
  final bool stereo;

  /// Of picture and sound, in bytes a second.
  final int rate;

  /// How long the phone's storage lasts for a recording. The vault may have
  /// less room: see [TimeLeft].
  final Duration left;

  const VideoLevelInfo({
    required this.width,
    required this.height,
    required this.fps,
    required this.hevc,
    required this.tenBit,
    required this.bitRate,
    required this.stereo,
    required this.rate,
    required this.left,
  });

  factory VideoLevelInfo._fromMap(Map<Object?, Object?> m) => VideoLevelInfo(
        width: (m['width'] as num).toInt(),
        height: (m['height'] as num).toInt(),
        fps: (m['fps'] as num).toInt(),
        hevc: m['hevc'] == true,
        tenBit: m['tenBit'] == true,
        bitRate: (m['bitRate'] as num).toInt(),
        stereo: m['stereo'] == true,
        rate: (m['rate'] as num?)?.toInt() ?? 0,
        left: Duration(seconds: (m['secondsLeft'] as num).toInt()),
      );
}

/// What can be set with the camera that is open, as the phone says. What
/// isn't in here isn't shown.
class CameraOffers {
  final double zoomMin;
  final double zoomMax;

  /// Where the zoom changes lens, 1 among them.
  final List<double> zoomStops;

  /// What this camera's 1 is of the phone's usual one (0.6 for a wide lens
  /// that is a camera of its own).
  final double zoomBase;

  /// Lenses the zoom doesn't reach: cameras of their own, opened by [id].
  /// Their zoom counts from the phone's usual one.
  final List<({String id, double zoom})> lenses;

  /// 0: no light; 1: on and off; more: that many strengths.
  final int lightLevels;
  final bool canFocus;

  /// Brightness, in steps of [brightnessStep] stops of light.
  final int brightnessMin;
  final int brightnessMax;
  final double brightnessStep;
  final bool tenBit;

  /// Noise reduction or sharpening can be switched off.
  final bool lessProcessed;

  /// The size of a raw photo, or null: none.
  final ({int width, int height})? raw;
  final Map<String, ({int width, int height})> photoLevels;

  /// Only the levels this camera has, by name.
  final Map<String, VideoLevelInfo> videoLevels;

  const CameraOffers({
    this.zoomMin = 1,
    this.zoomMax = 1,
    this.zoomStops = const [1],
    this.zoomBase = 1,
    this.lenses = const [],
    this.lightLevels = 0,
    this.canFocus = false,
    this.brightnessMin = 0,
    this.brightnessMax = 0,
    this.brightnessStep = 0,
    this.tenBit = false,
    this.lessProcessed = false,
    this.raw,
    this.photoLevels = const {},
    this.videoLevels = const {},
  });

  factory CameraOffers.fromMap(Map<String, Object?> m) {
    ({int width, int height})? size(Object? v) =>
        v is List && v.length == 2 ? (width: (v[0] as num).toInt(), height: (v[1] as num).toInt()) : null;
    int whole(String k) => (m[k] as num?)?.toInt() ?? 0;
    double real(String k, double none) => (m[k] as num?)?.toDouble() ?? none;
    return CameraOffers(
      zoomMin: real('zoomMin', 1),
      zoomMax: real('zoomMax', 1),
      zoomStops: [for (final z in (m['zoomStops'] as List?) ?? const [1]) (z as num).toDouble()],
      zoomBase: real('zoomBase', 1),
      lenses: [
        for (final l in ((m['lenses'] as List?) ?? const []).cast<Map<Object?, Object?>>())
          (id: l['id'] as String, zoom: (l['zoom'] as num).toDouble()),
      ],
      lightLevels: whole('lightLevels'),
      canFocus: m['canFocus'] == true,
      brightnessMin: whole('brightnessMin'),
      brightnessMax: whole('brightnessMax'),
      brightnessStep: real('brightnessStep', 0),
      tenBit: m['tenBit'] == true,
      lessProcessed: m['lessProcessed'] == true,
      raw: size(m['raw']),
      photoLevels: {
        for (final e in ((m['photoLevels'] as Map?) ?? const {}).entries) e.key as String: ?size(e.value),
      },
      videoLevels: {
        for (final e in ((m['videoLevels'] as Map?) ?? const {}).entries)
          e.key as String: VideoLevelInfo._fromMap(e.value as Map<Object?, Object?>),
      },
    );
  }
}

/// How a video being recorded is doing.
class VideoStatus {
  final bool recording;
  final Duration duration;

  /// How long the phone's storage lasts from now on (see [TimeLeft]).
  final Duration left;

  /// Bytes recorded so far, and at most so many a second.
  final int bytes;
  final int rate;

  /// Which part of the recording is being written (a long one is cut).
  final int part;

  /// The phone is so full that a part was ended early, and it has no more
  /// room since: only now may something in the vault give way to it.
  final bool tight;

  /// Its parts that are finished: these can move into the vault meanwhile.
  final List<String> done;

  /// How much picture was lost because the storage was too slow.
  final Duration stalled;

  /// Why it ended by itself; what there is of it is kept. Null while it runs.
  final String? ended;

  /// Android says the phone is getting too hot.
  final bool hot;

  const VideoStatus({
    required this.recording,
    required this.duration,
    required this.left,
    required this.bytes,
    required this.rate,
    required this.part,
    this.tight = false,
    this.done = const [],
    required this.stalled,
    required this.ended,
    required this.hot,
  });
}

/// The seconds before a video, kept in memory while the camera is open.
class SecondsBefore {
  final bool on;

  /// How many there are at most, at the level chosen.
  final Duration keeps;
  final bool sound;

  /// Why they are off although they were asked for: 'hot', 'memory',
  /// 'microphone' (the capture keys are recording) or 'camera'.
  final String? off;
  const SecondsBefore({this.on = false, this.keeps = Duration.zero, this.sound = false, this.off});

  factory SecondsBefore._fromMap(Map<String, Object?> m) => SecondsBefore(
        on: m['on'] == true,
        keeps: Duration(milliseconds: (m['keepsMs'] as num?)?.toInt() ?? 0),
        sound: m['sound'] == true,
        off: m['off'] as String?,
      );
}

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

  /// The size photos get now, or null (when it is open for videos).
  final ({int width, int height})? photo;

  /// Photos come with a raw one, as asked for and offered.
  final bool raw;
  final CameraOffers offers;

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
    this.photo,
    this.raw = false,
    this.offers = const CameraOffers(),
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
        photo: switch (m['photo']) {
          [final num w, final num h] => (width: w.toInt(), height: h.toInt()),
          _ => null,
        },
        raw: m['rawOn'] == true,
        offers: CameraOffers.fromMap(m),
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

  /// For photos, for a [video], or for [both] (the vault's screen).
  /// [located]: whether photos say where they were taken (the vault's
  /// camera); the cover's camera never does. [lens]: one of
  /// [CameraOffers.lenses]. Flash and light are off, whatever they were.
  static Future<CameraInfo> open({
    bool front = false,
    bool video = false,
    bool both = false,
    bool located = true,
    CameraQuality quality = CameraQuality.standard,
    String? lens,
  }) async {
    final m = await _channel.invokeMapMethod<String, Object?>(
        'open', {'front': front, 'video': video, 'both': both, 'located': located, 'lens': ?lens, ...quality.toArguments()});
    return CameraInfo.fromMap(m!);
  }

  /// Waits for the first picture, 5 s at most; whether it came.
  static Future<bool> firstPicture() async {
    try {
      return await _channel.invokeMethod<bool>('firstPicture') ?? false;
    } on PlatformException {
      return false;
    }
  }

  /// Once the location permission has been given with the camera open: from
  /// now on photos and videos can say where.
  static Future<void> locate() async {
    try {
      await _channel.invokeMethod('locate');
    } on PlatformException {
      // The camera was closed meanwhile; it looks again when it opens.
    }
  }

  /// Keeps the last seconds of picture and sound from now on, in memory
  /// only, or stops doing so. The next video begins with them. Off again at
  /// every opening.
  static Future<SecondsBefore> secondsBefore(bool on) async =>
      SecondsBefore._fromMap((await _channel.invokeMapMethod<String, Object?>('early', {'on': on})) ?? const {});

  /// Asked every few seconds while they are kept: a phone that is hot or
  /// short of memory gives them up.
  static Future<SecondsBefore> secondsBeforeStatus() async =>
      SecondsBefore._fromMap((await _channel.invokeMapMethod<String, Object?>('earlyStatus')) ?? const {});

  /// How large a photo during a video of this [level] will be; null: the
  /// phone takes none. (Not while one is recording: [startVideo] says it.)
  static Future<({int width, int height})?> videoPhoto(String level) async =>
      _size(await _channel.invokeMethod<Object?>('videoPhoto', {'level': level}));

  static ({int width, int height})? _size(Object? v) =>
      v is List && v.length == 2 ? (width: (v[0] as num).toInt(), height: (v[1] as num).toInt()) : null;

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

  /// Takes a photo, also during a video if [startVideo] said so: one at a
  /// time, and if it fails the video goes on. The JPEG keeps the camera's
  /// EXIF, and [located] says whether it also says where it was taken.
  ///
  /// With [CameraInfo.raw] and [publicKey] (the vault's recording key)
  /// there is a raw photo beside it, encrypted as it was made and staged
  /// like a video as [raw], to be moved in by
  /// [VaultProvider.importRecordings]; [rawError] says why there isn't.
  static Future<({Uint8List data, int width, int height, bool located, String? raw, String? rawError})> photo(
      {Uint8List? publicKey}) async {
    final m = (await _channel.invokeMapMethod<String, Object?>('photo', {'key': ?publicKey}))!;
    return (
      data: m['data'] as Uint8List,
      width: (m['width'] as num).toInt(),
      height: (m['height'] as num).toInt(),
      located: m['located'] == true,
      raw: m['raw'] as String?,
      rawError: m['rawError'] as String?,
    );
  }

  /// Starts recording video, encrypted to [publicKey] (the vault's
  /// recording key). Returns the staged file's id, whether there's sound,
  /// how large photos during it are (null: this phone takes none), and how
  /// much it has from [before] now ([secondsBefore]).
  /// [goOnWhenFull]: whether it may go on when the phone is full; its
  /// finished parts must then be moved into the vault while it runs.
  static Future<({String id, bool audio, ({int width, int height})? photo, Duration before})> startVideo(Uint8List publicKey,
      {bool audio = true, bool goOnWhenFull = false}) async {
    final m = (await _channel.invokeMapMethod<String, Object?>('startVideo', {
      'key': publicKey,
      'audio': audio,
      'goOnWhenFull': goOnWhenFull,
    }))!;
    return (id: m['id'] as String, audio: m['audio'] == true, photo: _size(m['photo']), before: Duration(milliseconds: (m['beforeMs'] as num?)?.toInt() ?? 0));
  }

  /// The video now running, told that it may go on when the phone is full,
  /// ends then after all: nothing is left that may give way to it.
  static Future<void> goOnNoMore() => _channel.invokeMethod<void>('goOnNoMore');

  /// How the video being recorded is doing; asked for about once a second.
  static Future<VideoStatus> videoStatus() async {
    final m = (await _channel.invokeMapMethod<String, Object?>('videoStatus'))!;
    int whole(String k) => (m[k] as num?)?.toInt() ?? 0;
    return VideoStatus(
      recording: m['recording'] == true,
      duration: Duration(milliseconds: whole('durationMs')),
      left: Duration(seconds: whole('secondsLeft')),
      bytes: whole('bytes'),
      rate: whole('rate'),
      part: whole('part'),
      tight: m['tight'] == true,
      done: [for (final id in m['done'] as List? ?? const []) id as String],
      stalled: Duration(milliseconds: whole('stalledMs')),
      ended: m['ended'] as String?,
      hot: m['hot'] == true,
    );
  }

  /// Stops and finishes the staged files; of a video that ended by itself,
  /// what it came to. [ids]: of all its parts, in order. [error] says why
  /// it ended early, [stalled] how much picture was lost because the
  /// storage was too slow, [soundMissing] how much sound.
  static Future<({String id, List<String> ids, Duration duration, Duration stalled, Duration soundMissing, String? error})?> stopVideo() async {
    final m = await _channel.invokeMapMethod<String, Object?>('stopVideo');
    if (m == null) return null;
    return (
      id: m['id'] as String,
      ids: [...((m['ids'] as List?) ?? [m['id']]).cast<String>()],
      duration: Duration(milliseconds: (m['durationMs'] as num?)?.toInt() ?? 0),
      stalled: Duration(milliseconds: (m['stalledMs'] as num?)?.toInt() ?? 0),
      soundMissing: Duration(milliseconds: (m['soundMissingMs'] as num?)?.toInt() ?? 0),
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

  /// The light. [strength], from 0 to 1, where the phone has strengths.
  static Future<bool> torch(bool on, {double strength = 1}) async =>
      await _channel.invokeMethod<bool>('torch', {'on': on, 'strength': strength}) ?? false;

  /// The flash for photos: 'off', 'auto' or 'on'. Returns what is set.
  static Future<String> flash(String mode) async => await _channel.invokeMethod<String>('flash', {'mode': mode}) ?? 'off';

  /// Only the latest of several calls counts, so it can follow a finger.
  static Future<void> zoom(double ratio) => _channel.invokeMethod('zoom', {'ratio': ratio});

  /// Focuses, and measures the light, at [x], [y] of the upright preview
  /// (0..1 from its top left). It goes back to following the scene after
  /// 5 seconds, or, with [hold], when asked to. Whether it found focus.
  static Future<bool> focus(double x, double y, {bool hold = false}) async =>
      await _channel.invokeMethod<bool>('focus', {'x': x, 'y': y, 'hold': hold}) ?? false;

  /// Back to following the scene.
  static Future<void> followFocus() => _channel.invokeMethod('focus', const <String, Object?>{});

  /// In [CameraOffers.brightnessStep]s; returns what is set.
  static Future<int> brightness(int steps) async => await _channel.invokeMethod<int>('brightness', {'steps': steps}) ?? 0;

  /// Stops any video (it's kept) and releases the camera.
  static Future<void> close() => _channel.invokeMethod('close');
}
