#!/usr/bin/env bash
# What Android does with a restore whose app is left while the files come
# back (integration_test/restore_left_device_test.dart, built as the app
# itself). It measures; it does not pass or fail. The files come over the
# device's own network (10.0.2.2, the PC as an emulator sees it), not
# through adb reverse, so that Android's rules for apps in the background
# count for them.
#
#   home       left with Home for AWAY seconds; a hard shake (the panic lock)
#              then; opened again
#   screenoff  the screen switched off for AWAY seconds, half of them in
#              Android's deep sleep (Doze); a hard shake then
#   return     left for 20 s, opened again (the cover), the PIN typed
#   idle       not left, not touched: the cover after 30 s; shaken there
#   decoy      left and opened again; a decoy's PIN typed on the cover, and
#              again when the app has come back
#   notice     notifications allowed: what Android holds and shows of it; a
#              tap on it
#   limit      Android's time limit for the service, set to 40 s for this
#   restricted left, then the app's battery use set to "Restricted"
#   refused    the same before the restore, then left
#   limitoff, restrictedoff   as "limit" and "restricted", the screen off
#   standbyoff the screen off, the app put into Android's strictest standby
#              bucket and called idle
#   stop       "Stop" in the list of active apps
#   swiped     swiped out of the recent apps
#   ends       left, and the restore ends by itself (RATE: 150000, say)
#   endson     the same with the app on screen (RATE: 600000, say)
#   views      a recording of leaving, the recent apps, and coming back from
#              there, from the launcher and after the screen was off. The
#              app's window can't be recorded while it is protected; "bare"
#              builds it without that, to see what somebody looking at the
#              phone sees ("views" after "bare" goes to views_bare)
#   killed     the process killed three times while files come back; each time
#              opened again, and the restore started again
#
# After "stop", "swiped" and "killed" the restore is started again, and in
# the end every file is compared. Every case ends with a look at what is
# left of the service: its record, its wake lock, its notification.
#
# Pictures of the screen go to build/tmp/restore_left.
#
# Usage: tool/restore_left_test.sh <emulator-id> build|bare|<case> ...
# RATE: bytes a second for the whole restore (default 15000: over 6 minutes).
# AWAY: seconds left alone in "home" and "screenoff" (default 330).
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
shake() { # a hard shake; then how long until the process is gone (at most $1 s)
  local t0 t1 i
  t0="$(now)"
  for i in 1 2 3; do
    "$ADB" -s "$DEVICE" emu sensor set acceleration 60:0:0 >/dev/null; sleep 0.25
    "$ADB" -s "$DEVICE" emu sensor set acceleration "$ACCEL" >/dev/null; sleep 0.25
  done
  for i in $(seq 1 $(($1 * 4))); do alive || break; sleep 0.25; done
  if alive; then echo "      shaken at $t0: the process still runs $1 s later | $(said)"; return 1; fi
  echo "      shaken: the process ended $(died_since "$t0")"
}
died_since() { # died_since <time>: Android's own time of the end
  local t1; t1="$(events | grep am_proc_died | grep -F "$PID" | tail -n 1 | awk '{print $1}')"
  [ -n "$t1" ] && python -c "print('%.1f s later' % ($t1 - $1))" || echo "(no time from Android)"
}
left() { # left <when>: what there is of the service, one line
  local rec wake note
  rec="$(sh dumpsys activity services "$PKG" | grep -c "ServiceRecord.*SyncService")"
  # The locks held now; further down are those of the past.
  wake="$(sh dumpsys power | awk '/^Wake Locks: size/{f=1} f&&/^ *$/{f=0} f' | grep -c "files:sync")"
  note="$(sh dumpsys notification --noredact | grep "NotificationRecord(" | grep -c "pkg=$PKG")"
  echo "      $1: service $rec, wake lock $wake, notification $note"
}
picture() { "$ADB" -s "$DEVICE" exec-out screencap -p > "$L.$1.png"; echo "      picture: $L.$1.png"; }
service() { # the service as Android sees it
  echo "      service: $(sh dumpsys activity services "$PKG" | grep -A 40 "SyncService" | grep -oE "isForeground=[a-z]+ foregroundId=[0-9]+ types=[0-9a-fx]+|foregroundNoti=[^ ]+.*" | tr '\n' ' ' | cut -c1-230)"
}
gone_after() { # gone_after <seconds>: how long until the process is gone
  local t0; t0=$(date +%s)
  for _ in $(seq 1 $(($1 * 4))); do alive || break; sleep 0.25; done
  alive && echo "      the process still runs $1 s later | $(said)" || echo "      the process has ended, within $(($(date +%s) - t0 + 1)) s${2:+; $(died_since "$2")}"
}
android_says() { "$ADB" -s "$DEVICE" logcat -d -v time 2>/dev/null | tr -d '\r' | grep -F "$PKG" | grep -iE "ActivityManager|AppRestriction" | grep -iE "timeout|time limit|foreground service|stopping|idle|restrict" | tail -n 4 | cut -c1-210 | sed 's/^/        /'; }
record() { # record <name> <seconds>: goes on while the script does
  "$ADB" -s "$DEVICE" shell "screenrecord --time-limit $2 /sdcard/restore_left_$1.mp4" >/dev/null 2>&1 & REC=$!
  sleep 1.5
}
recorded() { # its pictures, eight a second, on one sheet
  wait "$REC"
  "$ADB" -s "$DEVICE" pull "/sdcard/restore_left_$1.mp4" "$L.$1.mp4" >/dev/null 2>&1
  sh rm -f "/sdcard/restore_left_$1.mp4"
  ffmpeg -y -loglevel error -i "$L.$1.mp4" -vf "fps=8,scale=135:-1,tile=16x7" -frames:v 1 "$L.$1.png" && echo "      pictures: $L.$1.png"
}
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
  # As they were.
  sh device_config delete activity_manager data_sync_fgs_timeout_duration >/dev/null 2>&1
  sh dumpsys deviceidle unforce >/dev/null 2>&1; sh dumpsys battery reset >/dev/null 2>&1
  sh cmd statusbar collapse >/dev/null 2>&1
  sh "rm -f /sdcard/restore_left_*.mp4 /sdcard/restore_left.xml" >/dev/null 2>&1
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
  case "$CASE" in home|limit|restricted) ;; *) sh pm grant "$PKG" android.permission.POST_NOTIFICATIONS ;; esac
  if [ "${CASE%off}" = limit ]; then sh device_config put activity_manager data_sync_fgs_timeout_duration 40000; fi
  if [ "$CASE" = refused ]; then sh cmd appops set "$PKG" RUN_ANY_IN_BACKGROUND ignore; fi
  "$ADB" -s "$DEVICE" logcat -c; "$ADB" -s "$DEVICE" logcat -b events -c
  sh am start -n "$ACT" >/dev/null
  for _ in $(seq 1 240); do app | grep -qE "coming back|FAIL" && break; sleep 1; done
  PID="$(sh pidof "$PKG")"; APPUID="$(sh pm list packages -U "$PKG" | sed -n 's/.*uid://p' | head -n 1)"
  echo "      $(said)"
  app | grep -q "coming back" || return 1
  # Android may hold a service's notification back for its first 10 s.
  if [ "$CASE" != endson ]; then sleep 11; fi
  left "while files come back"
}
finish() {
  # The restore still runs where nothing in the case has ended it.
  if [ -n "${PID:-}" ] && alive && app | tail -n 1 | grep -q "covered=\|busy=true"; then shake 30; fi
  left "afterwards"
  echo "      Android's events:"; events | sed 's/^ */        /' | cut -c1-140
  "$ADB" -s "$DEVICE" logcat -d -v time > "$L.logcat.txt" 2>/dev/null
  app > "$L.app.txt"
  "$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1
  stop_servers; W=""
}

for CASE in "$@"; do
  L="$OUT/$CASE${BARE:-}"
  if [ "$CASE" = build ] || [ "$CASE" = bare ]; then
    BARE=""; [ "$CASE" = bare ] && BARE="_bare"
    flutter build apk --debug --target-platform android-x64 -t integration_test/restore_left_device_test.dart \
      --dart-define=SECURE_WINDOW=$([ "$CASE" = bare ] && echo false || echo true) \
      --dart-define=SYNC_SERVER=http://10.0.2.2:$PORT --dart-define=SLOW_SERVER=http://10.0.2.2:$SLOW > "$L.log" 2>&1 ||
      { tail -n 20 "$L.log"; exit 1; }
    echo "built"; continue
  fi
  echo "== $CASE, $(date '+%F %T'), Android $(sh getprop ro.build.version.release)"
  begin || { finish; continue; }
  LEFT=$(date +%s)
  case "$CASE" in
    home)
      service; sh input keyevent KEYCODE_HOME; echo "      Home"
      if looks "${AWAY:-330}" 15; then
        sh cmd statusbar expand-notifications; sleep 2; picture drawer; sh cmd statusbar collapse
        service; shake 30
        open_again; until_said "started again" 40; sleep 1; picture back
      fi ;;
    screenoff)
      sh input keyevent KEYCODE_SLEEP; echo "      the screen off"
      if looks $((${AWAY:-330} / 2)) 15; then
        sh dumpsys battery unplug; echo "      Doze: $(sh dumpsys deviceidle force-idle | tail -n 1)"
        looks $((${AWAY:-330} / 2)) 15 && shake 30
      fi
      open_again; until_said "started again" 40 ;;
    return)
      sh input keyevent KEYCODE_HOME; echo "      Home"
      looks 20 5; open_again; sleep 2; picture back; look
      typed own; until_said "typed" 40; looks 16 5; picture pin ;;
    idle)
      if looks 42 6; then picture idle; looks 16 5; shake 30; until_said "started again" 40; picture after; fi ;;
    decoy)
      sh input keyevent KEYCODE_HOME; echo "      Home"; sleep 3; open_again
      until_said "typed" 40
      gone_after 30; sleep 1; picture ended; until_said "started again" 40; picture again; until_said "reopened" 60 ;;
    notice)
      sh input keyevent KEYCODE_HOME; echo "      Home"; sleep 12
      sh dumpsys notification --noredact | grep -A 60 "pkg=$PKG" | grep -E "importance=|vis=|android.title=|android.text=|channel=|flags=|mImportance|lockscreenVis" | sed 's/^ */        /' | cut -c1-200 | head -n 12
      sh cmd statusbar expand-notifications; sleep 2; picture drawer
      echo "      $(sh uiautomator dump /sdcard/restore_left.xml >/dev/null 2>&1; sh cat /sdcard/restore_left.xml | grep -oE 'text="[^"]+"' | tr '\n' ' ' | cut -c1-400)"
      sh rm -f /sdcard/restore_left.xml ;;
    limit)
      sh input keyevent KEYCODE_HOME; echo "      Home"
      gone_after 70; android_says; open_again; until_said "reopened" 60 ;;
    restricted)
      sh input keyevent KEYCODE_HOME; echo "      Home"; looks 10 5
      T0="$(now)"; sh cmd appops set "$PKG" RUN_ANY_IN_BACKGROUND ignore; echo "      battery use: Restricted"
      gone_after 40 "$T0"; android_says; open_again; until_said "reopened" 60 ;;
    limitoff)
      sh input keyevent KEYCODE_SLEEP; echo "      the screen off"
      gone_after 70; android_says; left "with the screen still off"; open_again; until_said "reopened" 60 ;;
    restrictedoff)
      sh input keyevent KEYCODE_SLEEP; echo "      the screen off"; looks 10 5
      T0="$(now)"; sh cmd appops set "$PKG" RUN_ANY_IN_BACKGROUND ignore; echo "      battery use: Restricted"
      gone_after 40 "$T0"; android_says; left "with the screen still off"; open_again; until_said "reopened" 60 ;;
    standbyoff)
      sh input keyevent KEYCODE_SLEEP; echo "      the screen off"; looks 10 5
      sh am set-standby-bucket "$PKG" restricted; sh cmd activity make-uid-idle "$PKG"; echo "      standby bucket: $(sh am get-standby-bucket "$PKG"), called idle"
      looks 90 15; android_says ;;
    ends)
      sh input keyevent KEYCODE_HOME; echo "      Home"
      gone_after 200; left "still away"; open_again; until_said "reopened" 60 ;;
    endson)
      for _ in $(seq 1 120); do app | tail -n 1 | grep -q "busy=false" && break; sleep 1; done
      sleep 3; look; left "ended, the vault open on screen" ;;
    refused)
      service; sh input keyevent KEYCODE_HOME; echo "      Home"
      gone_after 15; open_again; until_said "started again" 40 ;;
    stop)
      sh input keyevent KEYCODE_HOME; echo "      Home"; looks 10 5
      typed resume; T0="$(now)"; sh am stop-app "$PKG"; echo "      Stop"; gone_after 15 "$T0"
      left "still away"; open_again; until_said "reopened" 60; until_said "resumed:|FAIL" 300; until_said "resumed, backed|FAIL" 60 ;;
    swiped)
      sh input keyevent KEYCODE_HOME; echo "      Home"; looks 10 5
      TASK="$(sh dumpsys activity recents | grep -F "$PKG" | grep -oE "Task\{[^ ]+ #[0-9]+" | grep -oE "[0-9]+$" | head -n 1)"
      typed resume; T0="$(now)"; sh am stack remove "$TASK"; echo "      swiped out of the recent apps (task $TASK)"; gone_after 15 "$T0"
      left "still away"; open_again; until_said "reopened" 60; until_said "resumed:|FAIL" 300; until_said "resumed, backed|FAIL" 60 ;;
    views)
      record recents 14; sh input keyevent KEYCODE_HOME; sleep 2
      sh input keyevent KEYCODE_APP_SWITCH; sleep 3; picture recents_list
      sh input tap 540 1000; sleep 3; look; recorded recents
      sh input keyevent KEYCODE_HOME; sleep 5
      record launcher 7; sh am start -n "$ACT" >/dev/null 2>&1; sleep 3; look; recorded launcher
      sh input keyevent KEYCODE_SLEEP; sleep 5
      record screen_on 7; sh input keyevent KEYCODE_WAKEUP; sh wm dismiss-keyguard >/dev/null 2>&1; recorded screen_on; look ;;
    killed)
      typed resume
      for n in 1 2 3; do
        sleep $((4 + RANDOM % 9)); look
        sh run-as "$PKG" kill -9 "$PID"; echo "      killed"; gone_after 5
        "$ADB" -s "$DEVICE" logcat -c; LEFT=$(date +%s); open_again
        until_said "reopened" 90; PID="$(sh pidof "$PKG")"
      done
      until_said "resumed:|FAIL" 240; until_said "resumed, backed|FAIL" 60 ;;
    *) echo "unknown case $CASE" ;;
  esac
  finish
done
