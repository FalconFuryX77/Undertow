#!/usr/bin/env bash
# Runs integration_test/capture_keys_device_test.dart and plays the user's
# part: when the test prints "[cap] <keys>", the volume keys are pressed
# ("down", "up", "down down"); "hold-down" holds volume-down for 1.5 s;
# "screen-off ..." turns the screen off first; "wake" wakes it.
#
# Holding a button and pressing with the screen off need *hardware* key
# events. `input keyevent` injects keys, which Android does not deliver to
# media sessions while the screen is dark, and which cannot be held. So:
#   * on an emulator, the script gets root and writes to the keyboard
#     device, exactly what a real button does, and runs every phase;
#   * on a physical phone, those two phases are skipped.
#
# Usage: tool/capture_keys_test.sh <device-id>
set -uo pipefail

DEVICE="${1:?device id}"
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
# Kept, with the phone's own log beside it: only the recorder's debug lines
# ("rec: volume N", "rec: screenOn=...") tell a lost key from a failed photo.
OUT="build/tmp/capture_keys_$(date +%m%d_%H%M%S)"
mkdir -p "$OUT"
LOG="$OUT/test.log"

source "$(dirname "$0")/phone_guard.sh"
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1

EMULATOR=0
KEYDEV=""
case "$DEVICE" in
  emulator-*)
    EMULATOR=1
    "$ADB" -s "$DEVICE" root >/dev/null 2>&1
    sleep 2
    "$ADB" -s "$DEVICE" wait-for-device
    KEYDEV="$("$ADB" -s "$DEVICE" shell getevent -pl 2>/dev/null | tr -d '\r' |
      awk '/^add device/{d=$4} /KEY_VOLUMEDOWN/{print d; exit}')"
    ;;
esac
HARDWARE=false
[ -n "$KEYDEV" ] && HARDWARE=true

"$ADB" -s "$DEVICE" forward --remove-all >/dev/null 2>&1 || true
"$ADB" -s "$DEVICE" logcat -T 1 -v threadtime > "$OUT/logcat.txt" 2>/dev/null &
LOGCAT=$!
ADB="$ADB" bash "$(dirname "$0")/device_test.sh" integration_test/capture_keys_device_test.dart "$DEVICE" \
  --dart-define=HARDWARE_KEYS=$HARDWARE > "$LOG" 2>&1 &
TEST=$!

# press 114 115 ...: Linux key codes, 114 volume-down, 115 volume-up, one
# second apart (nothing depends on the time between presses any more).
press() {
  local c
  if [ -n "$KEYDEV" ]; then
    local cmd=""
    for c in "$@"; do
      cmd="$cmd sendevent $KEYDEV 1 $c 1; sendevent $KEYDEV 0 0 0; sendevent $KEYDEV 1 $c 0; sendevent $KEYDEV 0 0 0; sleep 1;"
    done
    "$ADB" -s "$DEVICE" shell "$cmd"
  else
    local names=""
    for c in "$@"; do
      if [ "$c" = 115 ]; then names="$names KEYCODE_VOLUME_UP"; else names="$names KEYCODE_VOLUME_DOWN"; fi
    done
    "$ADB" -s "$DEVICE" shell input keyevent $names
  fi
}

hold_down() {
  "$ADB" -s "$DEVICE" shell "sendevent $KEYDEV 1 114 1; sendevent $KEYDEV 0 0 0; sleep 1.5; sendevent $KEYDEV 1 114 0; sendevent $KEYDEV 0 0 0"
}

handled=0
while kill -0 "$TEST" 2>/dev/null; do
  mapfile -t asks < <(grep -E '^\[cap\] (down|up|hold-down|screen-off|wake)' "$LOG")
  while [ "$handled" -lt "${#asks[@]}" ]; do
    ask="${asks[$handled]#\[cap\] }"
    case "$ask" in
      wake*)
        "$ADB" -s "$DEVICE" shell input keyevent KEYCODE_WAKEUP
        # Only dismisses a lock screen that has no PIN (the emulator's).
        "$ADB" -s "$DEVICE" shell wm dismiss-keyguard >/dev/null 2>&1 || true ;;
      hold-down*) hold_down ;;
      *)
        if [[ "$ask" == screen-off* ]]; then
          screen_off_listening "$ADB" "$DEVICE" "$PKG"
          ask="${ask#screen-off }"
        fi
        codes=()
        for word in $ask; do
          [ "$word" = up ] && codes+=(115)
          [ "$word" = down ] && codes+=(114)
        done
        press "${codes[@]}" ;;
    esac
    echo "script: answered \"[cap] ${asks[$handled]#\[cap\] }\""
    handled=$((handled + 1))
  done
  sleep 0.3
done
wait "$TEST"
STATUS=$?
"$ADB" -s "$DEVICE" shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true
kill "$LOGCAT" 2>/dev/null || true
if [ "$EMULATOR" = 1 ]; then "$ADB" -s "$DEVICE" unroot >/dev/null 2>&1 || true; fi
# With the lines after a match: Flutter wraps the failure message, and its
# end (photos=, error=) is the part that explains it.
grep -A 2 -E "^\[cap\]|All tests passed|Some tests failed|Timed out|Expected|Actual|EXCEPTION|STOP|reason" "$LOG"
if [ "$STATUS" != 0 ]; then
  echo "-- the recorder's own lines:"
  grep -aE " rec +: " "$OUT/logcat.txt" | tail -40
fi
echo "log: $LOG (the phone's: logcat.txt beside it)"
exit $STATUS
