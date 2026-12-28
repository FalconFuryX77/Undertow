#!/usr/bin/env bash
# A vault left open too long locks on the way back into the app, before
# anything of it is drawn, also when no timer could run meanwhile, as in the
# phone's sleep (integration_test/away_device_test.dart, built as the app
# itself). Every case ends as passed or FAILED, or as NOT RUN if this Android
# can't do it.
#
#   order    left and opened again 14 times: with Home, by the screen going
#            off, and with Home from Android's file picker and from its
#            question for the microphone. Each time Dart hears how long the
#            app was away before any state of the app and before a frame, and
#            the time is right
#   intime   "Lock when I leave the app" off, idle time 15 s, Dart's timers
#            standing still: back after 8 s, the vault is open
#   idle     the same, back after 18 s: locked, no frame of the vault, and the
#            app is back at its cover by itself, in a new process
#   picker   the switch on, the timers standing still: back from the file
#            picker after 10 s, open; left there with Home for 3 min 5 s, locked
#   frozen   as "idle", with 60 s and real timers: once another app has been
#            opened Android freezes this one by itself, and it thaws only as
#            it is opened, with its time over
#   doze     the screen off, in Android's deep sleep for 20 s: the time is
#            still right. (An emulator's clocks do not stand still in it, as
#            a phone's do)
#
# All of it takes about a quarter of an hour, "picker" alone five minutes.
#
# How the time is checked: by the phone's other clock (within a second), and
# from outside: the app was away at least from when it was seen to have
# stopped until it was asked for again, at most from when it was sent away
# until the message was seen.
#
# What the script changes on the emulator it notes first, and puts back at the
# end, also after Ctrl-C: the time until the screen goes off, the battery's
# plug, Android's deep sleep, the screen (off again if it was), the property
# debug.away. The app is installed for this and removed again. "frozen" also
# opens Android's settings for a second.
#
# Usage: tool/away_test.sh <emulator-id> build|<case> ...
#        tool/away_test.sh <emulator-id>          builds, and runs every case
set -u # not pipefail: "lines | grep -q" then fails when grep is done before the rest

DEVICE="${1:?emulator id}"; shift
[ $# -gt 0 ] || set -- build order intime idle picker frozen doze
BUILD=""; [ "$1" != build ] || { BUILD=yes; shift; }
for CASE in "$@"; do
  case "$CASE" in order|intime|idle|picker|frozen|doze) ;; *) echo "no such case: $CASE"; exit 1 ;; esac
done
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
ACT="$PKG/com.videotrimmer.local.MainActivity"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
OUT="build/tmp/away"; mkdir -p "$OUT"
case "$DEVICE" in emulator-*) ;; *) echo "only for an emulator (it changes the battery and the sleep of the device)"; exit 1 ;; esac

if [ -n "$BUILD" ]; then
  flutter build apk --debug --target-platform android-x64 -t integration_test/away_device_test.dart > "$OUT/build.log" 2>&1 ||
    { tail -n 20 "$OUT/build.log"; exit 1; }
  echo "built"
  [ $# -gt 0 ] || exit 0
fi

source tool/phone_guard.sh
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1

# (Without the variable, Git Bash turns the emulator's paths into Windows ones.)
sh() { MSYS_NO_PATHCONV=1 "$ADB" -s "$DEVICE" shell "$@" | tr -d '\r'; }
prop() { sh setprop debug.away "'$1'"; }
[ "$(sh echo here)" = here ] || { echo "no answer from $DEVICE"; exit 1; }

# ─── As it was, and back to that ─────────────────────────────────────
WAS_TIMEOUT="$(sh settings get system screen_off_timeout)"
WAS_AWAKE="$(sh dumpsys power | grep -m 1 -oE "mWakefulness=[A-Za-z]+")"
WAS_PROP="$(sh getprop debug.away)"
WAS_FORCED="$(sh dumpsys deviceidle | grep -m 1 -oE "mForceIdle=(true|false)")"
# Set by hand, and by whom: "UPDATES STOPPED". Then the plug goes back to that.
WAS_BATTERY="$(sh dumpsys battery)"
INSTALLED=""

plug() { # plug <the name in dumpsys> <the name for "set">
  local on; on="$(printf '%s\n' "$WAS_BATTERY" | grep -m 1 -F "$1 powered:" | grep -oE "true|false")"
  [ -n "$on" ] && sh dumpsys battery set "$2" "$([ "$on" = true ] && echo 1 || echo 0)" >/dev/null 2>&1
}
awake_again() { # out of the deep sleep, the battery as it was
  if [ "$WAS_FORCED" != mForceIdle=true ]; then sh dumpsys deviceidle unforce >/dev/null 2>&1; fi
  if printf '%s\n' "$WAS_BATTERY" | grep -q "UPDATES STOPPED"; then plug AC ac; plug USB usb; plug Wireless wireless
  else sh dumpsys battery reset >/dev/null 2>&1; fi
}
as_it_was() {
  trap - EXIT; trap '' INT TERM
  awake_again
  if [ -n "$INSTALLED" ]; then "$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1; fi
  prop "$WAS_PROP"
  case "$WAS_TIMEOUT" in ''|null) sh settings delete system screen_off_timeout >/dev/null 2>&1 ;; *) sh settings put system screen_off_timeout "$WAS_TIMEOUT" ;; esac
  case "$WAS_AWAKE" in *Asleep|*Dozing) sh input keyevent KEYCODE_SLEEP ;; esac
}
trap as_it_was EXIT
trap 'exit 130' INT TERM

# ─── The app's lines ─────────────────────────────────────────────────
SINCE=0.000 PID="" MARK=0 BAD="" FAILED="" NOT_RUN=""
bad() { BAD="$BAD
        - $1"; echo "      FAIL: $1"; }
app() { "$ADB" -s "$DEVICE" logcat -d -v epoch -t "$SINCE" -s flutter:I 2>/dev/null | tr -d '\r' | sed -n 's/^.*\[away\] //p'; }
# "<process> <number> <kind> …": those of the open vault's process since the mark.
lines() { app | awk -v p="$PID" -v m="$MARK" '$1 == p && $2 > m'; }
mark() { MARK="$(app | awk -v p="$PID" '$1 == p { n = $2 } END { print n + 0 }')"; }
heard() { # heard <pattern> <seconds>: true once such a line has come since the mark
  local end=$(($(date +%s) + $2))
  until lines | grep -qE "$1"; do [ "$(date +%s)" -lt "$end" ] || return 1; sleep 0.2; done
}
ms() { date +%s%3N; }
alive() { [ -n "$(sh ls -d "/proc/$PID" 2>/dev/null)" ]; }
in_front() { # this app is what is on screen
  sh dumpsys activity activities | grep -E "topResumedActivity|mResumedActivity" | grep -qE "$PKG/(com\.videotrimmer\.local)?\.MainActivity[ }]"
}
picture() { "$ADB" -s "$DEVICE" exec-out screencap -p > "$OUT/$CASE.png"; echo "      picture: $OUT/$CASE.png"; }

# ─── Leaving, and coming back ────────────────────────────────────────
begin() { # begin <lock when left:idle time:timers>: the app started afresh, its vault open
  sh am force-stop "$PKG"; prop "$1"
  sh input keyevent KEYCODE_WAKEUP; sh wm dismiss-keyguard >/dev/null 2>&1
  SINCE="$(sh date +%s).000"; PID=""; MARK=0
  sh am start -n "$ACT" >/dev/null
  local end=$(($(date +%s) + 180))
  until app | grep -qE " (ready|FAIL)"; do [ "$(date +%s)" -lt "$end" ] || break; sleep 0.5; done
  PID="$(app | awk '$3 == "ready" { print $1; exit }')"
  # Started again by itself after a lock, it is to stay at its cover.
  prop ''
  [ -n "$PID" ] || { bad "no open vault: $(app | tail -n 1)"; return 1; }
  echo "      $(app | grep -m 1 " ready " | cut -d' ' -f3-)"
  sleep 1
}
# When it was sent away; when it was seen to have stopped.
SENT=0 GONE=0
stopped() {
  heard " state paused$" 15 || { bad "not left in 15 s: $(lines | tail -n 1)"; return 1; }
  GONE="$(ms)"
}
leave() { # leave home|off|picker|question
  mark; SENT="$(ms)"
  case "$1" in
    home) sh input keyevent KEYCODE_HOME; stopped ;;
    off) sh input keyevent KEYCODE_SLEEP; stopped ;;
    picker) # it covers the app: that is the moment it is left
      prop pick; stopped || return 1
      prop ''; sleep 1; sh input keyevent KEYCODE_HOME ;;
    question) # the app shows behind it until Home
      prop ask; heard " state inactive$" 15 || { bad "no question for the microphone"; return 1; }
      prop ''; sleep 1; SENT="$(ms)"; sh input keyevent KEYCODE_HOME; stopped ;;
  esac
}
# When the app was last asked for before it said how long it was away; when that was seen.
ASKED=0 SAID=0
come_back() { # opened as from the launcher; a system screen over it is left with Back
  ASKED="$(ms)"
  sh input keyevent KEYCODE_WAKEUP; sh wm dismiss-keyguard >/dev/null 2>&1
  sh am start -n "$ACT" >/dev/null 2>&1
  local i
  for i in 1 2 3 4 5; do
    heard " message away " 3 && break
    # Android's file picker, still over the app. In a frozen or ended app
    # there may be nothing to hear any more.
    alive || return 0
    in_front && continue
    ASKED="$(ms)"; sh input keyevent KEYCODE_BACK
  done
  SAID="$(ms)"
  # The question for the microphone lets the app show, but not be in front.
  for i in 1 2 3; do
    heard " state resumed$" 3 && break
    alive || break
    in_front || sh input keyevent KEYCODE_BACK
  done
  sleep 1.5 # the second in which every frame is said
}
check_order() { # what came first since the app was left; prints a summary
  local found l
  found="$(lines | awk '
    $3 == "state" && $4 == "paused" { left = 1; said = 0; next }
    $3 == "message" { said = 1; n++; next }
    # One on its way when the app stopped is still drawn, a moment later.
    left && !said && $3 == "frame" && $5 > 700 { print "BEFORE: a frame, " $5 " ms after it was left"; next }
    left && !said && $3 == "state" { print "BEFORE: the state " $4; next }
    $3 == "state" && $4 == "resumed" { left = 0; next }
    said && $3 == "frame" { f[$4]++ }
    END { print "messages=" n + 0 " frames: vault=" f["vault"] + 0 " cover=" f["cover"] + 0 }')"
  FRAMES="$(printf '%s\n' "$found" | tail -n 1)"
  l="$(printf '%s\n' "$found" | sed -n 's/^BEFORE: //p' | head -n 1)"
  [ -z "$l" ] || bad "before the app heard how long it was away: $l"
}
AWAY=0
check_time() { # the first message since the app was left
  local l clock least most
  l="$(lines | grep -m 1 " message away ")"
  [ -n "$l" ] || { bad "no message on the way back"; return 1; }
  AWAY="$(echo "$l" | awk '{ print $5 }')"; clock="$(echo "$l" | sed -E 's/.* clock=(-?[0-9]+).*/\1/')"
  least=$((ASKED - GONE)); most=$((SAID - SENT))
  echo "      away $AWAY ms; the other clock: $clock; from outside: $least to $most; $FRAMES"
  [ $((AWAY - clock)) -le 1000 ] && [ $((clock - AWAY)) -le 1000 ] || bad "$AWAY ms, but $clock by the other clock"
  # Half a second for two computers' clocks.
  [ "$AWAY" -ge $((least - 500)) ] && [ "$AWAY" -le $((most + 500)) ] || bad "$AWAY ms, but from outside $least to $most"
}
back_open() { # in the same process, the vault on screen
  check_order; check_time
  lines | grep -m 1 " message away " | grep -q "vault=open$" || bad "not open when the app came back"
  lines | grep -q " after it vault=open$" || bad "locked by the message"
  lines | grep -q " frame vault " || bad "no frame with the vault"
  lines | grep -q " locked$" && bad "locked"
  alive || bad "the process has ended"
  in_front || bad "the app is not what is on screen"
}
back_locked() { # back_locked <least ms away>|"": no frame of it; the cover, by itself, in a new process
  local end new
  check_order
  if [ -n "$1" ]; then
    check_time && [ "$AWAY" -ge "$1" ] || bad "away for $AWAY ms, the case needs $1"
    lines | grep -m 1 " message away " | grep -q "vault=open$" || bad "locked before the app came back: the timers did not stand still"
    lines | grep -q " after it vault=locked$" || bad "not locked by the message: $(lines | grep -m 1 " after it ")"
  fi
  # Whichever came first, the message or a timer.
  lines | awk '$3 == "state" && $4 == "paused" { left = 1 } left && $3 == "frame" && $4 == "vault" && $5 > 700 { bad = 1 } END { exit !bad }' &&
    bad "a frame with the vault on the way back"
  end=$(($(date +%s) + 10)); while alive && [ "$(date +%s)" -lt "$end" ]; do sleep 0.25; done
  if alive; then bad "the process $PID still runs 10 s later: $(lines | tail -n 1)"; else echo "      the process $PID has ended"; fi
  # Nobody opens the app here.
  end=$(($(date +%s) + 60)); until app | grep -q " started again at "; do [ "$(date +%s)" -lt "$end" ] || break; sleep 0.5; done
  app | grep -q " started again at the cover$" || bad "not back at the cover by itself: $(app | tail -n 1)"
  new="$(app | awk '$3 == "started" { print $1; exit }')"
  if [ -n "$new" ] && [ "$new" != "$PID" ]; then echo "      a new one, $new, is at the cover"; else bad "no new process"; fi
  sleep 2; in_front || bad "the app is not what is on screen"
  picture
}
is_frozen() { sh dumpsys activity processes "$PKG" | grep -qE "isFrozen=true"; }

# ─── The cases ───────────────────────────────────────────────────────
# After the guard: nothing here is anybody's.
"$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1
INSTALLED=yes
"$ADB" -s "$DEVICE" install -r build/app/outputs/flutter-apk/app-debug.apk >/dev/null || { echo "install failed"; exit 1; }
grant_media "$ADB" "$DEVICE" "$PKG"
sh settings put system screen_off_timeout 1800000

for CASE in "$@"; do
  echo "== $CASE, $(date '+%F %T'), Android $(sh getprop ro.build.version.release)"
  BAD="" SKIP=""
  case "$CASE" in
    order)
      if begin off:120:real; then
        for how in home off home off picker home off question home off picker home off question; do
          echo "   $how"
          leave "$how" || break
          sleep 2; come_back; back_open
          [ -z "$BAD" ] || break # the next would only repeat it
        done
      fi ;;
    intime)
      begin off:15:still && leave home && { sleep 7; come_back; back_open; } ;;
    idle)
      begin off:15:still && leave home && { sleep 18; come_back; back_locked 15000; } ;;
    picker)
      if begin on:30:still && leave picker; then
        sleep 9; come_back; back_open
        if [ -z "$BAD" ] && leave picker; then
          echo "      left there with Home for 3 min 5 s"
          sleep 185; come_back; back_locked 180000
        fi
      fi ;;
    frozen)
      if begin off:60:real && leave home; then
        # Left with Home alone it is "the previous app", which is not frozen.
        sh am start --activity-exclude-from-recents -a android.settings.SETTINGS >/dev/null 2>&1; sleep 1
        sh input keyevent KEYCODE_HOME
        for _ in $(seq 1 50); do is_frozen && break; sleep 1; done
        if lines | grep -q " locked$"; then SKIP="the vault locked before Android froze the app"
        elif ! is_frozen; then SKIP="Android did not freeze the app"
        else
          echo "      frozen by Android $((($(ms) - GONE) / 1000)) s after it was left"
          while [ $(($(ms) - GONE)) -lt 75000 ]; do sleep 1; done
          if ! is_frozen; then SKIP="Android thawed the app before it was opened"
          else
            come_back
            echo "      first on the way back: $(lines | awk '/ state paused$/ { left = 1; next } left && $3 != "frame"' | head -n 1 | cut -d' ' -f3-)"
            back_locked ""
          fi
        fi
      fi ;;
    doze)
      if begin off:120:real; then
        sh dumpsys battery unplug
        if leave off; then
          sh dumpsys deviceidle force-idle >/dev/null; sleep 20
          DEEP="$(sh dumpsys deviceidle get deep)"; echo "      Doze: $DEEP"
          [ "$DEEP" = IDLE ] || bad "not in the deep sleep: $DEEP"
          awake_again; come_back; back_open
        fi
        awake_again
      fi ;;
  esac
  app > "$OUT/$CASE.txt"
  SAYS="$(grep -m 1 " FAIL" "$OUT/$CASE.txt" | cut -d' ' -f3- | cut -c1-180)"
  [ -z "$SAYS" ] || bad "the app's side: $SAYS"
  "$ADB" -s "$DEVICE" logcat -d -v epoch -t "$SINCE" > "$OUT/$CASE.logcat.txt" 2>/dev/null
  grep -qE "EXCEPTION CAUGHT|Unhandled Exception|AndroidRuntime.*Process: $PKG,|ANR in $PKG" "$OUT/$CASE.logcat.txt" && bad "an exception in the log ($OUT/$CASE.logcat.txt)"
  if [ -n "$BAD" ]; then echo "   FAILED: $CASE$BAD"; FAILED="$FAILED $CASE"
  elif [ -n "$SKIP" ]; then echo "   NOT RUN: $CASE ($SKIP)"; NOT_RUN="$NOT_RUN $CASE"
  else echo "   passed: $CASE"; fi
done

[ -z "$NOT_RUN" ] || echo "not run:$NOT_RUN"
[ -z "$FAILED" ] || { echo "FAILED:$FAILED"; exit 1; }
[ -n "$NOT_RUN" ] || echo "all passed"
