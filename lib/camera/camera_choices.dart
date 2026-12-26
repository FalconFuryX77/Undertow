import '../recorder/vault_recorder.dart';
import '../vault/vault_container.dart';

/// What a tap on the camera's picture does.
enum PictureTap { video, photo, focus }

/// How the vault's owner wants its camera to behave. Kept in the vault, for
/// each vault its own; what pictures and videos are like is in
/// CameraQuality. Flash and light are not among it: they are off whenever
/// the camera opens.
class CameraChoices {
  final PictureTap tap;

  /// A video begins as soon as the camera has opened and shows a picture.
  final bool recordAtOnce;

  /// A short buzz when a video begins and when it ends. Until it is chosen
  /// here, as for the capture keys.
  final bool buzz;
  final bool _buzzChosen;

  const CameraChoices({this.tap = PictureTap.video, this.recordAtOnce = false, this.buzz = true})
      : _buzzChosen = false;
  const CameraChoices._(this.tap, this.recordAtOnce, this.buzz, this._buzzChosen);

  static const String extraKey = 'camera.choices';

  static CameraChoices of(VaultSession s) {
    final v = s.extras[extraKey], m = v is Map ? v : const {};
    final buzz = m['buzz'];
    return CameraChoices._(
      PictureTap.values.asNameMap()[m['tap']] ?? PictureTap.video,
      m['atOnce'] == true,
      buzz is bool ? buzz : RecordingKeys.vibrate(s),
      buzz is bool,
    );
  }

  Future<void> save(VaultSession s) => s.putExtra(extraKey, {
        'tap': tap.name,
        if (recordAtOnce) 'atOnce': true,
        if (_buzzChosen) 'buzz': buzz,
      });

  CameraChoices copyWith({PictureTap? tap, bool? recordAtOnce, bool? buzz}) => CameraChoices._(
        tap ?? this.tap,
        recordAtOnce ?? this.recordAtOnce,
        buzz ?? this.buzz,
        _buzzChosen || buzz != null,
      );
}
