#!/usr/bin/env bash
# Runs integration_test/camera_controls_device_test.dart, and opens the
# phone's own camera app when the test prints "[ctl] take", to take the
# camera away from a recording.
#
# Usage: tool/camera_controls_test.sh <device-id>
set -uo pipefail

DEVICE="${1:?device id}"
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
OUT="build/tmp/camera_controls_$(date +%m%d_%H%M%S)"
mkdir -p "$OUT"
LOG="$OUT/test.log"

source "$(dirname "$0")/phone_guard.sh"
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1

"$ADB" -s "$DEVICE" logcat -T 1 -v threadtime > "$OUT/logcat.txt" 2>/dev/null &
LOGCAT=$!
ADB="$ADB" bash "$(dirname "$0")/device_test.sh" integration_test/camera_controls_device_test.dart "$DEVICE" > "$LOG" 2>&1 &
TEST=$!
taken=0
while kill -0 "$TEST" 2>/dev/null; do
  if [ "$taken" = 0 ] && grep -q '^\[ctl\] take$' "$LOG"; then
    "$ADB" -s "$DEVICE" shell am start -a android.media.action.STILL_IMAGE_CAMERA < /dev/null
    taken=1
  fi
  sleep 0.5
done
wait "$TEST"
STATUS=$?
[ "$taken" = 1 ] && "$ADB" -s "$DEVICE" shell input keyevent KEYCODE_HOME < /dev/null
kill "$LOGCAT" 2>/dev/null || true
grep -E -A 3 "^\[ctl\]|All tests passed|Some tests failed|Expected|EXCEPTION|STOP|Error:" "$LOG" | cut -c1-400
echo "log: $LOG (the phone's: logcat.txt beside it)"
echo "status $STATUS"
exit "$STATUS"
