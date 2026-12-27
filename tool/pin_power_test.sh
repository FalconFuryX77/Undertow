#!/usr/bin/env bash
# Does a PIN do its work if the phone itself locks (the power button, with a
# screen lock set) while the PIN is being checked? From Android 15 on the
# vault's hardware key can only be used while the phone is unlocked
# (HardwareKey.kt, setUnlockedDeviceRequired). This finds out and reports; it
# does not say what would be right
# (integration_test/pin_power_device_test.dart, built as the app itself).
#
#   duress     the duress PIN: is everything erased?
#   stopcode   the stop code: is the upload queue gone?
#   wrong      a wrong PIN: is it counted?
#   fifth      the fifth wrong PIN: does the lockout run? Only 1 below: whether
#              it is kept when the app is left and its process ends.
#   own        the right PIN, for comparison: does the vault open?
#
# Each case, with a vault that has all of these:
#   1. "free": the power button pressed during the check, no screen lock set.
#      The app is left, but the phone does not lock.
#   2. "calm": a screen lock set, no power button.
#      Both must do the PIN's work, or the case says nothing.
#   3. tries with both, until the phone has locked inside the check three
#      times (at most eight tries), at different places in it.
# After each: the phone is unlocked, five seconds are waited, nothing typed,
# and then it is looked at from outside (run-as) and from inside the app.
#
# "Inside the check" is seen, not assumed: the app says when the PIN went in
# and every answer of the hardware key; Android's keystore says in logcat when
# it counts the phone as locked ("on_device_locked") and when it refuses a key
# for that; both by the emulator's clock. All times are in ms from the PIN.
# Where in the check the button is pressed is worked out from the lengths seen
# in the tries before.
#
# KEYCODE_POWER, not KEYCODE_SLEEP: it is the button a person presses, and
# whether that one locks at once is a setting of its own.
#
# What the script changes on the emulator it notes first, and puts back at the
# end, also after Ctrl-C: the screen lock (the PIN 2580 is set, and taken off
# after each case, which is checked), the time from "screen off" to "locked",
# the time until the screen goes off, the screen (off again if it was), the
# property debug.pinpower. The app is installed for this and removed again.
#
# Usage: tool/pin_power_test.sh <emulator-id> build|duress|stopcode|wrong|own|fifth ...
#        tool/pin_power_test.sh <emulator-id>          builds, and runs all five
# Everything each try has said is kept in build/tmp/pin_power.
set -u # not pipefail: "lines | grep -q" then fails when grep is done before the rest

DEVICE="${1:?emulator id}"; shift
[ $# -gt 0 ] || set -- build duress stopcode wrong own fifth
BUILD=""; [ "$1" != build ] || { BUILD=yes; shift; }
for KIND in "$@"; do
  case "$KIND" in duress|stopcode|wrong|own|fifth) ;; *) echo "no such case: $KIND"; exit 1 ;; esac
done
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
ACT="$PKG/com.videotrimmer.local.MainActivity"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
OUT="build/tmp/pin_power"; mkdir -p "$OUT"
LOCK=2580 WANT=3
case "$DEVICE" in emulator-*) ;; *) echo "only for an emulator (it sets a screen lock)"; exit 1 ;; esac

if [ -n "$BUILD" ]; then
  flutter build apk --debug --target-platform android-x64 -t integration_test/pin_power_device_test.dart > "$OUT/build.log" 2>&1 ||
    { tail -n 20 "$OUT/build.log"; exit 1; }
  echo "built"
  [ $# -gt 0 ] || exit 0
fi

# (Without the variable, Git Bash turns the emulator's paths into Windows ones.)
sh() { MSYS_NO_PATHCONV=1 timeout --foreground 90 "$ADB" -s "$DEVICE" shell "$@" | tr -d '\r'; }
prop() { sh setprop debug.pinpower "'$1'"; }
[ "$(sh echo here)" = here ] || { echo "no answer from $DEVICE"; exit 1; }
[ "$(sh getprop ro.build.version.sdk)" = 36 ] || { echo "for Android 16 (API 36), this is API $(sh getprop ro.build.version.sdk)"; exit 1; }

source tool/phone_guard.sh
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1

# ─── The phone's lock ────────────────────────────────────────────────
# Asked without the old PIN, Android says yes only where there is none.
no_lock() { sh "locksettings verify 2>&1" | grep -q "verified successfully"; }
phone_locked() { sh dumpsys trust | grep -q "deviceLocked=1"; }
no_lock || { echo "STOP: $DEVICE has a screen lock already, or does not say. Nothing was changed."; exit 1; }

LOCK_SET=""
lock_on() {
  LOCK_SET=yes # first: also undone if this is cut off half-way
  sh "locksettings set-pin $LOCK 2>&1" | grep -q "Pin set to" && ! no_lock
}
lock_off() {
  [ -n "$LOCK_SET" ] || return 0
  sh "locksettings clear --old $LOCK 2>&1" >/dev/null
  # Said by itself before, and possible only without a lock.
  if [ "$WAS_DISABLED" = true ]; then sh "locksettings set-disabled true 2>&1" >/dev/null; fi
  if no_lock; then LOCK_SET=""; sh input keyevent KEYCODE_WAKEUP; sh wm dismiss-keyguard >/dev/null 2>&1; return 0; fi
  echo "!!!!!!!! THE SCREEN LOCK IS STILL SET on $DEVICE. Its PIN is $LOCK. Take it off with:"
  echo "!!!!!!!!   adb -s $DEVICE shell locksettings clear --old $LOCK"
  return 1
}
unlock() { # the screen on, and the phone unlocked by its PIN if it is locked
  local i
  for i in 1 2 3; do # five wrong ones in a row would make Android wait
    sh input keyevent KEYCODE_WAKEUP; sleep 0.7
    sh wm dismiss-keyguard >/dev/null 2>&1
    phone_locked || return 0
    sleep 1
    sh input keyevent 67 67 67 67 67 67 # what an earlier round may have left there
    sh input text "$LOCK"; sh input keyevent KEYCODE_ENTER
    for _ in 1 2 3 4 5 6 7 8 9 10; do phone_locked || return 0; sleep 0.5; done
  done
  bad "the phone could not be unlocked"; return 1
}

# ─── As it was, and back to that ─────────────────────────────────────
WAS_DISABLED="$(sh locksettings get-disabled)"
WAS_OLD_DISABLED="$(sh settings get secure lockscreen.disabled)" # only compared
WAS_LOCK_AFTER="$(sh settings get secure lock_screen_lock_after_timeout)"
WAS_TIMEOUT="$(sh settings get system screen_off_timeout)"
WAS_AWAKE="$(sh dumpsys power | grep -m 1 -oE "mWakefulness=[A-Za-z]+")"
WAS_PROP="$(sh getprop debug.pinpower)"
INSTALLED=""

put_back() { # put_back <table> <name> <value>
  case "$3" in ''|null) sh settings delete "$1" "$2" >/dev/null 2>&1 ;; *) sh settings put "$1" "$2" "$3" ;; esac
}
as_it_was() {
  local code=$?
  trap - EXIT; trap '' INT TERM
  lock_off || code=1
  if [ -n "$INSTALLED" ]; then "$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1; fi
  prop "$WAS_PROP"
  put_back secure lock_screen_lock_after_timeout "$WAS_LOCK_AFTER"
  put_back system screen_off_timeout "$WAS_TIMEOUT"
  case "$WAS_AWAKE" in *Asleep|*Dozing) sh input keyevent KEYCODE_SLEEP ;; esac
  local now="$(sh locksettings get-disabled) $(sh settings get secure lockscreen.disabled) $(sh settings get secure lock_screen_lock_after_timeout)"
  if [ "$now" = "$WAS_DISABLED $WAS_OLD_DISABLED $WAS_LOCK_AFTER" ] && no_lock; then echo "the emulator has no screen lock, as before"
  else echo "!!!!!!!! NOT AS BEFORE on $DEVICE: lock screen disabled, the old setting for it, locked after: $now; before: $WAS_DISABLED $WAS_OLD_DISABLED $WAS_LOCK_AFTER"; code=1; fi
  exit "$code"
}
trap as_it_was EXIT
trap 'exit 130' INT TERM

# ─── The app's lines ─────────────────────────────────────────────────
SINCE=0.000 PID="" BAD="" FAILED=""
bad() { BAD="$BAD
        - $1"; echo "      FAIL: $1"; }
log() { "$ADB" -s "$DEVICE" logcat -d -b main,system -v epoch -t "$SINCE" -s "$@" 2>/dev/null | tr -d '\r'; }
app() { log flutter:I | sed -n 's/^.*\[pinpower\] //p'; } # "<process> <ms> …"
heard() { # heard <pattern> <seconds>: true once there is such a line since the start
  local end=$(($(date +%s) + $2))
  until app | grep -qE "$1"; do [ "$(date +%s)" -lt "$end" ] || return 1; sleep 0.2; done
}
alive() { [ -n "$(sh ls -d "/proc/$PID" 2>/dev/null)" ]; }
checked() { # the check has an outcome that is seen, or its process is gone
  app | awk '$3 == "typed" { t = 1 } t && $3 == "state" && $4 != "authenticating" { f = 1 } END { exit !f }' || ! alive
}

# From outside, as somebody who copies the app's folder sees it.
erasing() { # the last step an unfinished erase has done (Eraser.Step), or "no"
  local step; step="$(sh run-as "$PKG" cat no_backup/tc 2>/dev/null)"; echo "${step:-no}"
}
outside() { # the salt at the start of the vault's file is the same for as long as the vault lives
  local queue=gone
  [ -z "$(sh run-as "$PKG" ls -d no_backup/rc 2>/dev/null)" ] || queue=there
  echo "vault's file $(sh run-as "$PKG" stat -c %s files/thumbnails.cache 2>/dev/null) bytes, salt $(sh "run-as $PKG head -c 32 files/thumbnails.cache | sha256sum" | cut -c1-8), unfinished erase: $(erasing), queue's folder: $queue"
}

# ─── One try ─────────────────────────────────────────────────────────
start() { # start setup|again: the app afresh, at its cover
  sh am force-stop "$PKG"
  if [ "$1" = setup ]; then sh pm clear "$PKG" >/dev/null; grant_media "$ADB" "$DEVICE" "$PKG"; fi
  prop "$1"; SINCE="$(sh date +%s).000"
  sh am start -n "$ACT" >/dev/null 2>&1
  heard " (ready$|FAIL)" 180
  PID="$(app | awk '$3 == "ready" { p = $1 } END { print p }')"
  [ -n "$PID" ] && ! app | grep -q " FAIL" || { bad "the app is not ready: $(app | tail -n 1)"; return 1; }
}
# On the emulator, by its own clock, so that adb's time does not count: waits
# until <ms since 1970>, presses, and watches until the phone is locked and
# the process gone (or about 40 s). Its shell counts in 32 bits: so the last
# nine digits, with a 1 before them.
press() { # press <time> <yes: the phone is going to lock>
  sh "
    at=1$(printf '%s' "$1" | tail -c 9); now=\$(date +%s%3N); now=1\${now#????}; d=\$((at - now))
    if [ \$d -gt 0 ]; then sleep \$((d / 1000)).\$(printf %03d \$((d % 1000))); else log -t pinpower 'too late by' \$((-d)); fi
    log -t pinpower 'power pressed'; input keyevent KEYCODE_POWER; log -t pinpower 'power sent'
    locked=; gone=; i=0; [ '$2' = yes ] || locked=never
    while [ \$i -lt 200 ]; do
      if [ -z \"\$locked\" ] && dumpsys trust | grep -q deviceLocked=1; then locked=yes; log -t pinpower 'phone locked'; fi
      if [ -z \"\$gone\" ] && [ ! -d /proc/$PID ]; then gone=yes; log -t pinpower 'process gone'; fi
      [ -n \"\$locked\" ] && [ -n \"\$gone\" ] && break
      i=\$((i + 1)); sleep 0.1
    done"
}

# What a try has said, put in order; and all tries of a case.
judge() {
  python - "$@" <<'PY' | tr -d '\r'
import re, sys
sys.stdout.reconfigure(encoding='utf-8')

def summary(rows, kind):
    rows = [r.rstrip('\n').split('\t') for r in open(rows, encoding='utf-8')]
    named = lambda name: [r for r in rows if r[0] == name]
    span = lambda ns: '?' if not ns else '%d to %d ms' % (min(ns), max(ns))
    did = {'now': 'done', 'later': 'done, but only later', 'no': 'NOT DONE', 'half': 'BEGUN, NOT DONE', '?': 'not known'}
    tries, hits = named('try'), [r for r in named('try') if r[1] == 'hit']
    out = 'RESULT %s: %d tries hit, work done in %d' % (kind, len(hits), sum(r[2] in ('now', 'later') for r in hits))
    later = sum(r[2] == 'later' for r in hits)
    odd = sum(r[2] in ('half', '?') for r in hits)
    if later: out += ' (%d of them only later, by itself)' % later
    if odd: out += ', begun or not known in %d' % odd
    out += ', the key refused in %d, the process ended in %d' % (sum(r[3] == 'yes' for r in hits), sum(r[4] == 'yes' for r in hits))
    missed = [r[1] for r in tries if r[1] != 'hit']
    if missed: out += '; missed: ' + ', '.join(missed)
    ok = kind == 'fifth' or len(hits) >= 3
    for name, what in (('free', 'power button without a screen lock'), ('calm', 'screen lock without the button')):
        if kind == 'fifth' and name == 'calm': continue
        c = named(name)
        good = [r for r in c if r[2] == 'now' and (name == 'calm' or r[1] == 'hit')]
        ok = ok and bool(good)
        out += '; %s: %s' % (what, did[c[-1][2]] if c else 'not run')
        if c and not good and c[-1][2] == 'now': out += ', but not left during the check'
    out += '; a check: ' + span([int(r[5]) for r in rows if r[5] != '-'])
    out += '; from the button to locked: ' + span([int(r[6]) for r in tries if r[6] != '-'])
    print(out)
    if not ok: print('       So this case says nothing yet: a control is missing or not done, or there were fewer than 3 hits.')
    sys.exit(0 if ok else 1)

if sys.argv[1] == 'summary': summary(*sys.argv[2:])

log, rows, kind, name, n, lock, power = sys.argv[1:]
events = []
for line in open(log, encoding='utf-8', errors='replace'):
    m = re.match(r'\s*(\d+)\.(\d{3})\s+\d+\s+\d+\s+[A-Z]\s+(\S+?)\s*:\s(.*)', line)
    if not m: continue
    at, tag, text = int(m[1] + m[2]), m[3], m[4].rstrip()
    if tag == 'flutter' and '[pinpower] ' in text:
        p, t, rest = (text.split('[pinpower] ', 1)[1] + '  ').split(' ', 2)
        if t.isdigit(): events.append((int(t), p, rest.strip()))
    elif tag == 'pinpower': events.append((at, 'script', text))
    elif tag == 'keystore2': events.append((at, 'keystore', text))
typed = [e for e in events if e[2].startswith('typed ')]
if not typed:
    print('      no PIN was typed'); print('@ ? ? - - ?'); sys.exit()
t0, pid, _ = typed[-1]
rel = lambda t: '-' if t is None else str(t - t0)
def first(who, pattern, since):
    return next((t for t, w, s in events if w == who and t >= since and re.search(pattern, s)), None)
mine = [(t, s) for t, w, s in events if w == pid and t >= t0]

# The check: from the PIN to the hardware key's last answer before the PIN's
# work. ("oldkey", from before 3.4, works on a locked phone too: not counted.)
work_at = next((i for i, (t, s) in enumerate(mine) if s.startswith(('ask erase', 'ask stopcode', 'ask count')) or s == 'opened'), len(mine))
said, asked, end, refused = [], {}, None, False
for t, s in mine[:work_at]:
    m = re.match(r'(ask|got) ((?:old)?key(?: \d+)?) ?(.*)', s)
    if not m: continue
    if m[1] == 'ask': asked[m[2]] = t
    else:
        if m[2].startswith('key'):
            end = t
            refused = refused or m[3].startswith('FAILED')
        said.append('%s from %s to %s %s' % (m[2], rel(asked.pop(m[2], None)), rel(t), m[3]))
said += ['%s from %s, NO ANSWER' % (k, rel(t)) for k, t in asked.items()]
print('      the hardware key ("key", rounds): ' + ('; '.join(said) or 'not asked'))

pressed = first('script', 'power pressed', 0)
moment = locked = None
if power == 'yes' and pressed is not None:
    locked, seen = first('keystore', r'on_device_locked\(', pressed), first('script', 'phone locked', pressed)
    paused = first(pid, r'^app paused', pressed)
    moment = (seen if locked is None else locked) if lock == 'yes' else paused
    print('      power pressed at %s, sent at %s; app left at %s; phone locked at %s (keystore), seen at %s (trust); key first refused for it at %s; process gone, seen at %s' % (
        rel(pressed), rel(first('script', 'power sent', pressed)), rel(paused), rel(locked), rel(seen),
        rel(first('keystore', r'DEVICE_LOCKED|device is locked', t0)), rel(first('script', 'process gone', pressed))))
    if lock == 'yes' and locked is None: print("      (no line of the keystore's own: the time by trust is the latest it can have been)")
    if lock == 'yes' and moment is not None and moment - pressed > 3000: print('      (that is slow: does the power button lock at once here?)')
    for t, w, s in events:
        if w == 'script' and s.startswith('too late'): print('      (the script was %s ms)' % s)
if power == 'no': verdict = 'calm'
elif moment is None: verdict = 'unseen'
elif moment < t0: verdict = 'early'
elif end is None or moment <= end: verdict = 'hit'
else: verdict = 'late'

after = [s for t, s in mine[work_at:]]
print('      what the app said then: ' + ('; '.join('%s %s' % (rel(t), s) for t, s in mine if not s.startswith(('typed', 'look', 'ask key', 'got key', 'ask oldkey', 'got oldkey')))[:600] or 'nothing'))
look = next((s for t, w, s in reversed(events) if s.startswith('look %s ' % n)), None)
print('      the look afterwards: ' + (look or 'NONE'))
field = lambda k: (re.search(r'\b%s=(\S+)' % k, look or '') or [None, '?'])[1]
recognised = bool(said) and not asked and not refused and not any(s.startswith(('ask stopcode', 'ask count', 'ask erase')) for s in after)
now, done = {
    'duress': ('ask erase' in after, field('state') == 'cleared'),
    'stopcode': ('got stopcode true' in after, field('queue') == 'gone'),
    'wrong': ('got count 1 ok' in after, field('wrong') not in ('0', '-', '?')),
    # It runs for 30 s; the look comes about 12 s after its start.
    'fifth': ('got count 5 ok' in after, field('lockout') not in ('-', '?')),
    # Left meanwhile, a vault is not to stay open: known by its PIN is all there is.
    'own': ('opened' in after or recognised, 'opened' in after or recognised),
}[kind]
work = '?' if look is None and kind != 'own' else 'now' if now and done else 'later' if done else 'half' if now else 'no'
where = {'hit': 'inside the check (it ended at %s)' % rel(end), 'early': 'before the PIN went in', 'late': 'after the check (it ended at %s)' % rel(end),
         'unseen': 'NOT SEEN', 'calm': ''}[verdict]
if power == 'yes': print('      %s: %s' % ('the phone locked' if lock == 'yes' else 'the app was left', where))
print('      the work of the PIN: ' + {'now': 'done', 'later': 'done LATER, BY ITSELF', 'no': 'NOT DONE', 'half': 'BEGUN, NOT DONE', '?': 'not known'}[work])
length = '-' if end is None or refused else str(end - t0)
lag = '-' if moment is None or pressed is None else str(moment - pressed)
ended = 'yes' if first('script', 'process gone', 0) is not None else 'no'
with open(rows, 'a', encoding='utf-8') as f:
    f.write('\t'.join([name, verdict, work, 'yes' if refused else 'no', ended, length, lag]) + '\n')
print('@', verdict, work, length, lag, field('state') + ':' + field('queue'))
PY
}

N=0 LEN=1500 LAG=500 NEED=setup VERDICT="" WORK=""
try() { # try <free|calm|try> <screen lock set: yes|no> <power: yes|no> [<per cent of the check>]
  local name="$1" lock="$2" power="$3" delay=0 at said state l g f
  N=$((N + 1)); VERDICT="?"; WORK="?"
  if [ "$power" = yes ]; then
    delay=$((LEN * $4 / 100 - LAG)); [ "$delay" -ge -7500 ] || delay=-7500
    echo "   $N, $name: power $delay ms after the PIN, for $4 % of a check of $LEN ms"
  else echo "   $N, $name: no power button"; fi
  unlock || return 1
  start "$NEED" || return 1
  NEED=setup # until the look says otherwise
  ! phone_locked || { bad "the phone is locked before the PIN"; return 1; }
  echo "      before: $(outside)"
  prop "type:$KIND:$N"
  heard " (soon|FAIL)" 90
  at="$(app | awk '$3 == "soon" { t = $4 } END { print t }')"
  [ -n "$at" ] || { bad "the PIN could not be typed: $(app | tail -n 1)"; return 1; }
  if [ "$power" = yes ]; then press $((at + delay)) "$lock"; else sleep 2; fi
  # Ten seconds for a check that is cut short, ten for an erase, at the most.
  for _ in $(seq 1 60); do checked && break; sleep 0.5; done
  checked || echo "      (no outcome of the check half a minute later)"
  if [ "$power" = yes ]; then unlock || return 1; fi
  sleep 5 # for anything that is done by itself, without a new PIN
  echo "      the process: $(alive && echo "still runs" || echo ended); now: $(sh pidof "$PKG")"
  echo "      after:  $(outside)"
  # Opened, as the owner would; an erase that was cut off is finished by that.
  sh am start -n "$ACT" >/dev/null 2>&1; sleep 1
  for _ in $(seq 1 120); do [ "$(erasing)" = no ] && break; sleep 0.5; done
  prop "look:$N"
  heard " look $N " 90 || bad "no look from inside: $(app | tail -n 1)"
  f="$OUT/$KIND-$N-$name"
  log flutter:I keystore2:V pinpower:V > "$f.txt"
  "$ADB" -s "$DEVICE" logcat -d -v epoch -t "$SINCE" > "$f.logcat.txt" 2>/dev/null
  grep -qE "EXCEPTION CAUGHT|Unhandled Exception|AndroidRuntime.*Process: $PKG,|ANR in $PKG" "$f.logcat.txt" && bad "an exception in the log ($f.logcat.txt)"
  said="$(judge "$f.txt" "$ROWS" "$KIND" "$name" "$N" "$lock" "$power")"
  printf '%s\n' "$said" | grep -v "^@"
  read -r VERDICT WORK l g state <<< "$(printf '%s\n' "$said" | sed -n 's/^@ //p')"
  [ -n "$state" ] || { bad "this try could not be read ($f.txt)"; return 1; }
  # The next one is aimed by these.
  case "$l" in ''|-) ;; *) LEN="$l" ;; esac
  if [ "$name" != calm ]; then case "$g" in ''|-) ;; *) LAG="$g" ;; esac; fi
  case "$KIND:$state" in *:cleared:*|*:\?*|stopcode:*:gone|fifth:*) ;; *:setUp:*) NEED=again ;; esac
}

# ─── The cases ───────────────────────────────────────────────────────
# After the guard: nothing here is anybody's.
"$ADB" -s "$DEVICE" uninstall "$PKG" >/dev/null 2>&1
INSTALLED=yes
"$ADB" -s "$DEVICE" install -r build/app/outputs/flutter-apk/app-debug.apk >/dev/null || { echo "install failed"; exit 1; }
grant_media "$ADB" "$DEVICE" "$PKG"
sh settings put system screen_off_timeout 1800000
# Only counts if the power button is not set to lock at once, which the shell
# can neither read nor set; then this makes it so.
sh settings put secure lock_screen_lock_after_timeout 0

for KIND in "$@"; do
  echo "== $KIND, $(date '+%F %T'), Android $(sh getprop ro.build.version.release)"
  BAD="" HITS=0 N=0 LEN=1500 LAG=300 NEED=setup ROWS="$OUT/$KIND.tsv"; : > "$ROWS"
  for part in 50 30 70; do
    try free no yes "$part" || break
    [ "$VERDICT" != hit ] || break
  done
  # Set only now, and a new vault made after it: its key is one made on a
  # phone with a screen lock, as a real one is.
  NEED=setup LAG=500
  if [ "$KIND" = fifth ]; then : # that was all
  elif ! lock_on; then bad "no screen lock could be set"
  elif try calm yes no; then
    for part in 50 25 75 40 90 60 15 50; do
      [ "$HITS" -lt "$WANT" ] || break
      try try yes yes "$part" || break
      [ "$VERDICT" != hit ] || HITS=$((HITS + 1))
    done
  fi
  sh am force-stop "$PKG"
  lock_off; OFF=$?
  judge summary "$ROWS" "$KIND" | tee "$OUT/$KIND.result"
  [ "$OFF" = 0 ] || exit 1
  grep -q "says nothing yet" "$OUT/$KIND.result" && bad "not enough to go by"
  [ -z "$BAD" ] || { echo "   NOT COMPLETE: $KIND$BAD"; FAILED="$FAILED $KIND"; }
done

echo
for KIND in "$@"; do head -n 1 "$OUT/$KIND.result"; done
[ -z "$FAILED" ] || { echo "NOT COMPLETE:$FAILED"; exit 1; }
echo "all cases have a result (whether it is the right one, a person decides)"
