#!/usr/bin/env bash
# An upload running when a lock ends the app's main process is not lost:
# the background job (WorkManager, on Android's JobScheduler) runs again in
# a fresh process and finishes the queue, without the app being opened.
#
#   1. starts a slow relay (tool/slow_proxy.py) in front of a sync server
#      on this PC's port 8080 (which must already be running), and gives
#      the phone its port with adb reverse;
#   2. builds integration_test/lock_upload_device_test.dart as the app
#      (normal build: a lock ends the process), installs it and starts it;
#   3. when the app says the background job is part-way through, presses
#      Home (the vault locks, the process ends);
#   4. waits, without opening the app, until the queue on disk is empty,
#      noting whether a new process ran and how many uploads the server
#      took meanwhile;
#   5. opens the app again: it unlocks and backs up, and must find
#      everything already on the server.
#
# Usage: tool/lock_upload_test.sh <device-id> [server-log]
set -uo pipefail

DEVICE="${1:?device id}"
SERVER_LOG="${2:-}"
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
# ACT can be set for a build from before the classes moved package.
ACT="${ACT:-$PKG/com.videotrimmer.local.MainActivity}"
APK="build/app/outputs/flutter-apk/app-debug.apk"
RELAY_PORT="${RELAY_PORT:-8081}"
# The server behind the relay, and how the phone addresses it. For a pinned
# TLS server: TARGET_PORT=8443 SERVER_SCHEME=https SERVER_PIN=<pin>.
TARGET_PORT="${TARGET_PORT:-8080}"
SERVER_SCHEME="${SERVER_SCHEME:-http}"
SERVER_PIN="${SERVER_PIN:-}"
RATE="${RATE:-400000}"
FAIL=0

source "$(dirname "$0")/phone_guard.sh"
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1

say() { echo "[lock-upload] $*"; }
type grant_media >/dev/null 2>&1 || grant_media() { :; } # older checkouts

# Android's own view of the background job and of the phone's state: why a
# job is or is not runnable (constraints, standby bucket, Doze, battery
# saver, network). Written to build/tmp/lock_upload_diag_<label>.txt.
diag() {
  local f="build/tmp/lock_upload_diag_$1.txt"
  {
    echo "== $(date) $1"
    echo "== standby bucket"; sh am get-standby-bucket "$PKG"
    echo "== deviceidle"; sh dumpsys deviceidle | grep -E "mState|mLightState|mScreenOn|mCharging|mForceIdle" || true
    echo "== battery saver"; sh settings get global low_power
    echo "== battery"; sh dumpsys battery | grep -E "AC powered|USB powered|level|status" || true
    echo "== network (validated or not)"; sh dumpsys connectivity | grep -E "Active default network|NetworkAgentInfo|VALIDATED" | head -n 8 || true
    echo "== jobscheduler ($PKG)"; sh dumpsys jobscheduler "$PKG"
  } > "$f" 2>&1
}
bad() { say "FAIL: $*"; FAIL=1; }
sh() { "$ADB" -s "$DEVICE" shell "$@" | tr -d '\r'; }
main_pid() { sh pidof "$PKG" || true; }

wait_line() {
  local pat="$1" secs="${2:-120}" line=""
  for _ in $(seq 1 $((secs * 2))); do
    line="$("$ADB" -s "$DEVICE" logcat -d -s flutter:I 2>/dev/null | tr -d '\r' | grep -F "[lockup] $pat" | tail -n 1)"
    if [ -n "$line" ]; then echo "${line#*\[lockup\] }"; return 0; fi
    sleep 0.5
  done
  return 1
}
fails_in_log() { "$ADB" -s "$DEVICE" logcat -d -s flutter:I 2>/dev/null | tr -d '\r' | grep -F "[lockup] FAIL" || true; }
queue_files() { # files waiting in the queue; "gone" if the app itself isn't there
  local out; out="$(sh run-as "$PKG" ls no_backup/rc/q 2>&1)"
  if printf '%s' "$out" | grep -q "unknown package"; then echo gone; return; fi
  printf '%s\n' "$out" | grep -v "No such file" | grep -c . || true
}
# Piece uploads in the server's log since this run started: "<requests> <distinct pieces>".
LOG_FROM=1
puts() {
  [ -n "$SERVER_LOG" ] || { echo "? ?"; return; }
  local lines; lines="$(tail -n +"$LOG_FROM" "$SERVER_LOG" | grep -oE '"PUT /v1/pieces/[0-9a-f]+ HTTP/1.1" 20[01]' || true)"
  echo "$(printf '%s' "$lines" | grep -c . || true) $(printf '%s' "$lines" | grep -oE 'pieces/[0-9a-f]+' | sort -u | grep -c . || true)"
}
[ -n "$SERVER_LOG" ] && LOG_FROM=$(( $(wc -l < "$SERVER_LOG") + 1 ))

python tool/slow_proxy.py "$RELAY_PORT" "$TARGET_PORT" "$RATE" > build/tmp/slow_proxy.log 2>&1 &
RELAY=$!
trap 'kill $RELAY 2>/dev/null || true' EXIT
"$ADB" -s "$DEVICE" reverse "tcp:$RELAY_PORT" "tcp:$RELAY_PORT" >/dev/null

# The sync server must already listen on TARGET_PORT. Without it the app's
# first connect fails and nothing is queued; say so now, not after 300 s.
code="$(curl -sk -m 5 -o /dev/null -w '%{http_code}' "$SERVER_SCHEME://127.0.0.1:$TARGET_PORT/" 2>/dev/null || true)"
if [ -z "$code" ] || [ "$code" = "000" ]; then
  bad "no sync server answers on port $TARGET_PORT: start one first (as tool/with_server_test.sh does), or set TARGET_PORT"
  exit 1
fi

say "building the device test as the app (normal build: process ends on lock)"
flutter build apk --debug -t integration_test/lock_upload_device_test.dart \
  --dart-define=SYNC_SERVER="$SERVER_SCHEME://127.0.0.1:$RELAY_PORT${SERVER_PIN:+#pin=$SERVER_PIN}" > build/tmp/lock_upload_build.log 2>&1 ||
  { tail -n 20 build/tmp/lock_upload_build.log; bad "build failed"; exit 1; }
"$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1 || true
"$ADB" -s "$DEVICE" install -r "$APK" >/dev/null || { bad "install failed"; exit 1; }
grant_media "$ADB" "$DEVICE" "$PKG"
diag start
if sh dumpsys connectivity | grep -q "IS_VALIDATED\|&VALIDATED"; then say "network: validated"; else say "network: NOT validated (a job needing a network may not run)"; fi
sh input keyevent KEYCODE_WAKEUP >/dev/null; sh wm dismiss-keyguard >/dev/null 2>&1 || true
"$ADB" -s "$DEVICE" logcat -G 16M >/dev/null 2>&1 || true
"$ADB" -s "$DEVICE" logcat -c
sh am start -n "$ACT" >/dev/null

l="$(wait_line "phase0 queued" 300)" || {
  fails_in_log
  # What the app got to, and the whole log, to find where it stopped.
  "$ADB" -s "$DEVICE" logcat -d > build/tmp/lock_upload_logcat.txt 2>/dev/null || true
  "$ADB" -s "$DEVICE" logcat -d -s flutter:I 2>/dev/null | tr -d '\r' | grep -F "[lockup]" | tail -n 5 || true
  bad "nothing was queued (log: build/tmp/lock_upload_logcat.txt)"
  exit 1
}
say "$l"
l="$(wait_line "phase0 uploading" 240)" || { fails_in_log; bad "the background job never started"; exit 1; }
MAIN0="$(main_pid)"
sh input keyevent KEYCODE_HOME
PUTS0="$(puts)"
say "$l; pressed Home (pid $MAIN0); piece uploads so far (requests, distinct pieces): $PUTS0; files queued: $(queue_files)"
# Before the lock nothing was cut off, so every piece went up once.
set -- $PUTS0
[ "$1" = "$2" ] || bad "pieces were sent more than once before the lock ($1 requests for $2 pieces)"
for _ in $(seq 1 40); do [ "$(main_pid)" != "$MAIN0" ] && break; sleep 0.25; done
[ "$(main_pid)" != "$MAIN0" ] || bad "the main process $MAIN0 did not end on the lock"
say "main process $MAIN0 ended"

# The app is not opened again until the queue on disk is empty.
SEEN=""
START=$(date +%s)
while :; do
  P="$(main_pid)"
  if [ -n "$P" ] && [ "$P" != "$MAIN0" ] && [ -z "$SEEN" ]; then SEEN="$P"; say "a new process $P started by itself after $(( $(date +%s) - START )) s"; fi
  N="$(queue_files)"
  if [ "$N" = "gone" ]; then bad "the app is no longer installed"; exit 1; fi
  [ "$N" = "0" ] && break
  T=$(( $(date +%s) - START ))
  # A look at the job a minute and five minutes after the lock, whatever happens.
  if [ "$T" -ge 60 ] && [ -z "${D60:-}" ]; then D60=1; diag 60s; fi
  if [ "$T" -ge 300 ] && [ -z "${D300:-}" ]; then D300=1; diag 300s; fi
  if [ "$T" -gt 1200 ]; then
    diag 20min
    "$ADB" -s "$DEVICE" logcat -d > build/tmp/lock_upload_logcat.txt 2>/dev/null || true
    bad "the queue still holds $N files after 20 minutes (Android's view: build/tmp/lock_upload_diag_*.txt, log: build/tmp/lock_upload_logcat.txt)"
    break
  fi
  sleep 2
done
ELAPSED=$(( $(date +%s) - START ))
say "queue empty $ELAPSED s after the lock; piece uploads now (requests, distinct pieces): $(puts) (were $PUTS0)"
[ -n "$SEEN" ] || say "note: no new main process was seen (it may have come and gone between checks)"

sh am start -n "$ACT" >/dev/null
l="$(wait_line "phase1 backup" 240)" || {
  fails_in_log
  "$ADB" -s "$DEVICE" logcat -d > build/tmp/lock_upload_logcat.txt 2>/dev/null || true
  "$ADB" -s "$DEVICE" logcat -d -s flutter:I 2>/dev/null | tr -d '\r' | grep -F "[lockup]" | tail -n 5 || true
  "$ADB" -s "$DEVICE" exec-out screencap -p > build/tmp/lock_upload_phase1.png 2>/dev/null || true
  diag phase1
  sh dumpsys activity activities > build/tmp/lock_upload_activities.txt 2>&1 || true
  bad "phase 1 never backed up (log: build/tmp/lock_upload_logcat.txt)"
}
say "$l"
wait_line "done" 60 >/dev/null || bad "clean-up did not finish"
fails_in_log | sed 's/^/app: /'
[ -z "$(fails_in_log)" ] || FAIL=1
"$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1 || true
"$ADB" -s "$DEVICE" reverse --remove "tcp:$RELAY_PORT" >/dev/null 2>&1 || true

if [ $FAIL = 0 ]; then say "RESULT: PASS"; else say "RESULT: FAIL"; fi
exit $FAIL
