#!/usr/bin/env bash
# Exports into documents picked with Android's "save as" picker (content://
# addresses): runs integration_test/saf_export_device_test.dart and presses
# "Save" in the system picker each time the test opens it. The test writes
# two documents of its own into the picker's default folder (Downloads on
# the emulator) and deletes both itself.
#
# Usage: tool/saf_export_test.sh <device-id>
set -uo pipefail
DEVICE="${1:?device id}"
ADB="${ADB:-adb}"
LOG="build/tmp/saf_export_device.log"
mkdir -p build/tmp
: > "$LOG"

press_save() { # finds the picker's Save button and taps it; true if it did
  "$ADB" -s "$DEVICE" shell uiautomator dump /data/local/tmp/saf_ui.xml >/dev/null 2>&1 || return 1
  local xml; xml="$("$ADB" -s "$DEVICE" shell cat /data/local/tmp/saf_ui.xml 2>/dev/null)"
  "$ADB" -s "$DEVICE" shell rm -f /data/local/tmp/saf_ui.xml >/dev/null 2>&1
  local b; b="$(printf '%s' "$xml" | tr '>' '\n' | grep -iE 'text="save"' | grep -oE 'bounds="\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]"' | head -n 1)"
  [ -n "$b" ] || return 1
  local n; n=($(printf '%s' "$b" | grep -oE '[0-9]+'))
  "$ADB" -s "$DEVICE" shell input tap $(( (n[0] + n[2]) / 2 )) $(( (n[1] + n[3]) / 2 ))
  echo "pressed Save at $(( (n[0] + n[2]) / 2 )),$(( (n[1] + n[3]) / 2 ))"
}

bash "$(dirname "$0")/device_test.sh" integration_test/saf_export_device_test.dart "$DEVICE" > "$LOG" 2>&1 &
RUN=$!
handled=""
while kill -0 $RUN 2>/dev/null; do
  for p in $(grep -oE '^\[saf\] picker [0-9]+' "$LOG" | awk '{print $3}'); do
    case " $handled " in *" $p "*) continue;; esac
    for _ in $(seq 1 40); do press_save && break; sleep 0.5; done
    handled="$handled $p"
  done
  sleep 0.5
done
wait $RUN
STATUS=$?
grep -E '^\[saf\]|All tests passed|Some tests failed|Expected|Actual' "$LOG"
exit $STATUS
