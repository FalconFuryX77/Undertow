import 'package:flutter/services.dart';

/// The sound of a vault video, as an M4A waiting to be moved in ("Save only
/// the audio"; PreviewMaker.kt). The phone reads the video from the vault's
/// own loopback stream and stages the sound in a file sealed to a key that
/// exists only in its memory; [read] hands the M4A out from there. Nothing
/// readable is written to storage, and a long video is never held whole.
class VideoSound {
  static const MethodChannel _ch = MethodChannel('app.media/thumbs');

  final int _id;
  final int length;

  /// The video's own AAC frames, untouched. False: the sound was in another
  /// format and was converted to AAC.
  final bool copied;

  const VideoSound._(this._id, this.length, this.copied);

  /// Takes the sound out of the video at [url]. [tag] names the work, so
  /// that [stop] can end it at any moment.
  static Future<VideoSound> take(Uri url, String tag) async {
    try {
      final r = (await _ch.invokeMapMethod<String, Object?>('sound', {'url': url.toString(), 'tag': tag}))!;
      return VideoSound._(r['id'] as int, (r['length'] as num).toInt(), r['copied'] == true);
    } on PlatformException catch (e) {
      throw switch (e.code) {
        'silent' => const NoSoundException(),
        'full' => const PhoneFullException(),
        'stopped' => const SoundStopped(),
        _ => SoundUnreadableException(e.message),
      };
    }
  }

  /// Ends the work named [tag] at once, if it still runs: [take] then
  /// throws [SoundStopped]. What was staged is overwritten and deleted.
  static Future<void> stop(String tag) => _ch.invokeMethod<void>('stop', {'tag': tag});

  /// The next bytes of the M4A (at most [max]); empty at the end.
  Future<Uint8List> read(int max) async =>
      await _ch.invokeMethod<Uint8List>('read', {'id': _id, 'max': max}) ?? Uint8List(0);

  Future<void> close() => _ch.invokeMethod<void>('close', {'id': _id});
}

/// The video has no sound that Android can find.
class NoSoundException implements Exception {
  const NoSoundException();
}

/// The phone has no storage left.
class PhoneFullException implements Exception {
  const PhoneFullException();
}

/// Neither copied nor converted: this phone can't read the format.
class SoundUnreadableException implements Exception {
  /// For logs and tests. Not shown to the user.
  final String? cause;
  const SoundUnreadableException([this.cause]);
}

/// Stopped by the user; nothing was saved.
class SoundStopped implements Exception {
  const SoundStopped();
}
