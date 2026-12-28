#!/usr/bin/env bash
# Checks, from outside the app, that locking a vault ends the app's main
# process in a normal build, while the hidden recorder (in a process of its
# own) keeps running:
#
#   lock button (on screen)     the main process ends and the app comes back
#                               by itself at the cover, with a new process;
#   Home (app in background)    the main process ends and stays gone;
#   screen off                  the main process ends and stays gone; the
#                               app comes back at the cover when woken;
#   panic button (on screen)    as for the lock button.
#
# Each time the recorder's process (…:media) must be the same one as before,
# with RecorderService still in the foreground, and Android must show no
# crash or "not responding" dialog.
#
# integration_test/lock_process_device_test.dart is built as the app itself
# (not run under `flutter test`, whose run would end with the process) and
# without END_PROCESS_ON_LOCK=false, then installed and started; it prints
# "[lockproc] …" lines that this script follows in the log.
#
# Usage: tool/lock_process_test.sh <device-id>
set -uo pipefail

DEVICE="${1:?device id}"
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
# As its icon opens it: how the app comes back after a lock depends on that.
ICON="-a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n $PKG/com.videotrimmer.local.Pictures"
APK="build/app/outputs/flutter-apk/app-debug.apk"
SHOTS="build/tmp/lock_process"
FAIL=0

source "$(dirname "$0")/phone_guard.sh"
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1

say() { echo "[lock-process] $*"; }
bad() { say "FAIL: $*"; FAIL=1; }
sh() { "$ADB" -s "$DEVICE" shell "$@" | tr -d '\r'; }

main_pid() { sh pidof "$PKG" || true; }
media_pid() { sh pidof "$PKG:media" || true; }

# Waits up to $2 seconds for a "[lockproc] $1" line; prints it.
wait_line() {
  local pat="$1" secs="${2:-120}" line=""
  for _ in $(seq 1 $((secs * 2))); do
    line="$("$ADB" -s "$DEVICE" logcat -d -s flutter:I 2>/dev/null | tr -d '\r' | grep -F "[lockproc] $pat" | tail -n 1)"
    if [ -n "$line" ]; then echo "${line#*\[lockproc\] }"; return 0; fi
    sleep 0.5
  done
  return 1
}

fails_in_log() {
  "$ADB" -s "$DEVICE" logcat -d -s flutter:I 2>/dev/null | tr -d '\r' | grep -F "[lockproc] FAIL" || true
}

recorder_up() { # the recorder service runs, in the foreground, in …:media
  local d; d="$(sh dumpsys activity services "$PKG/com.videotrimmer.local.RecorderService")"
  printf '%s\n' "$d" | grep -q "isForeground=true" &&
    printf '%s\n' "$d" | grep -q "$PKG:media"
}

no_dialogs() { # no crash / not-responding dialog, no crash in the log
  local w; w="$(sh dumpsys window windows | grep -E "Application Error|Application Not Responding|isn't responding|keeps stopping" || true)"
  [ -z "$w" ] || bad "$1: a system error dialog is showing: $w"
  local c; c="$("$ADB" -s "$DEVICE" logcat -d -b crash 2>/dev/null | tr -d '\r' | grep -E "Process: $PKG|$PKG" || true)"
  [ -z "$c" ] || bad "$1: a crash was logged: $(printf '%s' "$c" | head -n 3)"
}

resumed_main() { # this app's MainActivity (or a launcher skin of it) is what is on screen
  # dumpsys shortens a class in the app's own package: "<pkg>/.MainActivity".
  # Since the classes moved into com.videotrimmer.local (the app id), that is
  # how it prints; the full name only matched while they were elsewhere.
  sh dumpsys activity activities | grep -E "topResumedActivity|mResumedActivity" |
    grep -qE "$PKG/(com\.videotrimmer\.local)?\.(MainActivity|Pictures|PhotoAlbum|Snapshots|MyCamera)[ }]"
}

gone_within() { # gone_within <pid> <seconds>: true once that pid no longer runs
  for _ in $(seq 1 $(($2 * 4))); do
    [ -z "$(sh ps -o PID= -p "$1" 2>/dev/null | tr -d ' ')" ] && return 0
    sleep 0.25
  done
  return 1
}

# ─── Build and install ───────────────────────────────────────────────
say "building the device test as the app (normal build: process ends on lock)"
flutter build apk --debug -t integration_test/lock_process_device_test.dart > build/tmp/lock_process_build.log 2>&1 ||
  { tail -n 20 build/tmp/lock_process_build.log; bad "build failed"; exit 1; }
"$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1 || true
"$ADB" -s "$DEVICE" install -r "$APK" >/dev/null || { bad "install failed"; exit 1; }
for p in RECORD_AUDIO CAMERA; do sh pm grant "$PKG" "android.permission.$p" >/dev/null 2>&1 || true; done
grant_media "$ADB" "$DEVICE" "$PKG"
mkdir -p "$SHOTS"
sh input keyevent KEYCODE_WAKEUP >/dev/null; sh wm dismiss-keyguard >/dev/null 2>&1 || true
"$ADB" -s "$DEVICE" logcat -c; "$ADB" -s "$DEVICE" logcat -b crash -c 2>/dev/null || true
sh am start $ICON >/dev/null

# ─── Phase 0: lock button ────────────────────────────────────────────
l="$(wait_line "phase0 unlocked" 180)" || { fails_in_log; bad "phase 0 never reached an open vault"; exit 1; }
say "$l"
MAIN0="$(main_pid)"; MEDIA="$(media_pid)"
say "open vault: main pid $MAIN0, recorder pid $MEDIA"
[ -n "$MEDIA" ] || bad "no recorder process ($PKG:media)"
recorder_up || bad "the recorder service is not running in the foreground in $PKG:media"
# The recorder's process must never be the main one.
[ "$MAIN0" != "$MEDIA" ] || bad "recorder runs in the main process"
wait_line "phase0 locking" 30 >/dev/null || bad "phase 0 never locked"
if gone_within "$MAIN0" 10; then say "lock button: main process $MAIN0 ended"; else bad "lock button: main process $MAIN0 still running"; fi
l="$(wait_line "phase1 cover" 60)" || bad "lock button: the app did not come back at the cover"
MAIN1="$(main_pid)"
say "lock button: back at the cover ($l), new main pid $MAIN1"
[ -n "$MAIN1" ] && [ "$MAIN1" != "$MAIN0" ] || bad "lock button: no new main process"
resumed_main || bad "lock button: the app is not what is on screen"
"$ADB" -s "$DEVICE" exec-out screencap -p > "$SHOTS/after_lock_button.png" 2>/dev/null || true
[ "$(media_pid)" = "$MEDIA" ] || bad "lock button: the recorder's process changed ($MEDIA -> $(media_pid))"
recorder_up || bad "lock button: the recorder stopped"
case "$l" in *armed=true*) ;; *) bad "lock button: the recorder reports not armed ($l)";; esac
no_dialogs "lock button"

# ─── Phase 1: Home ───────────────────────────────────────────────────
wait_line "phase1 unlocked" 90 >/dev/null || { fails_in_log; bad "phase 1 never unlocked"; exit 1; }
MAIN1="$(main_pid)"
sh input keyevent KEYCODE_HOME
if gone_within "$MAIN1" 10; then say "Home: main process $MAIN1 ended"; else bad "Home: main process $MAIN1 still running"; fi
sleep 3
[ -z "$(main_pid)" ] || bad "Home: a main process is running again ($(main_pid)) with the app in the background"
[ "$(media_pid)" = "$MEDIA" ] || bad "Home: the recorder's process changed"
recorder_up || bad "Home: the recorder stopped"
no_dialogs "Home"
sh am start $ICON >/dev/null
l="$(wait_line "phase2 cover" 60)" || bad "Home: the app did not open at the cover again"
say "Home: reopened at the cover ($l)"
"$ADB" -s "$DEVICE" exec-out screencap -p > "$SHOTS/after_home.png" 2>/dev/null || true

# ─── Phase 2: screen off ─────────────────────────────────────────────
wait_line "phase2 unlocked" 90 >/dev/null || { fails_in_log; bad "phase 2 never unlocked"; exit 1; }
MAIN2="$(main_pid)"
sh input keyevent KEYCODE_SLEEP
if gone_within "$MAIN2" 10; then say "screen off: main process $MAIN2 ended"; else bad "screen off: main process $MAIN2 still running"; fi
sleep 3
[ -z "$(main_pid)" ] || bad "screen off: a main process is running again ($(main_pid)) with the screen off"
[ "$(media_pid)" = "$MEDIA" ] || bad "screen off: the recorder's process changed"
recorder_up || bad "screen off: the recorder stopped"
sh input keyevent KEYCODE_WAKEUP >/dev/null; sh wm dismiss-keyguard >/dev/null 2>&1 || true
l="$(wait_line "phase3 cover" 60)" || bad "screen off: the app did not come back at the cover when woken"
say "screen off: back at the cover when woken ($l)"
resumed_main || bad "screen off: the app is not what is on screen after waking"
no_dialogs "screen off"

# ─── Phase 3: panic button ───────────────────────────────────────────
wait_line "phase3 locking" 90 >/dev/null || { fails_in_log; bad "phase 3 never locked"; exit 1; }
MAIN3="$(main_pid)"
if gone_within "$MAIN3" 10; then say "panic: main process $MAIN3 ended"; else bad "panic: main process $MAIN3 still running"; fi
l="$(wait_line "phase4 cover" 60)" || bad "panic: the app did not come back at the cover"
MAIN4="$(main_pid)"
say "panic: back at the cover ($l), new main pid $MAIN4"
[ -n "$MAIN4" ] && [ "$MAIN4" != "$MAIN3" ] || bad "panic: no new main process"
resumed_main || bad "panic: the app is not what is on screen"
"$ADB" -s "$DEVICE" exec-out screencap -p > "$SHOTS/after_panic.png" 2>/dev/null || true
[ "$(media_pid)" = "$MEDIA" ] || bad "panic: the recorder's process changed"
no_dialogs "panic"

# ─── Clean-up ────────────────────────────────────────────────────────
l="$(wait_line "done" 60)" || bad "the clean-up phase did not finish"
say "$l"
fails_in_log | sed 's/^/app: /'
[ -z "$(fails_in_log)" ] || FAIL=1
"$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1 || true

if [ $FAIL = 0 ]; then say "RESULT: PASS"; else say "RESULT: FAIL"; fi
exit $FAIL
