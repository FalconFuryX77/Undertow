#!/usr/bin/env bash
# Runs integration_test/stage3b_device_test.dart and photographs each screen
# it announces ("[shot] <name>") into build/tmp/stage3b_shots/<name>.png.
# The test runs with SECURE_WINDOW=false (tool/device_test.sh), or the
# screenshots would be black.
#
# Usage: tool/stage3b_shots.sh <device-id>
set -uo pipefail
DEVICE="${1:?device id}"
ADB="${ADB:-adb}"
OUT="build/tmp/stage3b_shots"
LOG="build/tmp/stage3b_device.log"
mkdir -p "$OUT"
: > "$LOG"
bash "$(dirname "$0")/device_test.sh" integration_test/stage3b_device_test.dart "$DEVICE" > "$LOG" 2>&1 &
RUN=$!
taken=""
while kill -0 $RUN 2>/dev/null; do
  for name in $(grep -oE '^\[shot\] [a-z_0-9]+' "$LOG" | awk '{print $2}'); do
    case " $taken " in *" $name "*) continue;; esac
    "$ADB" -s "$DEVICE" exec-out screencap -p > "$OUT/$name.png" 2>/dev/null && echo "shot $name"
    taken="$taken $name"
  done
  sleep 0.3
done
wait $RUN
STATUS=$?
grep -E "All tests passed|Some tests failed|\[E\]|Expected|Actual" "$LOG" | head -20
exit $STATUS
