#!/usr/bin/env bash
# A real interruption of an erase (Stage 4d), outside `flutter test` (which
# uninstalls the app when its run ends, so a killed app could not be
# started again and looked at):
#
#   1. build and install the debug app; a debug-only start-up hook sets up
#      something of each kind to erase (hardware keys, a container-sized
#      file, a waiting recording, a preview, a queue, an old export, a file
#      nobody names);
#   2. start it with the hook that runs the erase only through the keys and
#      then ends the process; force-stop it too;
#   3. check from outside (run-as) that the erase is pending and the files
#      are still there;
#   4. start the app normally; wait; check from outside that the erase
#      finished: flag gone, container the same size with another hash,
#      staging folders, the old export and the unknown file gone;
#   5. copy WorkManager's database out and list what it still names;
#   6. uninstall.
#
# Usage: tool/erase_kill_test.sh [device-id]   (default emulator-5554)
set -uo pipefail
# Git Bash on Windows would turn the phone paths below into Windows ones.
export MSYS_NO_PATHCONV=1

DEVICE="${1:-emulator-5554}"
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
ACT="$PKG/com.videotrimmer.local.MainActivity"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"

source "$ROOT/tool/phone_guard.sh"
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1

cleanup() {
  "$ADB" -s "$DEVICE" shell am force-stop "$PKG" >/dev/null 2>&1 || true
  "$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() { echo "RESULT: FAILED: $*"; exit 1; }
ra() { "$ADB" -s "$DEVICE" shell run-as "$PKG" "$@" 2>/dev/null | tr -d '\r'; }
sh_() { "$ADB" -s "$DEVICE" shell "$@" 2>/dev/null | tr -d '\r'; }
hash_of() { ra sha256sum files/thumbnails.cache | cut -d' ' -f1; }
ext="/sdcard/Android/data/$PKG/files/Download"

( cd "$ROOT" && flutter build apk --debug >"$WORK/build.log" 2>&1 ) || { tail -20 "$WORK/build.log"; fail "build"; }
APK="$ROOT/build/app/outputs/flutter-apk/app-debug.apk"
APK="$(cygpath -w "$APK" 2>/dev/null || echo "$APK")"
"$ADB" -s "$DEVICE" install -r "$APK" >/dev/null || fail "install"
grant_media "$ADB" "$DEVICE" "$PKG"

# 1. Set up.
sh_ am start -W -n "$ACT" --es eraseTest prepare >/dev/null
sleep 6
size0="$(ra stat -c %s files/thumbnails.cache)"
hash0="$(hash_of)"
[ -n "$size0" ] && [ -n "$hash0" ] || fail "no container after prepare (run-as: $(ra ls files))"
ra ls no_backup/media_cache | grep -q rec-test || fail "prepare left no recording"
# Shared storage: the shell can read it (run-as can't).
sh_ ls "$ext" | grep -q "Interview" || fail "prepare left no export in $ext"
echo "prepared: container $size0 bytes, sha256 ${hash0:0:16}…; recording, preview, queue, export, unknown file"
sh_ am force-stop "$PKG"

# 2. The erase stops right after the keys, and the process ends.
sh_ am start -n "$ACT" --es eraseTest stopAfterKeys >/dev/null
sleep 5
sh_ am force-stop "$PKG"
[ -z "$(sh_ pidof "$PKG")" ] || fail "the app is still running"

# 3. From outside: pending, nothing shredded yet.
ra ls no_backup | grep -qx tc || fail "no erase pending after the stop (no_backup: $(ra ls no_backup))"
[ "$(hash_of)" = "$hash0" ] || fail "the container changed before the restart"
ra ls no_backup/media_cache | grep -q rec-test || fail "the recording went before the restart"
echo "stopped after the keys and killed: erase pending, container and files untouched"

# 4. Start again, normally; the start-up finishes it.
sh_ am start -W -n "$ACT" >/dev/null
for _ in $(seq 1 60); do
  ra ls no_backup | grep -qx tc || break
  sleep 1
done
ra ls no_backup | grep -qx tc && fail "still pending a minute after the restart (step $(ra cat no_backup/tc); running: $(sh_ pidof "$PKG"); no_backup: $(ra ls no_backup | tr '
' ' '))"
size1="$(ra stat -c %s files/thumbnails.cache)"
hash1="$(hash_of)"
[ "$size1" = "$size0" ] || fail "container size $size1, was $size0"
[ "$hash1" != "$hash0" ] || fail "container not overwritten"
for d in media_cache pv rc; do
  ra ls no_backup | grep -qx "$d" && fail "no_backup/$d left"
done
ra ls cache | grep -q unknown-future-file && fail "the unknown file in the cache left"
sh_ ls "$ext" | grep -q Interview && fail "the old export left"
echo "after the restart: flag gone, container $size1 bytes, sha256 ${hash1:0:16}…, staging, export and unknown file gone"
echo "left in the app's folders: $(ra find . -type f | grep -v '^./app_flutter/flutter_assets\|^./code_cache' | tr '\n' ' ')"

# 5. What WorkManager's database still names.
for f in androidx.work.workdb androidx.work.workdb-wal androidx.work.workdb-shm; do
  "$ADB" -s "$DEVICE" exec-out run-as "$PKG" cat "no_backup/$f" >"$WORK/$f" 2>/dev/null || true
done
python - "$(cygpath -w "$WORK/androidx.work.workdb" 2>/dev/null || echo "$WORK/androidx.work.workdb")" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
rows = con.execute("SELECT id, worker_class_name, state FROM WorkSpec").fetchall()
names = con.execute("SELECT name FROM WorkName").fetchall()
print("WorkManager database after the erase: %d jobs %s, names %s" % (len(rows), rows, names))
PY

echo "RESULT: an erase killed after the keys finished at the next start on $DEVICE"
