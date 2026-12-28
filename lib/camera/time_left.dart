import 'package:gesture_unlock/text/texts.g.dart';

import '../vault/vault_room.dart';

enum LeftTone { plenty, soon, last }

/// How long a video can still be, as an estimate: until the phone's storage
/// is too full to go on, or until the vault can't take all of it, whichever
/// comes first. Which of the two it is, is not said (docs/CAMERA_DESIGN.md
/// §3.1), only when the vault is full.
///
/// It counts with the rate the encoder is told to keep to. A quiet scene
/// takes less, so there may be more time than this says, not less.
class TimeLeft {
  /// A part's size at most, and what a recording leaves free beside the
  /// largest part (RecordingRoom in CameraPlan.kt).
  static const int partBytes = 2000000000;
  static const int spareBytes = 300 * 1024 * 1024;

  /// "Storage almost full" from here on: early enough to stop and make room,
  /// or to finish what one is at.
  static const Duration soonBefore = Duration(minutes: 10);
  static const Duration soonDuring = Duration(minutes: 5);

  /// And the last call, before and during.
  static const Duration last = Duration(minutes: 1);

  final Duration left;

  /// How long the phone's storage lasts: then a recording ends by itself.
  final Duration phone;

  /// The vault can take no more: what is recorded from now on waits,
  /// encrypted, outside it. [left] is then the time until the phone's
  /// storage ends the recording.
  final bool vaultFull;

  const TimeLeft(this.left, {this.vaultFull = false, Duration? phone}) : phone = phone ?? left;

  /// [phone]: how long the phone's storage lasts. [phoneFree]: what was free
  /// on the phone before the recording began (null: not known). [recorded]:
  /// the bytes it has so far.
  factory TimeLeft.of({
    required int rate,
    required Duration phone,
    required VaultRoom room,
    required int? phoneFree,
    int recorded = 0,
  }) {
    if (rate <= 0) return TimeLeft(phone, phone: phone);
    final longest = phoneFree == null ? room.total : room.longestRecording(phoneFree: phoneFree, partBytes: partBytes);
    final vault = Duration(seconds: longest > recorded ? (longest - recorded) ~/ rate : 0);
    if (vault == Duration.zero) return TimeLeft(phone, vaultFull: true, phone: phone);
    return TimeLeft(vault < phone ? vault : phone, phone: phone);
  }

  /// How long the phone's storage would last for a recording that begins
  /// now, with [free] bytes free (RecordingRoom.secondsLeft in CameraPlan.kt).
  static Duration phoneLasts({required int free, required int rate}) {
    final room = free - spareBytes;
    if (room <= 0 || rate <= 0) return Duration.zero;
    // Until a part is full it is needed twice: once more to move it in.
    final part = room ~/ 2;
    return Duration(seconds: (part <= partBytes ? part : room - partBytes) ~/ rate);
  }

  /// There is storage for a video at all. If there is none the video isn't
  /// begun, rather than ended at once.
  bool get canRecord => phone >= const Duration(seconds: 10);

  /// "about 3 min": rounded down, and no finer than an estimate is.
  static String about(Duration d) {
    final s = d.inSeconds, m = d.inMinutes, h = d.inHours;
    if (h >= 10) return Tx.moreThanTenHours;
    if (h >= 2) return Tx.aboutXH(h);
    if (h == 1) return m < 70 ? Tx.aboutXH(1) : Tx.aboutXHXMin(1, (m - 60) ~/ 10 * 10);
    if (m >= 1) return Tx.aboutXMin(m);
    return s >= 10 ? Tx.aboutXS(s ~/ 10 * 10) : Tx.lessThanTenSeconds;
  }

  /// "Storage almost full" is said without saying whose: see above.
  bool almostFull({required bool recording}) => left < (recording ? soonDuring : soonBefore);

  String text({required bool recording}) {
    if (!recording && !canRecord) return Tx.noStorageForAVideo;
    final low = almostFull(recording: recording), t = about(left);
    final what = vaultFull
        ? (recording ? Tx.waitsForRoomXLeft(t) : Tx.noRoomWhatYouRecordWaits)
        : recording
            ? Tx.xLeft(t)
            : low
                ? Tx.roomForXInALine(t)
                : Tx.roomForX(t);
    return low ? Tx.storageAlmostFullX(what) : what;
  }

  /// At the top, between the buttons: "about 34 min left", and during a
  /// video, after how long it has been, "32 min left".
  String short({required bool recording}) =>
      Tx.xLeft(recording ? about(left).replaceFirst(RegExp('^about '), '') : about(left));

  /// [text] says more than [short] does.
  bool worthSaying({required bool recording}) => vaultFull || almostFull(recording: recording);

  /// How much it should stand out.
  LeftTone tone({required bool recording}) => left < last
      ? LeftTone.last
      : vaultFull || almostFull(recording: recording)
          ? LeftTone.soon
          : LeftTone.plenty;
}
