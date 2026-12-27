#!/usr/bin/env bash
# What Android does with a restore whose app is left while the files come
# back (integration_test/restore_left_device_test.dart, built as the app
# itself). Every case ends as passed or FAILED. The files come over the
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
#   duress     the same with the duress PIN: how soon the process ends, and
#              what is left once the next start has finished the erase (only
#              the cover, with nothing behind it; not setup)
#   stopcode   the same with the stop code: the upload queue is gone, the
#              restore goes on, and the next PIN opens the vault. Here the
#              vault is this phone's own, its files deleted and brought back:
#              one restored for the first time has no stop code yet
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
#   swipes     the same eight times, each time opened again and the restore
#              started again: with the app on screen, right after Home, later
#   underend, underendoff   not touched: the restore ends under the cover, on
#              screen (RATE: 100000, say); then left with Home, or the screen
#              goes off: only that ends the process
#   screenon   films the screen going off over the open vault, and on again
#   starts     films the first screen of a start, after a lock and without one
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
# After "stop", "swiped", "killed" and "stopcode" the restore is started again,
# and in the end every file is compared. Every case ends with a look at what is
# left of the service: its record, its wake lock, its notification.
#
# Pictures of the screen go to build/tmp/restore_left.
#
# Usage: tool/restore_left_test.sh <emulator-id> build|bare|<case> ...
# RATE: bytes a second for the whole restore (default 15000: over 6 minutes;
# for "killed", which waits for its end, 60000).
# AWAY: seconds left alone in "home" and "screenoff" (default 330).
set -uo pipefail

DEVICE="${1:?emulator id}"; shift
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
# As its icon opens it: how the app comes back after a lock depends on that.
ICON="-a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n $PKG/com.videotrimmer.local.Pictures"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
OUT="build/tmp/restore_left"; mkdir -p "$OUT"
PORT=8396; SLOW=8397
case "$DEVICE" in emulator-*) ;; *) echo "only for an emulator (it shakes it, and reaches the PC as 10.0.2.2)"; exit 1 ;; esac
source tool/phone_guard.sh
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1

# (Without the variable, Git Bash turns the emulator's paths into Windows ones.)
sh() { MSYS_NO_PATHCONV=1 "$ADB" -s "$DEVICE" shell "$@" | tr -d '\r'; }
app() { "$ADB" -s "$DEVICE" logcat -d -v time -s flutter:I 2>/dev/null | tr -d '\r' | grep -F "[restoreleft]"; }
said() { app | tail -n 1 | sed -E 's/^[0-9-]+ ([0-9:]+)[^]]*\] /\1 /' | cut -c1-190; }
now() { sh date +%s.%3N; }
ACCEL="$("$ADB" -s "$DEVICE" emu sensor get acceleration | tr -d '\r' | sed -n 's/^acceleration = //p')"

on_the_vault() { # the PIN is typed, and the vault's own screen is there
  until_said "typed" 40
  for _ in $(seq 1 20); do app | tail -n 1 | grep -q "covered=false.*sees=restore" && break; sleep 0.5; done
  look; app | tail -n 1 | grep -q "covered=false.*sees=restore" || bad "not on the vault's own screen"
}
# What is not as it should be. A case has passed if there is nothing of it.
BAD=""
bad() { BAD="$BAD
        - $1"; echo "      FAIL: $1"; }

look() { # one line: seconds since the app was left, Android's view, the line, the app
  local s adj frozen net
  s=$(($(date +%s) - LEFT))
  adj="$(sh cat "/proc/$PID/oom_score_adj" 2>/dev/null)"
  frozen="$(sh dumpsys activity processes "$PKG" | grep -oE "isFrozen=(true|false)" | head -n 1)"
  net="$(sh dumpsys netpolicy | grep -E "UID=$APPUID .*blocked_state" | grep -oE "effective=[A-Z_|]+" | head -n 1)"
  FROZEN="$frozen" NET="${net#effective=}"
  printf '%4ss adj=%-4s %-14s net blocked: %-15s | line %s | %s\n' "$s" "${adj:-gone}" "${frozen:-?}" "${net#effective=}" "$(tail -n 1 "$L.line.log" | cut -d' ' -f3-)" "$(said)"
}
alive() { [ -n "$(sh ls -d "/proc/$PID" 2>/dev/null)" ]; }
looks() { # looks <seconds> <every>: until then the restore is to go on, with the network and not frozen
  local end=$(($(date +%s) + $1)) files; files="$(files_now)"
  while [ "$(date +%s)" -lt "$end" ]; do
    sleep "$2"; look
    alive || { bad "the process has ended by itself"; return 1; }
    [ "$FROZEN" = "isFrozen=true" ] && bad "frozen"
    [ "$NET" = NONE ] || bad "no network: $NET"
  done
  # The slowest line in use brings a file in 10 s.
  [ "$1" -lt 30 ] || [ "$(files_now)" -gt "$files" ] || bad "no file came back in $1 s"
}
files_now() { app | grep -oE " files=[0-9]+" | tail -n 1 | tr -dc 0-9; }
events() { "$ADB" -s "$DEVICE" logcat -b events -d -v epoch 2>/dev/null | tr -d '\r' | grep -E "am_(freeze|unfreeze|proc_died|kill|proc_start)" | grep -F "$PKG" | grep -v ":media"; }
shake() { # a hard shake; then how long until the process is gone (at most $1 s)
  local t0 t1 i
  t0="$(now)"
  for i in 1 2 3; do
    "$ADB" -s "$DEVICE" emu sensor set acceleration 60:0:0 >/dev/null; sleep 0.25
    "$ADB" -s "$DEVICE" emu sensor set acceleration "$ACCEL" >/dev/null; sleep 0.25
  done
  for i in $(seq 1 $(($1 * 4))); do alive || break; sleep 0.25; done
  if alive; then bad "shaken at $t0: the process still runs $1 s later | $(said)"; return 1; fi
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
  [ "${2:-}" = nothing ] && [ "$rec$wake$note" != 000 ] && bad "something is left over"
  [ "${2:-}" = all ] && [ "$rec$wake" != 11 ] && bad "no service, or no wake lock"
  return 0
}
picture() { "$ADB" -s "$DEVICE" exec-out screencap -p > "$L.$1.png"; echo "      picture: $L.$1.png"; }
service() { # the service as Android sees it
  echo "      service: $(sh dumpsys activity services "$PKG" | grep -A 40 "SyncService" | grep -oE "isForeground=[a-z]+ foregroundId=[0-9]+ types=[0-9a-fx]+|foregroundNoti=[^ ]+.*" | tr '\n' ' ' | cut -c1-230)"
}
gone_after() { # gone_after <seconds>: how long until the process is gone
  local t0; t0=$(date +%s)
  for _ in $(seq 1 $(($1 * 4))); do alive || break; sleep 0.25; done
  alive && bad "the process still runs $1 s later | $(said)" || echo "      the process has ended, within $(($(date +%s) - t0 + 1)) s${2:+; $(died_since "$2")}"
}
swipe() { # out of the recent apps
  # Only the list a user sees: elsewhere Android names tasks of earlier installs.
  local task; task="$(recents | grep -oE "Task\{[^ ]+ #[0-9]+" | grep -oE "[0-9]+$" | head -n 1)"
  T0="$(now)"; sh am stack remove "$task"; sleep 0.3
  if recents | grep -q .; then bad "NOT swiped out of the recent apps (task ${task:-none})"; exit 3; fi
  echo "      swiped out of the recent apps (task $task)"
}
recents() { sh dumpsys activity recents | grep -E "^ *\* Recent #" | grep -F "$PKG"; }
by_android() { events | grep am_proc_start | grep -c ",service,"; }
android_says() { "$ADB" -s "$DEVICE" logcat -d -v time 2>/dev/null | tr -d '\r' | grep -F "$PKG" | grep -iE "ActivityManager|AppRestriction" | grep -iE "timeout|time limit|foreground service|stopping|idle|restrict" | tail -n 4 | cut -c1-210 | sed 's/^/        /'; }
record() { # record <name> <seconds>: goes on while the script does
  MSYS_NO_PATHCONV=1 "$ADB" -s "$DEVICE" shell "screenrecord --time-limit $2 /sdcard/restore_left_$1.mp4" >/dev/null 2>&1 & REC=$!
  sleep 1.5
}
recorded() { # recorded <name> <seconds>: its pictures, eight a second, on one sheet
  wait "$REC"
  MSYS_NO_PATHCONV=1 "$ADB" -s "$DEVICE" pull "/sdcard/restore_left_$1.mp4" "$L.$1.mp4" >/dev/null 2>&1
  sh rm -f "/sdcard/restore_left_$1.mp4"
  ffmpeg -y -loglevel error -i "$L.$1.mp4" -vf "fps=8,scale=135:-1,tile=16x$(( ($2 * 8 + 15) / 16 ))" -frames:v 1 "$L.$1.png" && echo "      pictures: $L.$1.png" || bad "no recording: $1"
}
icon_at() { # where the launcher shows the app's icon
  sh uiautomator dump /sdcard/restore_left.xml >/dev/null 2>&1
  sh cat /sdcard/restore_left.xml | tr '>' '\n' | grep -E '(text|content-desc)="Pictures"' | grep -oE 'bounds="[^"]+"' | head -n 1 |
    tr -c '0-9\n' ' ' | awk '{print int(($1 + $3) / 2), int(($2 + $4) / 2)}'
  sh rm -f /sdcard/restore_left.xml
}
by_icon() { # by_icon <name>: the app started by a tap on its icon, filmed
  local at; fresh_log; sh input keyevent KEYCODE_HOME; sleep 2; at="$(icon_at)"
  if [ -z "$at" ]; then sh input swipe 540 1600 540 300 200; sleep 2; at="$(icon_at)"; fi
  [ -n "$at" ] || { bad "the launcher shows no icon of the app"; return 1; }
  record "$1" 12; sh input tap $at; until_said "started again" 40; recorded "$1" 12; first_screen "$1"
}
first_screen() { # Android's own word on the first screen of the last start
  echo "      $1: $("$ADB" -s "$DEVICE" logcat -d -v time | tr -d '\r' | grep -E "SplashScreenView.*Icon: view" | sed -E 's/^[0-9-]+ ([0-9:]+).*Icon: view: null.*/\1 without the icon;/; s/^[0-9-]+ ([0-9:]+).*Icon: view: .*/\1 with the icon;/' | tr '\n' ' ')"
}
typed() { "$ADB" -s "$DEVICE" shell setprop debug.restoreleft "'$1'"; }
said_at() { # when the app said $1, by the emulator's clock
  "$ADB" -s "$DEVICE" logcat -d -v epoch -s flutter:I 2>/dev/null | tr -d '\r' | grep -F "[restoreleft]" | grep -F "$1" | tail -n 1 | awk '{print $1}'
}
between() { # between <time> <time>
  [ -n "$1" ] && [ -n "$2" ] && python -c "print('%.1f s' % ($2 - $1))" || echo "? s"
}
# From outside, as somebody who copies the app's folder sees it.
size() { sh run-as "$PKG" stat -c %s files/thumbnails.cache 2>/dev/null; }
# The salt at the start of the vault's file: the same for as long as the vault lives.
salt() { sh "run-as $PKG head -c 32 files/thumbnails.cache | sha256sum" 2>/dev/null | cut -c1-16; }
erasing() { # the last step an unfinished erase has done (Eraser.Step; 2: the keys are gone), or "no"
  local step; step="$(sh run-as "$PKG" cat no_backup/tc 2>/dev/null)"; echo "${step:-no}"
}
queue() { [ -n "$(sh run-as "$PKG" ls -d no_backup/rc 2>/dev/null)" ] && echo there || echo gone; }
until_said() { # until_said <text> <seconds>
  for _ in $(seq 1 "$2"); do app | grep -qE "$1" && break; sleep 1; done
  app | grep -qE "$1" || bad "not said in $2 s: $1"
  echo "      $(app | grep -E "$1" | tail -n 1 | sed -E 's/^[0-9-]+ ([0-9:]+)[^]]*\] /\1 /' | cut -c1-190)"
}
fresh_log() { "$ADB" -s "$DEVICE" logcat -d -v time >> "$L.logcat.txt" 2>/dev/null; app >> "$L.app.txt"; "$ADB" -s "$DEVICE" logcat -c; }
to_the_end() { # the restore started again ends (in at most $1 s); opened once more, every file is compared
  until_said "resumed:|FAIL" "$1"; app | grep "resumed:" | grep -q " 0 failed" || bad "files did not come back"
  sleep 2; left "the restore over"; typed check; PID="$(sh pidof "$PKG")"
  sh input keyevent KEYCODE_HOME; gone_after 15; fresh_log; LEFT=$(date +%s); open_again
  reopened 40; until_said "backed up again|FAIL" 60
  app | grep -q "backed up again: 0 sent" || bad "the next backup sent files that are in it already"
}
reopened() { # the PIN opens the vault again, with $1 files (or as many as there are), all whole
  local n k
  until_said "reopened|FAIL" 90
  n="$(app | grep reopened | tail -n 1 | grep -oE "files=[0-9]+" | tr -dc 0-9)"; k="$(app | grep reopened | tail -n 1 | grep -oE "whole=[0-9]+" | tr -dc 0-9)"
  [ -n "$n" ] && [ "$n" = "$k" ] && [ "$n" -ge "${1:-1}" ] || bad "files: ${n:-?}, whole: ${k:-?}, expected: ${1:-all of them}"
}
open_again() {
  sh input keyevent KEYCODE_WAKEUP; sh wm dismiss-keyguard >/dev/null 2>&1
  sh am start $ICON >/dev/null 2>&1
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
  python tool/slow_proxy.py $SLOW $PORT "${RATE:-$([ "$CASE" = killed ] && echo 60000 || echo 15000)}" down > "$L.line.log" 2>&1 & PP=$!
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:$PORT/health" >/dev/null && break; sleep 0.5; done
  "$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1
  "$ADB" -s "$DEVICE" install -r build/app/outputs/flutter-apk/app-debug.apk >/dev/null || { echo "install failed"; exit 1; }
  grant_media "$ADB" "$DEVICE" "$PKG"
  sh input keyevent KEYCODE_WAKEUP; sh wm dismiss-keyguard >/dev/null 2>&1
  # Untouched for 30 s, the restore gets its cover before the case begins:
  # "views" and "screenon" then type the PIN, to be left from the vault's own screen.
  case "$CASE" in decoy|duress|stopcode) typed "$CASE" ;; views|screenon) typed own ;; *) typed '' ;; esac
  case "$CASE" in home|limit|restricted) ;; *) sh pm grant "$PKG" android.permission.POST_NOTIFICATIONS ;; esac
  if [ "${CASE%off}" = limit ]; then sh device_config put activity_manager data_sync_fgs_timeout_duration 40000; fi
  if [ "$CASE" = refused ]; then sh cmd appops set "$PKG" RUN_ANY_IN_BACKGROUND ignore; fi
  rm -f "$L.logcat.txt" "$L.app.txt"
  "$ADB" -s "$DEVICE" logcat -c; "$ADB" -s "$DEVICE" logcat -b events -c
  sh am start $ICON >/dev/null
  for _ in $(seq 1 240); do app | grep -qE "coming back|FAIL" && break; sleep 1; done
  case "$CASE" in decoy|duress|stopcode) typed '' ;; esac # there is one; typed when the case says so
  PID="$(sh pidof "$PKG")"; APPUID="$(sh pm list packages -U "$PKG" | sed -n 's/.*uid://p' | head -n 1)"
  echo "      $(said)"
  app | grep -q "coming back" || return 1
  # Android may hold a service's notification back for its first 10 s.
  if [ "$CASE" != endson ]; then sleep 11; fi
  left "while files come back" "$([ "$CASE" = refused ] || [ "$CASE" = endson ] || echo all)"
}
finish() {
  # The restore still runs where nothing in the case has ended it.
  if [ -n "${PID:-}" ] && alive && app | tail -n 1 | grep -q "covered=\|open=true"; then shake 30; fi
  left "afterwards" nothing
  # The app must only ever be started by its launcher icon.
  echo "      started by Android itself, for a service: $(by_android) times"
  # (Or, where the vault has an upload queue, for that queue's own job.)
  [ "$(by_android)" = 0 ] || [ "$CASE" = stopcode ] || bad "Android started the app by itself"
  echo "      Android's events:"; events | sed 's/^ */        /' | cut -c1-140
  fresh_log
  grep "EXCEPTION CAUGHT\|Unhandled Exception\|FATAL EXCEPTION" "$L.logcat.txt" >/dev/null && bad "an exception in the app's log ($L.logcat.txt)"
  grep -q "\] FAIL" "$L.app.txt" && bad "the app's side: $(grep -m 1 -oE "\] FAIL.*" "$L.app.txt" | cut -c3-180)"
  # What a failed case leaves in the app is kept, to look into.
  [ -z "$BAD" ] || "$ADB" -s "$DEVICE" exec-out run-as "$PKG" tar c files shared_prefs > "$L.failed.tar" 2>/dev/null
  "$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1
  stop_servers; W=""
  if [ -z "$BAD" ]; then echo "   passed: $CASE"; else echo "   FAILED: $CASE$BAD"; FAILED="${FAILED:-} $CASE"; fi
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
  BAD=""
  begin || { bad "the restore did not begin"; finish; continue; }
  LEFT=$(date +%s)
  case "$CASE" in
    home)
      service; sh input keyevent KEYCODE_HOME; echo "      Home"
      if looks "${AWAY:-330}" 15; then
        sh cmd statusbar expand-notifications; sleep 2; picture drawer; sh cmd statusbar collapse
        service; shake 30
        open_again; until_said "started again" 40; picture back; reopened
      fi ;;
    screenoff)
      sh input keyevent KEYCODE_SLEEP; echo "      the screen off"
      if looks $((${AWAY:-330} / 2)) 15; then
        sh dumpsys battery unplug; echo "      Doze: $(sh dumpsys deviceidle force-idle | tail -n 1)"
        looks $((${AWAY:-330} / 2)) 15 && shake 30
      fi
      open_again; until_said "started again" 40; reopened ;;
    return)
      sh input keyevent KEYCODE_HOME; echo "      Home"
      looks 20 5; open_again; sleep 2; picture back; look
      typed own; until_said "typed" 40; looks 16 5; picture pin
      app | tail -n 1 | grep -q "covered=false.*sees=restore" || bad "the PIN did not take the cover away" ;;
    idle)
      if looks 42 6; then
        app | tail -n 1 | grep -q "covered=true.*sees=cover" || bad "no cover"
        picture idle; looks 16 5; shake 30; until_said "started again" 40; picture after; fi ;;
    decoy)
      sh input keyevent KEYCODE_HOME; echo "      Home"; sleep 3; look; typed decoy; record restart 25; open_again
      until_said "typed" 40
      gone_after 30; sleep 1; picture ended; until_said "started again" 40; picture again; until_said "reopened|FAIL" 60; recorded restart 25
      app | grep -q "reopened files=0 of" || bad "the decoy PIN did not open the empty decoy" ;;
    duress)
      SIZE="$(size)"; SALT="$(salt)"
      sh input keyevent KEYCODE_HOME; echo "      Home"; sleep 3; look; typed duress; open_again
      until_said "typed duress" 40; T0="$(said_at "typed duress")"
      # Ten seconds for a check and ten for an erase, at the very most.
      gone_after 25 "$T0"
      echo "      from the PIN: the vault closes after $(between "$T0" "$(said_at "the vault closes")"); the erase soon after the end: step $(erasing)"
      left "after the end" nothing
      # On screen the app starts again by itself, and that start finishes the erase.
      until_said "erased|reopened|FAIL" 90
      app | grep "erased .*the entrance opens nothing" >/dev/null || bad "not the cover with nothing behind it: $(said)"
      for _ in $(seq 1 240); do [ "$(erasing)" = no ] && break; sleep 0.5; done
      [ "$(erasing)" = no ] || bad "the erase is not finished two minutes later: step $(erasing)"
      echo "      from the PIN: seen finished after $(between "$T0" "$(now)")"; picture erased
      [ -n "$SIZE" ] && [ "$(size)" = "$SIZE" ] || bad "the vault's file: $(size) bytes, was $SIZE"
      [ -n "$SALT" ] && [ "$(salt)" != "$SALT" ] || bad "the vault's file was not overwritten"
      LEFT_FILES="$(sh "run-as $PKG find files no_backup shared_prefs -type f" 2>/dev/null | tr '\n' ' ')"
      echo "      files left: $LEFT_FILES"
      grep -q "thumbnails.idx\|no_backup/rc/\|FlutterSecure" <<< "$LEFT_FILES" && bad "something of the vault is left"
      typed check; until_said "PINs tried|FAIL" 60
      app | grep "PINs tried: 0 of 2 known" >/dev/null || bad "a PIN still means something" ;;
    stopcode)
      [ "$(queue)" = there ] || bad "there is no upload queue to stop"
      sh input keyevent KEYCODE_HOME; echo "      Home"; sleep 3; look; typed stopcode; open_again
      until_said "typed stop-code" 40; T0="$(said_at "typed stop-code")"
      for _ in $(seq 1 60); do [ "$(queue)" = gone ] && break; sleep 0.25; done
      if [ "$(queue)" = gone ]; then echo "      the upload queue: seen gone $(between "$T0" "$(now)") after the code"; else bad "the upload queue is still there"; fi
      # Anybody looking on has seen a wrong PIN, and the restore goes on.
      looks 16 5
      app | tail -n 1 | grep -q "open=true covered=true" || bad "not a covered, open vault: $(said)"
      typed own; until_said "typed new-phone" 40; looks 16 5
      app | tail -n 1 | grep -q "covered=false" || bad "the PIN did not take the cover away"
      [ "$(queue)" = gone ] || bad "the upload queue is there again"
      typed resume; shake 30; until_said "started again" 40; reopened
      app | grep "reopened.*upload queue=false" >/dev/null || bad "the vault has an upload queue again"
      to_the_end 400 ;;
    notice)
      sh input keyevent KEYCODE_HOME; echo "      Home"; sleep 12
      sh dumpsys notification --noredact | grep -A 60 "pkg=$PKG" | grep -E "importance=|vis=|android.title=|android.text=|channel=|flags=|mImportance|lockscreenVis" | sed 's/^ */        /' | cut -c1-200 | head -n 12
      picture statusbar; sh cmd statusbar expand-notifications; sleep 2; picture drawer
      echo "      $(sh uiautomator dump /sdcard/restore_left.xml >/dev/null 2>&1; sh cat /sdcard/restore_left.xml | grep -oE 'text="[^"]+"' | tr '\n' ' ' | cut -c1-400)"
      sh rm -f /sdcard/restore_left.xml ;;
    limit)
      sh input keyevent KEYCODE_HOME; echo "      Home"
      gone_after 70; android_says; open_again; reopened ;;
    restricted)
      sh input keyevent KEYCODE_HOME; echo "      Home"; looks 10 5
      T0="$(now)"; sh cmd appops set "$PKG" RUN_ANY_IN_BACKGROUND ignore; echo "      battery use: Restricted"
      gone_after 40 "$T0"; android_says; open_again; reopened ;;
    limitoff)
      sh input keyevent KEYCODE_SLEEP; echo "      the screen off"
      gone_after 70; android_says; left "with the screen still off" nothing; open_again; reopened ;;
    restrictedoff)
      sh input keyevent KEYCODE_SLEEP; echo "      the screen off"; looks 10 5
      T0="$(now)"; sh cmd appops set "$PKG" RUN_ANY_IN_BACKGROUND ignore; echo "      battery use: Restricted"
      gone_after 40 "$T0"; android_says; left "with the screen still off" nothing; open_again; reopened ;;
    standbyoff)
      sh input keyevent KEYCODE_SLEEP; echo "      the screen off"; looks 10 5
      sh am set-standby-bucket "$PKG" restricted; sh cmd activity make-uid-idle "$PKG"; echo "      standby bucket: $(sh am get-standby-bucket "$PKG"), called idle"
      looks 90 15; android_says ;;
    swipes)
      typed resume
      for wait in on 0 0.3 1 3 on 0 6; do
        RUNS="$(left "before the swipe")"
        [ "$wait" = on ] || { sh input keyevent KEYCODE_HOME; sleep "$wait"; }
        swipe; gone_after 10 "$T0"
        grep -q "service 1" <<< "$RUNS" || bad "no restore was running at the swipe"
        sleep 8 # Android tries again after 1 s, then after about 5
        left "8 s later, swiped with \"$wait\"" nothing; echo "      started by Android itself: $(by_android) times"
        if [ "$(by_android)" != 0 ]; then bad "Android started the app by itself"; fresh_log; events > "$L.events.txt"; exit 3; fi
        fresh_log; LEFT=$(date +%s); open_again
        reopened; PID="$(sh pidof "$PKG")"; sleep 3
      done
      to_the_end 400 ;;
    underend|underendoff)
      until_said "locked t=" 200; sleep 2; look; left "ended under the cover, on screen" nothing; picture on_screen
      sleep 5; alive || bad "the process has ended with the app on screen"
      app | tail -n 1 | grep -q "open=false app=resumed sees=cover" || bad "not the cover: $(said)"
      T0="$(now)"; LEFT=$(date +%s)
      if [ "$CASE" = underend ]; then sh input keyevent KEYCODE_HOME; echo "      Home"; else sh input keyevent KEYCODE_SLEEP; echo "      the screen off"; fi
      gone_after 15 "$T0"; left "still away" nothing; open_again; reopened 40 ;;
    ends)
      sh input keyevent KEYCODE_HOME; echo "      Home"
      gone_after 200; left "still away" nothing; open_again; reopened 40 ;;
    endson)
      for _ in $(seq 1 120); do app | tail -n 1 | grep -q "busy=false" && break; sleep 1; done
      sleep 3; look; left "ended, the vault open on screen" nothing
      app | tail -n 1 | grep -q "files=40 busy=false open=true covered=false" || bad "not the open vault with 40 files: $(said)" ;;
    refused)
      service; sh input keyevent KEYCODE_HOME; echo "      Home"
      gone_after 15; open_again; reopened ;;
    stop)
      sh input keyevent KEYCODE_HOME; echo "      Home"; looks 10 5
      typed resume; T0="$(now)"; sh am stop-app "$PKG"; echo "      Stop"; gone_after 15 "$T0"
      left "still away" nothing; open_again; reopened; to_the_end 300 ;;
    swiped)
      sh input keyevent KEYCODE_HOME; echo "      Home"; looks 10 5
      typed resume; swipe; gone_after 15 "$T0"
      left "still away" nothing; open_again; reopened; to_the_end 300 ;;
    screenon)
      on_the_vault; picture before
      record screen 14; sh input keyevent KEYCODE_SLEEP; sleep 5; sh input keyevent KEYCODE_WAKEUP; sleep 3; look
      app | tail -n 1 | grep -q "covered=true.*sees=cover" || bad "no cover"
      recorded screen 14 ;;
    views)
      on_the_vault
      record recents 14; sh input keyevent KEYCODE_HOME; sleep 2
      sh input keyevent KEYCODE_APP_SWITCH; sleep 3; picture recents_list
      sh input tap 540 1000; sleep 3; look; recorded recents 14
      sh input keyevent KEYCODE_HOME; sleep 5
      record launcher 7; sh am start $ICON >/dev/null 2>&1; sleep 3; look; recorded launcher 7
      sh input keyevent KEYCODE_SLEEP; sleep 5
      # A recording begun with the screen off stays empty: single pictures.
      sh "input keyevent KEYCODE_WAKEUP; for i in 0 1 2 3 4 5; do screencap -p /data/local/tmp/restore_left_\$i.png; done"
      for i in 0 1 2 3 4 5; do MSYS_NO_PATHCONV=1 "$ADB" -s "$DEVICE" exec-out cat "/data/local/tmp/restore_left_$i.png" > "$L.screen_on_$i.png"; done
      sh "rm -f /data/local/tmp/restore_left_?.png"
      ffmpeg -y -loglevel error -i "$L.screen_on_%d.png" -vf "scale=270:-1,tile=6x1" -frames:v 1 "$L.screen_on.png" && echo "      pictures: $L.screen_on.png" || bad "no pictures of the screen coming on"
      look ;;
    starts)
      # What a start looks like at first: after a lock on screen; by a tap on
      # the icon after a lock while away, and with nothing of the app left.
      fresh_log; record lock_on_screen 12; shake 30; until_said "started again" 40; recorded lock_on_screen 12; first_screen lock_on_screen
      reopened; PID="$(sh pidof "$PKG")"
      sh input keyevent KEYCODE_HOME; gone_after 15; by_icon lock_away; reopened; PID="$(sh pidof "$PKG")"
      sh input keyevent KEYCODE_HOME; gone_after 15; sh am force-stop "$PKG"; by_icon afresh; reopened; PID="$(sh pidof "$PKG")" ;;
    killed)
      typed resume
      for n in 1 2 3; do
        sleep $((4 + RANDOM % 9)); look
        sh run-as "$PKG" kill -9 "$PID"; echo "      killed"; gone_after 5
        fresh_log; LEFT=$(date +%s); open_again
        reopened; PID="$(sh pidof "$PKG")"
      done
      to_the_end 240 ;;
    *) echo "unknown case $CASE" ;;
  esac
  finish
done
[ -z "${FAILED:-}" ] || { echo "FAILED:$FAILED"; exit 1; }
