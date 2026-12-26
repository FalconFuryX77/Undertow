import 'package:gesture_unlock/text/texts.g.dart';

import '../vault/vault_room.dart';

/// How long a video can still be, as an estimate: until the phone's storage
/// is too full to go on, or until the vault can't take all of it, whichever
/// comes first. Which of the two it is, is not said (docs/CAMERA_DESIGN.md
/// §3.1), only when the vault is full.
///
/// It counts with the rate the encoder is told to keep to. A quiet scene
/// takes less, so there may be more time than this says, not less.
class TimeLeft {
  /// A part's size at most (RecordingRoom.PART_BYTES in CameraPlan.kt).
  static const int partBytes = 2000000000;

  final Duration left;

  /// The vault can take no more: what is recorded from now on waits,
  /// encrypted, outside it. [left] is then the time until the phone's
  /// storage ends the recording.
  final bool vaultFull;

  const TimeLeft(this.left, {this.vaultFull = false});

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
    if (rate <= 0) return TimeLeft(phone);
    final longest = phoneFree == null ? room.total : room.longestRecording(phoneFree: phoneFree, partBytes: partBytes);
    final vault = Duration(seconds: longest > recorded ? (longest - recorded) ~/ rate : 0);
    if (vault == Duration.zero) return TimeLeft(phone, vaultFull: true);
    return TimeLeft(vault < phone ? vault : phone);
  }

  /// "about 3 min": rounded down, and no finer than an estimate is.
  static String about(Duration d) {
    final s = d.inSeconds, m = d.inMinutes, h = d.inHours;
    if (h >= 10) return Tx.moreThanTenHours;
    if (h >= 2) return Tx.aboutXH(h);
    if (h == 1) return m < 70 ? Tx.aboutXH(1) : Tx.aboutXHXMin(1, (m - 60) ~/ 10 * 10);
    if (m >= 1) return Tx.aboutXMin(m);
    return s >= 10 ? Tx.aboutXS(s ~/ 10 * 10) : Tx.lessThanTenSeconds;
  }

  String text({required bool recording}) {
    if (vaultFull) return recording ? Tx.waitsForRoomXLeft(about(left)) : Tx.noRoomWhatYouRecordWaits;
    return recording ? Tx.xLeft(about(left)) : Tx.roomForX(about(left));
  }

  /// Time to look at it.
  bool soon({required bool recording}) => vaultFull || left < Duration(minutes: recording ? 2 : 1);
}
