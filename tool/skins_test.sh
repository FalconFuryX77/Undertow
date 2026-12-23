#!/usr/bin/env bash
# The launcher skins on a real launcher. Builds the app in release mode
# (a debug build has a second launcher entry, which the Flutter tool needs)
# with integration_test/skins_device_main.dart as its entry point, and for
# each skin asked for: chooses it by touch in the chooser, leaves the app
# (every second time with the lock button, else with Home), then checks
#   - Android lists exactly one launcher entry for the app, the new one;
#   - the launcher's app drawer shows the new name once and no other of the
#     app's names (the suggested apps above the list are not counted);
#   - the new entry opens the app.
# Pictures of the drawer are kept in build/tmp/skins.
#
# Usage: tool/skins_test.sh [device-id] [skin id ...]
#        (default emulator-5554; album, the middle one, the last, pictures)
#        SKIP_BUILD=1 tool/skins_test.sh ...   (APK already built as above)
set -uo pipefail
export MSYS_NO_PATHCONV=1

DEVICE="${1:-emulator-5554}"; shift || true
ADB="${ADB:-adb}"
PKG=com.videotrimmer.local
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/tmp/skins"
APK="${APK:-$ROOT/build/app/outputs/flutter-apk/app-x86_64-release.apk}"

source "$ROOT/tool/phone_guard.sh"
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1
sh_() { "$ADB" -s "$DEVICE" shell "$@" 2>/dev/null | tr -d '\r'; }
FAILED=0
bad() { echo "FAIL: $*"; FAILED=1; }

# id|label|alias of every skin, from the one list.
LIST="$(sed -n "s/^    Skin('\([a-z_]*\)', '\([^']*\)', '\$_pkg\.\([A-Za-z]*\)'),.*/\1|\2|\3/p" "$ROOT/lib/cover/skins.dart")"
IDS=("$@")
if [ ${#IDS[@]} -eq 0 ]; then
  n="$(printf '%s\n' "$LIST" | wc -l)"
  IDS=(album "$(printf '%s\n' "$LIST" | sed -n "$((n / 2 + 1))p" | cut -d'|' -f1)" "$(printf '%s\n' "$LIST" | tail -n 1 | cut -d'|' -f1)" pictures)
fi

if [ "${SKIP_BUILD:-0}" != 1 ]; then
  bash "$ROOT/tool/build_release.sh" --split-per-abi --target-platform android-x64 -t integration_test/skins_device_main.dart || exit 1
fi
mkdir -p "$OUT"
"$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1 || true
"$ADB" -s "$DEVICE" install "$(cygpath -w "$APK" 2>/dev/null || echo "$APK")" >/dev/null || { echo "install failed"; exit 1; }
trap '"$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1' EXIT

entries() { # the app's launcher entries, as Android lists them
  sh_ cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER | grep -o "$PKG/[A-Za-z.]*"
}
screen() { sh_ uiautomator dump /data/local/tmp/ui.xml >/dev/null; sh_ cat /data/local/tmp/ui.xml | sed 's/&amp;/\&/g; s/></>\n</g'; }
# The part of the app drawer's list that is on the screen, without the row of
# suggested apps; nothing if the screen is not the drawer (the home screen
# suggests apps too). By the names the Pixel launcher and AOSP's give them.
drawer() { screen | sed -n '/:id\/apps_list_view"/,/:id\/prediction_row"/p'; }
centre() { # centre <label>: where a node with this text or description is, on the screen last read
  grep -F -e "text=\"$1\"" -e "content-desc=\"$1\"" <<<"$XML" | tail -n 1 | sed -n 's/.*bounds="\[\([0-9]*\),\([0-9]*\)\]\[\([0-9]*\),\([0-9]*\)\]".*/\1 \2 \3 \4/p' |
    awk '{print int(($1+$3)/2), int(($2+$4)/2)}'
}
find_and_tap() { # scrolls down until the label is on screen, then taps it
  local at
  for _ in $(seq 1 14); do
    XML="$(screen)"
    at="$(centre "$1")"
    if [ -n "$at" ]; then sh_ input tap $at; return 0; fi
    sh_ input swipe 300 1500 300 900 250
  done
  return 1
}

sh_ input keyevent KEYCODE_WAKEUP; sh_ wm dismiss-keyguard
turn=0
for id in "${IDS[@]}"; do
  row="$(printf '%s\n' "$LIST" | grep "^$id|")"; label="$(cut -d'|' -f2 <<<"$row")"; alias="$(cut -d'|' -f3 <<<"$row")"
  [ -n "$alias" ] || { bad "no skin $id"; continue; }
  sh_ am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n "$(entries | head -n 1)" >/dev/null
  sleep 3
  find_and_tap "$label" || bad "$id: not found in the chooser"
  sleep 1
  how=Home
  if [ $((turn % 2)) = 1 ]; then
    how="the lock button"
    XML="$(screen)"
    sh_ input tap $(centre "Lock now")
    sleep 4
  fi
  sh_ input keyevent KEYCODE_HOME
  turn=$((turn + 1))
  got=""
  for _ in $(seq 1 15); do got="$(entries)"; [ "$got" = "$PKG/.$alias" ] && break; sleep 1; done
  [ "$got" = "$PKG/.$alias" ] || bad "$id, left with $how: Android lists $(echo $got), not .$alias alone"
  # The drawer, as a person sees it. The launcher hears of the change a
  # little later.
  shown=""
  for _ in $(seq 1 10); do
    sh_ input keyevent KEYCODE_HOME; sleep 1
    # Not quicker: a slow launcher missed four of five swipes of 200 ms.
    sh_ input swipe 540 1500 540 300 600; sleep 2
    XML="$(drawer)"
    shown=""
    while IFS='|' read -r _ l _; do
      c="$(grep -c -F "text=\"$l\"" <<<"$XML")"
      [ "$c" -gt 0 ] && shown="$shown[$l x$c]"
    done <<<"$LIST"
    [ "$shown" = "[$label x1]" ] && break
  done
  "$ADB" -s "$DEVICE" exec-out screencap -p >"$OUT/drawer-$id.png"
  if [ "$shown" = "[$label x1]" ]; then echo "$id: left with $how; one entry, \"$label\""; else bad "$id: the drawer shows ${shown:-none of the names, or did not open}"; fi
  sh_ input tap $(centre "$label"); sleep 3
  sh_ dumpsys activity activities | grep -E "topResumedActivity|mResumedActivity" | grep -q "$PKG/" || bad "$id: the new entry did not open the app"
done
[ "$FAILED" = 0 ] && echo "RESULT: skins OK on $DEVICE" || echo "RESULT: FAILED on $DEVICE"
exit $FAILED
