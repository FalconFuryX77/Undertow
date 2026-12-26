#!/usr/bin/env bash
# Runs an integration test on a connected device/emulator,
# granting the microphone, camera and location permissions as soon as
# `flutter test` installs the app (so no system dialog interrupts the run).
#
# Usage:  tool/device_test.sh integration_test/app_flow_test.dart [device-id] [extra flutter args]
# e.g.    tool/device_test.sh integration_test/app_flow_test.dart <id> --dart-define=SYNC_SERVER=http://127.0.0.1:8080
set -euo pipefail

TEST="${1:?test file}"
DEVICE="${2:-emulator-5554}"
PKG="${PKG:-com.videotrimmer.local}"
ADB="${ADB:-adb}"

source "$(dirname "$0")/phone_guard.sh"
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1
# Every run starts from a fresh install. `flutter test` reinstalls keeping
# the app's data and uninstalls when it ends, but that uninstall does not
# always happen (from a second checkout, a git worktree, it named the wrong
# package and failed; a run that is killed never gets to it), and the next
# test then found a vault and opened the cover instead of setup. The guard
# above has made sure nothing here belongs to the phone's owner.
"$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1 || true

(
  for _ in $(seq 1 600); do
    if "$ADB" -s "$DEVICE" shell pm list packages 2>/dev/null | grep -q "$PKG"; then
      # Runtime permissions only (changing a storage app-op made Android
      # kill the app as the test started). The cover gallery reads photos
      # and videos: READ_MEDIA_* on Android 13+, storage before.
      for p in RECORD_AUDIO CAMERA ACCESS_FINE_LOCATION ACCESS_COARSE_LOCATION READ_MEDIA_IMAGES READ_MEDIA_VIDEO READ_EXTERNAL_STORAGE; do
        "$ADB" -s "$DEVICE" shell pm grant "$PKG" "android.permission.$p" >/dev/null 2>&1 || true
      done
      exit 0
    fi
    sleep 0.3
  done
) &
GRANTER=$!

# The app runs inside `flutter test`, which ends with its process; a lock
# ends the process in a normal build (lib/config/features.dart), so test
# runs keep it. tool/lock_process_test.sh checks the normal behaviour.
flutter test "$TEST" -d "$DEVICE" --dart-define=SECURE_WINDOW=false --dart-define=END_PROCESS_ON_LOCK=false "${@:3}"
STATUS=$?
kill "$GRANTER" 2>/dev/null || true
exit $STATUS
