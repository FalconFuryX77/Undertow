#!/usr/bin/env bash
# What Android does with a restore whose app is left while the files come
# back (integration_test/restore_left_device_test.dart, built as the app
# itself). It measures; it does not pass or fail. The files come over the
# device's own network (10.0.2.2, the PC as an emulator sees it), not
# through adb reverse, so that Android's rules for apps in the background
# count for them.
#
#   home       left with Home until Android has frozen the process; a hard
#              shake (the panic lock) then; opened again (the cover), the PIN
#              typed; left with Home once more, and shaken after 10 s
#   screenoff  the screen switched off; shaken after 30 s
#   idle       not left, not touched: the cover after 30 s; shaken there
#   decoy      left and opened again; a decoy's PIN typed on the cover, and
#              again when the app has come back
#
# Pictures of the screen go to build/tmp/restore_left.
#
# Usage: tool/restore_left_test.sh <emulator-id> build|home|screenoff|idle|decoy ...
# RATE: bytes a second for the whole restore (default 15000: over 6 minutes).
set -uo pipefail

DEVICE="${1:?emulator id}"; shift
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
ACT="$PKG/com.videotrimmer.local.MainActivity"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
OUT="build/tmp/restore_left"; mkdir -p "$OUT"
PORT=8396; SLOW=8397
case "$DEVICE" in emulator-*) ;; *) echo "only for an emulator (it shakes it, and reaches the PC as 10.0.2.2)"; exit 1 ;; esac
source tool/phone_guard.sh
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1

sh() { "$ADB" -s "$DEVICE" shell "$@" | tr -d '\r'; }
app() { "$ADB" -s "$DEVICE" logcat -d -v time -s flutter:I 2>/dev/null | tr -d '\r' | grep -F "[restoreleft]"; }
said() { app | tail -n 1 | sed -E 's/^[0-9-]+ ([0-9:]+)[^]]*\] /\1 /' | cut -c1-190; }
now() { sh date +%s.%3N; }
ACCEL="$("$ADB" -s "$DEVICE" emu sensor get acceleration | tr -d '\r' | sed -n 's/^acceleration = //p')"

look() { # one line: seconds since the app was left, Android's view, the line, the app
  local s adj frozen net
  s=$(($(date +%s) - LEFT))
  adj="$(sh cat "/proc/$PID/oom_score_adj" 2>/dev/null)"
  frozen="$(sh dumpsys activity processes "$PKG" | grep -oE "isFrozen=(true|false)" | head -n 1)"
  net="$(sh dumpsys netpolicy | grep -E "UID=$APPUID .*blocked_state" | grep -oE "effective=[A-Z_|]+" | head -n 1)"
  printf '%4ss adj=%-4s %-14s net blocked: %-15s | line %s | %s\n' "$s" "${adj:-gone}" "${frozen:-?}" "${net#effective=}" "$(tail -n 1 "$L.line.log" | cut -d' ' -f3-)" "$(said)"
}
alive() { [ -n "$(sh ls -d "/proc/$PID" 2>/dev/null)" ]; }
looks() { # looks <seconds> <every>: until then, or until the process has ended
  local end=$(($(date +%s) + $1))
  while [ "$(date +%s)" -lt "$end" ]; do
    sleep "$2"; look
    alive || { echo "      the process has ended"; return 1; }
  done
}
events() { "$ADB" -s "$DEVICE" logcat -b events -d -v epoch 2>/dev/null | tr -d '\r' | grep -E "am_(freeze|unfreeze|proc_died|kill|proc_start)" | grep -F "$PKG" | grep -v ":media"; }
is_frozen() { [ "$(events | grep -E "am_(un)?freeze" | tail -n 1 | grep -c "am_freeze")" = 1 ]; }
shake() { # a hard shake; then how long until the process is gone (at most $1 s)
  local t0 t1 i
  t0="$(now)"
  for i in 1 2 3; do
    "$ADB" -s "$DEVICE" emu sensor set acceleration 60:0:0 >/dev/null; sleep 0.25
    "$ADB" -s "$DEVICE" emu sensor set acceleration "$ACCEL" >/dev/null; sleep 0.25
  done
  for i in $(seq 1 $(($1 * 4))); do alive || break; sleep 0.25; done
  if alive; then echo "      shaken at $t0: the process still runs $1 s later | $(said)"; return 1; fi
  t1="$(events | grep am_proc_died | grep -F "$PID" | tail -n 1 | awk '{print $1}')"
  echo "      shaken at $t0: the process ended at ${t1:-?} ($(python -c "print('%.1f s later' % (${t1:-0} - $t0))"))"
}
until_frozen() {
  for _ in $(seq 1 60); do is_frozen && { echo "      frozen by Android"; return; }; sleep 2; done
  echo "      not frozen after 2 minutes"
}
picture() { "$ADB" -s "$DEVICE" exec-out screencap -p > "$L.$1.png"; echo "      picture: $L.$1.png"; }
typed() { "$ADB" -s "$DEVICE" shell setprop debug.restoreleft "'$1'"; }
until_said() { # until_said <text> <seconds>
  for _ in $(seq 1 "$2"); do app | grep -qE "$1" && break; sleep 1; done
  echo "      $(app | grep -E "$1" | tail -n 1 | sed -E 's/^[0-9-]+ ([0-9:]+)[^]]*\] /\1 /' | cut -c1-190)"
}
open_again() {
  sh input keyevent KEYCODE_WAKEUP; sh wm dismiss-keyguard >/dev/null 2>&1
  sh am start -n "$ACT" >/dev/null 2>&1
  echo "      opened again $(($(date +%s) - LEFT)) s after it was left"
}

stop_servers() {
  kill ${SP:-} ${PP:-} 2>/dev/null
  # On Windows they outlive the shells that started them.
  command -v powershell >/dev/null 2>&1 && powershell -NoProfile -Command "Get-CimInstance Win32_Process -Filter \"Name like 'python%'\" | Where-Object { \$_.CommandLine -match '--port $PORT' -or \$_.CommandLine -match 'slow_proxy.py $SLOW' } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force }" >/dev/null 2>&1
  "$ADB" -s "$DEVICE" emu sensor set acceleration "$ACCEL" >/dev/null 2>&1
  typed ''
  [ -n "${W:-}" ] && { sleep 1; rm -rf "$W"; }
}
trap stop_servers EXIT

begin() { # servers, a fresh install, and the restore up to its first file
  W="$(mktemp -d)"; local ww; ww="$(cygpath -m "$W" 2>/dev/null || echo "$W")"
  ( cd server && SYNC_DB_URL="sqlite:///$ww/sync.db" SYNC_BLOB_DIR="$ww/blobs" SYNC_STAGING_DIR="$ww/staging" \
      exec python -m uvicorn app.main:create_app --factory --port $PORT --log-level warning ) > "$L.server.log" 2>&1 & SP=$!
  python tool/slow_proxy.py $SLOW $PORT "${RATE:-15000}" down > "$L.line.log" 2>&1 & PP=$!
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:$PORT/health" >/dev/null && break; sleep 0.5; done
  "$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1
  "$ADB" -s "$DEVICE" install -r build/app/outputs/flutter-apk/app-debug.apk >/dev/null || { echo "install failed"; exit 1; }
  grant_media "$ADB" "$DEVICE" "$PKG"
  sh input keyevent KEYCODE_WAKEUP; sh wm dismiss-keyguard >/dev/null 2>&1
  if [ "$CASE" = decoy ]; then typed decoy; else typed ''; fi
  "$ADB" -s "$DEVICE" logcat -c; "$ADB" -s "$DEVICE" logcat -b events -c
  sh am start -n "$ACT" >/dev/null
  for _ in $(seq 1 240); do app | grep -qE "coming back|FAIL" && break; sleep 1; done
  PID="$(sh pidof "$PKG")"; APPUID="$(sh pm list packages -U "$PKG" | sed -n 's/.*uid://p' | head -n 1)"
  echo "      $(said)"
  app | grep -q "coming back" || return 1
}
finish() {
  echo "      Android's events:"; events | sed 's/^ */        /' | cut -c1-140
  "$ADB" -s "$DEVICE" logcat -d -v time > "$L.logcat.txt" 2>/dev/null
  app > "$L.app.txt"
  "$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1
  stop_servers; W=""
}

for CASE in "$@"; do
  L="$OUT/$CASE"
  if [ "$CASE" = build ]; then
    flutter build apk --debug --target-platform android-x64 -t integration_test/restore_left_device_test.dart \
      --dart-define=SYNC_SERVER=http://10.0.2.2:$PORT --dart-define=SLOW_SERVER=http://10.0.2.2:$SLOW > "$L.log" 2>&1 ||
      { tail -n 20 "$L.log"; exit 1; }
    echo "built"; continue
  fi
  echo "== $CASE, $(date '+%F %T'), Android $(sh getprop ro.build.version.release)"
  begin || { finish; continue; }
  LEFT=$(date +%s)
  case "$CASE" in
    home)
      sh input keyevent KEYCODE_HOME; echo "      Home"
      looks 9 1 && until_frozen; look
      if ! shake 5; then
        open_again; sleep 2; picture back; look
        typed own; until_said "typed" 40; looks 16 5; picture pin; typed ''
        sh input keyevent KEYCODE_HOME; echo "      Home"; LEFT=$(date +%s); sleep 10; look
        shake 30 && { open_again; until_said "started again" 40; }
      fi ;;
    screenoff)
      sh input keyevent KEYCODE_SLEEP; echo "      the screen off"
      looks 30 6 && shake 30; open_again; until_said "started again" 40 ;;
    idle)
      if looks 42 6; then picture idle; looks 16 5; shake 30; until_said "started again" 40; picture after; fi ;;
    decoy)
      sh input keyevent KEYCODE_HOME; echo "      Home"; sleep 3; open_again
      until_said "typed" 40
      for _ in $(seq 1 60); do alive || break; sleep 0.5; done
      alive && echo "      the process still runs" || echo "      the process has ended"
      sleep 1; picture ended; until_said "started again" 40; picture again; until_said "reopened" 60 ;;
    *) echo "unknown case $CASE" ;;
  esac
  finish
done
