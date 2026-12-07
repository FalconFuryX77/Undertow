#!/usr/bin/env bash
# Checks, from outside the app, the protections that only Android can show:
#
#   1. On a vault screen the window blocks screenshots (FLAG_SECURE) and
#      hides other apps' floating windows; on the cover it does neither.
#   2. Autofill is off for the whole window (checked inside the test).
#   3. Engine switches sent by another app in the launching intent are
#      ignored: the app is started with one that moves the Dart service to
#      a chosen port, and must not move.
#
# Runs integration_test/hardening_device_test.dart, which prints "[hard] …"
# and waits while this script reads the window state with dumpsys.
#
# Usage: tool/hardening_test.sh <device-id>
set -uo pipefail

DEVICE="${1:?device id}"
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
LOG="$(mktemp)"
FAIL=0

source "$(dirname "$0")/phone_guard.sh"
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1

say() { echo "[hardening] $*"; }
bad() { say "FAIL: $*"; FAIL=1; }

SDK="$("$ADB" -s "$DEVICE" shell getprop ro.build.version.sdk | tr -d '\r')"

# The app's own window, as the window manager describes it.
window() {
  "$ADB" -s "$DEVICE" shell dumpsys window windows | tr -d '\r' |
    awk -v pkg="$PKG/" '/^  Window #/{on = index($0, pkg) > 0} on'
}

check() { # check <marker> <secure yes|no>
  local w; w="$(window)"
  if [ -z "$w" ]; then bad "$1: the app's window was not found"; return; fi
  local secure=no overlay=no
  printf '%s\n' "$w" | grep -q "FLAG_SECURE\|fl=.*SECURE" && secure=yes
  printf '%s\n' "$w" | grep -q "HIDE_NON_SYSTEM_OVERLAY_WINDOWS" && overlay=yes
  say "$1: screenshots blocked=$secure, floating windows hidden=$overlay"
  [ "$secure" = "$2" ] || bad "$1: screenshots blocked should be $2"
  if [ "$SDK" -ge 31 ]; then
    [ "$overlay" = "$2" ] || bad "$1: floating windows hidden should be $2"
  fi
}

ADB="$ADB" bash "$(dirname "$0")/device_test.sh" integration_test/hardening_device_test.dart "$DEVICE" \
  --dart-define=SECURE_WINDOW=true > "$LOG" 2>&1 &
RUN=$!

seen_cover=0; seen_vault=0
while kill -0 "$RUN" 2>/dev/null; do
  if [ $seen_cover = 0 ] && grep -q "\[hard\] cover" "$LOG"; then
    seen_cover=1; sleep 3; check cover no
  fi
  if [ $seen_vault = 0 ] && grep -q "\[hard\] vault-screen" "$LOG"; then
    seen_vault=1; sleep 2; check vault-screen yes
  fi
  sleep 1
done
wait "$RUN"; STATUS=$?
tail -n 5 "$LOG"
[ $STATUS = 0 ] || bad "the device test itself failed (autofill check, or the app did not start)"
[ $seen_cover = 1 ] || bad "never reached the cover"
[ $seen_vault = 1 ] || bad "never reached a vault screen"

# 3. Launch switches. `flutter test` has removed the app; install the debug
# build it left and start it the way a hostile app could.
APK="build/app/outputs/flutter-apk/app-debug.apk"
PORT=45123
if [ ! -f "$APK" ]; then
  bad "no debug build at $APK to test launch switches with"
else
  "$ADB" -s "$DEVICE" install -r "$APK" >/dev/null
  grant_media "$ADB" "$DEVICE" "$PKG"
  "$ADB" -s "$DEVICE" logcat -c
  "$ADB" -s "$DEVICE" shell am start -n "$PKG/com.videotrimmer.local.MainActivity" \
    --ei vm-service-port $PORT --ei observatory-port $PORT --ez verbose-logging true >/dev/null
  sleep 12
  SERVICE="$("$ADB" -s "$DEVICE" logcat -d | tr -d '\r' | grep -i "Dart VM service is listening" | tail -n 1)"
  say "launch switches: ${SERVICE:-no service line in the log}"
  if [ -z "$SERVICE" ]; then
    bad "launch switches: could not see where the Dart service started, so nothing was proven"
  elif printf '%s' "$SERVICE" | grep -q ":$PORT/"; then
    bad "launch switches: the app obeyed a switch sent in the launching intent"
  fi
  "$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null
fi

rm -f "$LOG"
if [ $FAIL = 0 ]; then say "all checks passed"; else say "some checks FAILED"; fi
exit $FAIL
