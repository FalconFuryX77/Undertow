#!/usr/bin/env bash
# Exports several items into a folder picked with Android's folder picker:
# runs integration_test/export_several_device_test.dart. This script makes
# a new folder in Download, with a "photo.jpg" of its own in it, presses
# "Use this folder" and "Allow" for the test, compares the exported files
# with what the test says they should be, and takes the folder away again.
# It touches nothing else there.
#
# BIG_MB=1024 also measures one file of that many MB (it needs a little more
# than twice that much free on the device).
#
# Usage: [BIG_MB=n] tool/export_several_test.sh <device-id>
set -uo pipefail
DEVICE="${1:?device id}"
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
STAMP="$(date +%m%d_%H%M%S)"
OUT="build/tmp/export_several_$STAMP"
LOG="$OUT/test.log"
NAME="undertow-test-$STAMP"
DIR="/sdcard/Download/$NAME"
PICKER_LIMIT="${PICKER_LIMIT:-90}" # seconds for the picker, normally under 10
mkdir -p "$OUT"
: > "$LOG"
# (Without its own stdin, adb would eat the list a loop here reads.)
padb() { MSYS_NO_PATHCONV=1 "$ADB" -s "$DEVICE" "$@" < /dev/null; }

padb shell "[ ! -e $DIR ] && mkdir $DIR && printf untouched > $DIR/photo.jpg" || { echo "FAIL: can't make $DIR"; exit 1; }
# Only what this script and the test made, by name, then the folder, empty.
tidy() { padb shell "rm -f $DIR/photo.jpg $DIR/go; rmdir $DIR" || echo "left on the device: $DIR"; }

press() { # finds a button by its text and taps it; true if it did
  padb shell "uiautomator dump /data/local/tmp/several_ui.xml" > "$OUT/ui.err" 2>&1
  padb shell "cat /data/local/tmp/several_ui.xml && rm -f /data/local/tmp/several_ui.xml" > "$OUT/ui.xml" 2>> "$OUT/ui.err"
  local b; b="$(tr '>' '\n' < "$OUT/ui.xml" | grep -iE "text=\"$1\"" | grep -oE 'bounds="\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]"' | head -n 1)"
  [ -n "$b" ] || return 1
  local n; n=($(printf '%s' "$b" | grep -oE '[0-9]+'))
  padb shell input tap $(( (n[0] + n[2]) / 2 )) $(( (n[1] + n[3]) / 2 ))
  echo "pressed $1"
}

running() { kill -0 "$RUN" 2>/dev/null; }

bash "$(dirname "$0")/device_test.sh" integration_test/export_several_device_test.dart "$DEVICE" \
  --dart-define=EXPORT_FOLDER="$NAME" --dart-define=EXPORT_BIG_MB="${BIG_MB:-0}" > "$LOG" 2>&1 &
RUN=$!
FAILED=0
picked=0
looked=0
same=0
until_=0
while running; do
  if [ "$picked" = 0 ] && grep -q '^\[several\] picker' "$LOG"; then
    [ "$until_" = 0 ] && until_=$((SECONDS + PICKER_LIMIT))
    if grep -q '^\[several\] picked' "$LOG"; then
      picked=1
    elif [ "$SECONDS" -ge "$until_" ]; then
      echo "FAIL: no folder after $PICKER_LIMIT s"
      padb exec-out screencap -p > "$OUT/screen.png"
      FAILED=1
      picked=1
      padb shell input keyevent KEYCODE_BACK
      sleep 2
      padb shell am force-stop "$PKG"
    else
      { press "allow" || press "use this folder"; } && sleep 1
    fi
  fi
  if [ "$looked" = 0 ] && grep -q '^\[several\] look' "$LOG"; then
    looked=1
    while read -r _ _ hash size name; do
      got="$(padb shell "sha256sum '$DIR/$name' | cut -d' ' -f1; stat -c %s '$DIR/$name'" | tr -d '\r' | tr '\n' ' ')"
      if [ "$got" = "$hash $size " ]; then
        echo "same on the device: $name ($size bytes)"; same=$((same + 1))
      else
        echo "FAIL: $name is $got, not $hash $size"; FAILED=1
      fi
    done < <(tr -d '\r' < "$LOG" | grep '^\[several\] expect ')
    [ "$(padb shell cat "$DIR/photo.jpg" | tr -d '\r')" = untouched ] || { echo "FAIL: photo.jpg was written over"; FAILED=1; }
    padb shell "touch $DIR/go"
  fi
  sleep 0.5
done
wait "$RUN"
STATUS=$?
[ "$same" = 5 ] || { echo "FAIL: $same of the 5 files were compared and the same"; FAILED=1; }
[ "$FAILED" = 0 ] || STATUS=1
grep -E '^\[several\]|All tests passed|Some tests failed|Expected|Actual' "$LOG" | grep -v 'expect '
tidy
echo "log: $LOG"
exit $STATUS
