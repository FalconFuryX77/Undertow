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
PKG="${PKG:-com.videotrimmer.local}"
OUT="build/tmp/saf_export_$(date +%m%d_%H%M%S)"
LOG="$OUT/test.log"
PICKER_LIMIT="${PICKER_LIMIT:-90}" # seconds for one picker, normally under 10
mkdir -p "$OUT"
: > "$LOG"
# Git Bash turns an argument like /data/local/tmp/x into C:/Program
# Files/Git/data/... for adb: every dump failed, Save was never found, and
# the script waited for ever.
padb() { MSYS_NO_PATHCONV=1 "$ADB" -s "$DEVICE" "$@"; }

dump_ui() { # the screen's elements into $OUT/ui.xml; what went wrong into $OUT/ui.err
  rm -f "$OUT/ui.xml"
  padb shell "uiautomator dump /data/local/tmp/saf_ui.xml" > "$OUT/ui.err" 2>&1
  padb shell "cat /data/local/tmp/saf_ui.xml && rm -f /data/local/tmp/saf_ui.xml" > "$OUT/ui.xml" 2>> "$OUT/ui.err"
}

press_save() { # finds the picker's Save button and taps it; true if it did
  dump_ui || return 1
  local b; b="$(tr '>' '\n' < "$OUT/ui.xml" | grep -iE 'text="save"' | grep -oE 'bounds="\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]"' | head -n 1)"
  [ -n "$b" ] || return 1
  local n; n=($(printf '%s' "$b" | grep -oE '[0-9]+'))
  padb shell input tap $(( (n[0] + n[2]) / 2 )) $(( (n[1] + n[3]) / 2 ))
  echo "pressed Save at $(( (n[0] + n[2]) / 2 )),$(( (n[1] + n[3]) / 2 ))"
}

running() { kill -0 "$RUN" 2>/dev/null; }

give_up() { # says what was on the screen, and ends the test instead of waiting
  echo "FAIL: picker $1: no document after $PICKER_LIMIT s"
  padb exec-out screencap -p > "$OUT/screen.png"
  dump_ui
  echo "  screen: $OUT/screen.png, elements: $OUT/ui.xml, uiautomator: $(tr -d '\r' < "$OUT/ui.err" | head -n 1)"
  padb shell "dumpsys power 2>/dev/null | grep -m1 mWakefulness=; dumpsys window 2>/dev/null | grep -m1 mCurrentFocus" | tr -d '\r'
  # Back cancels the picker, and the test fails by itself; else stop the app.
  padb shell input keyevent KEYCODE_BACK
  for _ in $(seq 1 30); do running || return; sleep 1; done
  padb shell am force-stop "$PKG"
  for _ in $(seq 1 60); do running || return; sleep 1; done
  kill "$RUN" 2>/dev/null
}

bash "$(dirname "$0")/device_test.sh" integration_test/saf_export_device_test.dart "$DEVICE" > "$LOG" 2>&1 &
RUN=$!
FAILED=0
handled=0
while running && [ "$FAILED" = 0 ]; do
  # Done with a picker only when the test has its document: a tap can miss.
  if [ "$(grep -cE '^\[saf\] picker [0-9]+' "$LOG")" -gt "$handled" ]; then
    until_=$((SECONDS + PICKER_LIMIT))
    while running && [ "$(grep -cE '^\[saf\] picked ' "$LOG")" -le "$handled" ]; do
      if [ "$SECONDS" -ge "$until_" ]; then give_up $((handled + 1)); FAILED=1; break; fi
      press_save && sleep 2
      sleep 0.5
    done
    handled=$((handled + 1))
  fi
  sleep 0.5
done
wait "$RUN"
STATUS=$?
[ "$FAILED" = 0 ] || STATUS=1
grep -E '^\[saf\]|All tests passed|Some tests failed|Expected|Actual' "$LOG"
echo "log: $LOG"
exit $STATUS
