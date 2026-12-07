#!/usr/bin/env bash
# An update across the Stage 5 renames keeps the vault: the app built from
# before them (git ref OLD, default stage-5-batch) makes a vault with a
# known PIN; this checkout's app is installed over it (adb install -r, as
# an update) and opens it with that PIN and reads back a mark written
# before. Both are debug builds of integration_test/upgrade_main.dart, so
# both are signed with the same debug key.
#
#   1. export OLD into build/tmp/upgrade-old, add upgrade_main.dart, build;
#   2. build this checkout the same way;
#   3. uninstall, install old, start it (by its old activity class), wait
#      for "created" (run-as);
#   4. install new with -r, start it (by its new class), wait for
#      "opened: made before the update";
#   5. uninstall.
#
# Usage: tool/upgrade_names_test.sh [device-id] [old-ref]
#   BUILD_ONLY=1 builds both apps and stops; SKIP_BUILD=1 uses the ones built.
set -uo pipefail
export MSYS_NO_PATHCONV=1

DEVICE="${1:-emulator-5554}"
OLD="${2:-stage-5-batch}"
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
OLD_ACT="$PKG/com.example.gesture_unlock.MainActivity"
NEW_ACT="$PKG/com.videotrimmer.local.MainActivity"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OLD_DIR="$ROOT/build/tmp/upgrade-old"
LOGS="$ROOT/build/tmp/upgrade-logs"
mkdir -p "$LOGS"

if [ -z "${BUILD_ONLY:-}" ]; then
  source "$ROOT/tool/phone_guard.sh"
  phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1
fi

fail() { echo "FAIL: $*"; exit 1; }
sh_() { "$ADB" -s "$DEVICE" shell "$@"; }
cleanup() {
  sh_ am force-stop "$PKG" >/dev/null 2>&1 || true
  "$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1 || true
}
trap cleanup EXIT

result() { sh_ run-as "$PKG" cat files/upgrade_result.txt 2>/dev/null | tr -d '\r'; }
wait_for() { # text, seconds
  for _ in $(seq 1 "$2"); do
    local r; r="$(result)"
    case "$r" in "$1"*) echo "$r"; return 0;; error*|not\ opened) echo "$r"; return 1;; esac
    sleep 1
  done
  echo "timed out (last: $(result))"
  return 1
}

if [ -z "${SKIP_BUILD:-}" ]; then
  echo "== build the app from $OLD"
  rm -rf "$OLD_DIR" && mkdir -p "$OLD_DIR"
  ( cd "$ROOT" && git archive "$OLD" ) | tar -x -C "$OLD_DIR" || fail "export $OLD"
  cp "$ROOT/integration_test/upgrade_main.dart" "$OLD_DIR/integration_test/"
  cp "$ROOT/android/local.properties" "$OLD_DIR/android/" 2>/dev/null || true
  [ -f "$ROOT/android/key.properties" ] && cp "$ROOT/android/key.properties" "$OLD_DIR/android/"
  ( cd "$OLD_DIR/packages/sync_core" && dart pub get >/dev/null 2>&1 )
  ( cd "$OLD_DIR" && flutter build apk --debug -t integration_test/upgrade_main.dart >"$LOGS/build-old.log" 2>&1 ) \
    || { tail -20 "$LOGS/build-old.log"; fail "old build"; }
  echo "== build this checkout"
  ( cd "$ROOT" && flutter build apk --debug -t integration_test/upgrade_main.dart >"$LOGS/build-new.log" 2>&1 ) \
    || { tail -20 "$LOGS/build-new.log"; fail "new build"; }
  cp "$OLD_DIR/build/app/outputs/flutter-apk/app-debug.apk" "$LOGS/old.apk"
  cp "$ROOT/build/app/outputs/flutter-apk/app-debug.apk" "$LOGS/new.apk"
fi
# BUILD_ONLY=1: build both now (long), run on the phone later with SKIP_BUILD=1.
[ -n "${BUILD_ONLY:-}" ] && { trap - EXIT; echo "built: $LOGS/old.apk $LOGS/new.apk"; exit 0; }

echo "== old app: make a vault"
"$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1 || true
"$ADB" -s "$DEVICE" install "$(cygpath -w "$LOGS/old.apk" 2>/dev/null || echo "$LOGS/old.apk")" >/dev/null || fail "install old"
sh_ am start -n "$OLD_ACT" >/dev/null || fail "start old"
wait_for created 180 || fail "the old app did not make its vault"
sh_ am force-stop "$PKG"

echo "== new app installed over it: open the vault"
"$ADB" -s "$DEVICE" install -r "$(cygpath -w "$LOGS/new.apk" 2>/dev/null || echo "$LOGS/new.apk")" >/dev/null || fail "install new over old"
sh_ run-as "$PKG" rm -f files/upgrade_result.txt
sh_ am start -n "$NEW_ACT" >/dev/null || fail "start new"
wait_for "opened: made before the update" 180 || fail "the new app did not open the old vault"
echo "PASS: the vault made before the renames opens after the update, with its PIN"
