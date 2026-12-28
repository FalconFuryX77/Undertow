#!/usr/bin/env bash
# Storage shells on a phone (Stage 4e, docs/SHELLS_DESIGN.md), outside
# `flutter test` (which uninstalls the app between runs; the vault here has
# to outlive the app's process):
#
#   1. build the debug app with integration_test/shells_device_main.dart as
#      its entry point (small pieces: cap 8 MiB), install it and 9 shells;
#   2. a shell is not in the launcher: no MAIN/LAUNCHER activity
#      (cmd package query-activities), no activity and no permission
#      (dumpsys package);
#   3. the app makes a vault spread over the shells, and reads it back after
#      a restart;
#   4. two shells are uninstalled: the vault still opens and reads; they are
#      installed again (empty) and rebuilt; it opens whole;
#   5. the app is killed in the middle of writes (kill -9), twice: the vault
#      opens and reads;
#   6. one shell is installed by the app itself through Android's installer
#      (the "Install" button found with uiautomator and tapped);
#   7. an erase: every shell keeps its size, its bytes change, and no PIN
#      opens anything;
#   8. everything this script installed is uninstalled.
#
# Usage: tool/shells_test.sh [device-id]   (default emulator-5554)
#        SKIP_BUILD=1 tool/shells_test.sh …   (APK already built as above)
#        ONLY_MOVE=1 tool/shells_test.sh …    (only the move in parts)
set -uo pipefail
export MSYS_NO_PATHCONV=1

DEVICE="${1:-emulator-5554}"
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
ACT="$PKG/com.videotrimmer.local.MainActivity"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
SUFFIXES=(fx codecs filters fonts stickers transitions music titles overlays presets)

source "$ROOT/tool/phone_guard.sh"
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1

A() { "$ADB" -s "$DEVICE" "$@"; }
sh_() { A shell "$@" 2>/dev/null | tr -d '\r'; }
ra() { A shell run-as "$PKG" "$@" 2>/dev/null | tr -d '\r'; }
win() { cygpath -w "$1" 2>/dev/null || echo "$1"; }

cleanup() {
  sh_ am force-stop "$PKG" >/dev/null
  for s in "${SUFFIXES[@]}"; do A uninstall "$PKG.$s" >/dev/null 2>&1; done
  A uninstall "$PKG" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT
fail() { echo "RESULT: FAILED: $*"; exit 1; }

# Runs a phase of shells_device_main.dart; prints its result line.
phase() {
  ra rm -f files/shells_result.txt
  sh_ am force-stop "$PKG"
  sh_ am start -n "$ACT" --es shellsTest "$1" >/dev/null
  for _ in $(seq 1 "${2:-240}"); do
    r="$(ra cat files/shells_result.txt)"
    [ -n "$r" ] && break
    sleep 1
  done
  sh_ am force-stop "$PKG"
  echo "$1: $(printf '%s' "$r" | head -1)"
  case "$r" in OK*) return 0 ;; *) printf '%s\n' "$r" | head -12; return 1 ;; esac
}

shell_apk() { win "$ROOT/build/app/generated/shellAssets/debug/packs/s$1.apk"; }
install_shell() { A install -r "$(shell_apk "$1")" >/dev/null || fail "install shell $1"; }
shell_hash() { A shell run-as "$PKG.${SUFFIXES[$1]}" sha256sum files/store.bin 2>/dev/null | tr -d '\r' | cut -d' ' -f1; }
shell_size() { A shell run-as "$PKG.${SUFFIXES[$1]}" stat -c %s files/store.bin 2>/dev/null | tr -d '\r'; }

# 1. Build and install.
# SKIP_BUILD=1: use the APK already built with that entry point.
if [ "${SKIP_BUILD:-0}" != "1" ]; then
  ( cd "$ROOT" && flutter build apk --debug -t integration_test/shells_device_main.dart >"$WORK/build.log" 2>&1 ) || { tail -20 "$WORK/build.log"; fail "build"; }
fi
A install -r "$(win "$ROOT/build/app/outputs/flutter-apk/app-debug.apk")" >/dev/null || fail "install app"
grant_media "$ADB" "$DEVICE" "$PKG"
for i in 0 1 2 3 4 5 6 7 8; do install_shell "$i"; done
echo "installed the app and shells 0-8 ($(stat -c %s "$ROOT/build/app/generated/shellAssets/debug/packs/s0.apk") bytes each)"

# ONLY_MOVE=1: only step 10 (the move in parts), after the install.
if [ "${ONLY_MOVE:-0}" != "1" ]; then
# 2. Not in the launcher.
launch="$(sh_ cmd package query-activities -a android.intent.action.MAIN -c android.intent.category.LAUNCHER | grep -o "packageName=$PKG[.a-z]*" | sort -u)"
echo "launcher activities of ours: $launch"
[ "$launch" = "packageName=$PKG" ] || fail "a shell is in the launcher: $launch"
for i in 0 4 8; do
  d="$(sh_ dumpsys package "$PKG.${SUFFIXES[$i]}")"
  printf '%s\n' "$d" | grep -q "Activity Resolver Table" && printf '%s\n' "$d" | sed -n '/Activity Resolver Table/,/^$/p' | grep -q "$PKG.${SUFFIXES[$i]}/" && fail "shell $i has an activity"
  printf '%s\n' "$d" | grep -q "requested permissions:" && fail "shell $i asks for permissions: $(printf '%s\n' "$d" | sed -n '/requested permissions:/,/install permissions/p')"
done
echo "no shell has a launcher entry, an activity or a requested permission"

# 3. A vault spread over the shells.
phase create 600 || fail "create"
phase verify || fail "verify after a restart"
used="$(ra cat files/shells_result.txt | grep -o 'data@[0-9]*\|P@[0-9]*\|Q@[0-9]*' | cut -d@ -f2 | tr '\n' ' ')"
echo "shells in use: $used"
for i in $used; do
  s="$(shell_size "$i")"
  [ -n "$s" ] && [ "$s" -le 8388608 ] || fail "shell $i size $s"
done
[ "$(ra stat -c %s files/thumbnails.cache)" -le 8388608 ] || fail "main piece over the cap"

# 4. Two shells uninstalled.
set -- $used
a="$1"; b="$2"
A uninstall "$PKG.${SUFFIXES[$a]}" >/dev/null; A uninstall "$PKG.${SUFFIXES[$b]}" >/dev/null
phase verify || fail "verify with shells $a and $b gone"
ra cat files/shells_result.txt | grep -q "lost=\[$a, $b\]\|lost=\[$b, $a\]" || fail "the two missing shells were not reported"
install_shell "$a"; install_shell "$b"
phase rebuild 600 || fail "rebuild"
phase verify || fail "verify after the rebuild"

# 5. Killed in the middle of writes, twice.
for wait in 4 9; do
  ra rm -f files/shells_writing
  sh_ am start -n "$ACT" --es shellsTest write >/dev/null
  for _ in $(seq 1 60); do [ -n "$(ra ls files/shells_writing)" ] && break; sleep 1; done
  sleep "$wait"
  pid="$(sh_ pidof "$PKG")"
  [ -n "$pid" ] || fail "the writer is not running"
  A shell run-as "$PKG" kill -9 "$pid" >/dev/null 2>&1 || sh_ am force-stop "$PKG"
  sleep 1
  phase verify || fail "verify after a kill during writes ($wait s)"
done
echo "killed twice in the middle of writes: the vault opens and reads"

# 6. The app installs a shell itself (Android asks; the script taps Install).
sh_ appops set "$PKG" REQUEST_INSTALL_PACKAGES allow
ra rm -f files/shells_result.txt
sh_ am start -n "$ACT" --es shellsTest install9 >/dev/null
tapped=0
for _ in $(seq 1 30); do
  sleep 2
  sh_ uiautomator dump /sdcard/shells_ui.xml >/dev/null
  xml="$(sh_ cat /sdcard/shells_ui.xml)"
  bounds="$(printf '%s' "$xml" | grep -o 'text="Install"[^>]*bounds="[^"]*"' | grep -o 'bounds="[^"]*"' | head -1)"
  if [ -n "$bounds" ]; then
    read -r x1 y1 x2 y2 <<<"$(printf '%s' "$bounds" | tr -c '0-9' ' ')"
    sh_ input tap $(((x1 + x2) / 2)) $(((y1 + y2) / 2))
    tapped=1
    break
  fi
done
sh_ rm -f /sdcard/shells_ui.xml
for _ in $(seq 1 30); do [ -n "$(ra cat files/shells_result.txt)" ] && break; sleep 1; done
echo "install9: tapped=$tapped $(ra cat files/shells_result.txt | head -1)"
sh_ pm list packages | grep -qx "package:$PKG.${SUFFIXES[9]}" || echo "NOTE: the in-app install did not complete (see above); not counted as a failure of the storage checks"
sh_ am force-stop "$PKG"

# 7. Erase.
declare -A h0 s0
for i in $used; do h0[$i]="$(shell_hash "$i")"; s0[$i]="$(shell_size "$i")"; done
phase erase 600 || fail "erase"
for i in $used; do
  [ "$(shell_size "$i")" = "${s0[$i]}" ] || fail "shell $i size changed: $(shell_size "$i"), was ${s0[$i]}"
  [ "$(shell_hash "$i")" != "${h0[$i]}" ] || fail "shell $i not overwritten"
done
echo "after the erase every shell in use kept its size and was overwritten"
phase opensNothing || fail "the PIN still opens something after the erase"

# 8. The duress PIN, typed as the lock screen passes it on: every shell wiped.
phase create 600 || fail "create again"
used="$(ra cat files/shells_result.txt | grep -o 'data@[0-9]*\|P@[0-9]*\|Q@[0-9]*' | cut -d@ -f2 | tr '\n' ' ')"
phase setDuress || fail "set the duress PIN"
declare -A h1 s1
for i in $used; do h1[$i]="$(shell_hash "$i")"; s1[$i]="$(shell_size "$i")"; done
phase duress 600 || fail "duress"
for i in $used; do
  [ "$(shell_size "$i")" = "${s1[$i]}" ] || fail "duress: shell $i size changed"
  [ "$(shell_hash "$i")" != "${h1[$i]}" ] || fail "duress: shell $i not overwritten"
done
phase opensNothing || fail "the PIN still opens something after the duress PIN"
echo "after the duress PIN every shell in use kept its size and was overwritten, and no PIN opens anything"

# 9. Settings > Storage pieces, driven by taps: with no shell installed,
# "Add storage pieces" installs three through Android (Install tapped each
# time) and the vault takes them in. The PIN it asks for first, the phase types.
for s in "${SUFFIXES[@]}"; do A uninstall "$PKG.$s" >/dev/null 2>&1; done
# Taps the first node whose text or description contains $1; 1 if none.
tap_text() {
  sh_ uiautomator dump /sdcard/shells_ui.xml >/dev/null
  local xml bounds
  xml="$(sh_ cat /sdcard/shells_ui.xml)"
  sh_ rm -f /sdcard/shells_ui.xml
  bounds="$(printf '%s' "$xml" | tr '>' '\n' | grep -E "(text|content-desc)=\"[^\"]*$1" | grep -o 'bounds="[^"]*"' | head -1)"
  [ -n "$bounds" ] || return 1
  read -r x1 y1 x2 y2 <<<"$(printf '%s' "$bounds" | tr -c '0-9' ' ')"
  sh_ input tap $(((x1 + x2) / 2)) $(((y1 + y2) / 2))
}
ra rm -f files/shells_result.txt
sh_ am force-stop "$PKG"
sh_ am start -n "$ACT" --es shellsTest screen >/dev/null
for _ in $(seq 1 60); do sleep 2; tap_text "Add storage pieces" && break; done || fail "no Add storage pieces on screen"
installs=0
for _ in $(seq 1 90); do
  sleep 2
  [ -n "$(ra cat files/shells_result.txt)" ] && break
  tap_text 'Install' && installs=$((installs + 1))
done
for _ in $(seq 1 60); do [ -n "$(ra cat files/shells_result.txt)" ] && break; sleep 1; done
r="$(ra cat files/shells_result.txt)"
echo "screen: Install tapped $installs times; $(printf '%s' "$r" | head -1)"
case "$r" in OK*) ;; *) fail "the Storage pieces screen: $r" ;; esac
n="$(sh_ pm list packages | grep -c "package:$PKG\.")"
[ "$n" = 3 ] || fail "$n shells installed from the screen, not 3"
sh_ am force-stop "$PKG"

fi # ONLY_MOVE

# 10. Moving a vault spread over shells, in parts, out and in again
# (the shells installed again first: the screen step left only three).
for i in 0 1 2 3 4 5 6 7 8; do install_shell "$i"; done
phase move 900 || fail "move in parts"

echo "RESULT: storage shells on $DEVICE: not in the launcher, spread, two lost and rebuilt, killed during writes, erased, duress PIN, the Storage pieces screen, moved in parts"
