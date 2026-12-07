#!/usr/bin/env bash
# The features together, on one vault (integration_test/together_device_test.dart):
# the cover's doors, storage shells, backup, sealed mode with a reader on
# this PC, two shells lost, the duress PIN.
#
#   1. on the PC: a sync server (its own port, data in build/tmp) and the
#      reader's key file; only the public key goes to the phone;
#   2. a debug build (it makes the shell apps), the shells installed;
#   3. the test runs; when it asks, two shells are uninstalled, and the
#      shells' bytes are noted just before the duress PIN;
#   4. after it: every shell left kept its size and its bytes changed; the
#      reader joins the backup and restores every file, byte for byte.
# Emulator or a test phone only: `flutter test` reinstalls the app, which
# erases its data (tool/phone_guard.sh refuses if a vault is there).
#
# Usage: tool/together_test.sh [device-id]   (default emulator-5554)
#        SKIP_BUILD=1 tool/together_test.sh …   (shell APKs already built)
set -uo pipefail
export MSYS_NO_PATHCONV=1

DEVICE="${1:-emulator-5554}"
ADB="${ADB:-adb}"
PKG="${PKG:-com.videotrimmer.local}"
PORT="${PORT:-8095}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$ROOT/build/tmp"
WORK="$(mktemp -d "$ROOT/build/tmp/together.XXXXXX")" # build/ is not committed
WORK_W="$(cygpath -m "$WORK" 2>/dev/null || echo "$WORK")"
LOG="$WORK/phone.log"
URL="http://127.0.0.1:$PORT"
SUFFIXES=(fx codecs filters fonts stickers transitions music titles overlays presets)
export UNDERTOW_READER_PASSPHRASE="test passphrase, not secret"

source "$ROOT/tool/phone_guard.sh"
phone_guard "$ADB" "$DEVICE" "$PKG" || exit 1

A() { "$ADB" -s "$DEVICE" "$@"; }
win() { cygpath -w "$1" 2>/dev/null || echo "$1"; }
shell_hash() { A shell run-as "$PKG.${SUFFIXES[$1]}" sha256sum files/store.bin 2>/dev/null | tr -d '\r' | cut -d' ' -f1; }
shell_size() { A shell run-as "$PKG.${SUFFIXES[$1]}" stat -c %s files/store.bin 2>/dev/null | tr -d '\r'; }

cleanup() {
  [ -n "${GRANTER:-}" ] && kill "$GRANTER" 2>/dev/null
  [ -n "${SERVER_PID:-}" ] && kill "$SERVER_PID" 2>/dev/null
  if command -v powershell >/dev/null 2>&1; then
    powershell -NoProfile -Command "Get-CimInstance Win32_Process -Filter \"Name='python.exe'\" | Where-Object { \$_.CommandLine -match 'uvicorn' -and \$_.CommandLine -match '--port $PORT' } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force }" >/dev/null 2>&1 || true
  fi
  for s in "${SUFFIXES[@]}"; do A uninstall "$PKG.$s" >/dev/null 2>&1; done
  A uninstall "$PKG" >/dev/null 2>&1
  A reverse --remove "tcp:$PORT" >/dev/null 2>&1 || true
  sleep 1
  [ "${KEEP_WORK:-0}" = 1 ] && echo "work folder kept: $WORK" || rm -rf "$WORK"
}
trap cleanup EXIT
fail() { echo "RESULT: FAILED: $*"; exit 1; }

# 1. Server and reader.
( cd "$ROOT/server" && \
  SYNC_DB_URL="sqlite:///$WORK_W/sync.db" SYNC_BLOB_DIR="$WORK_W/blobs" SYNC_STAGING_DIR="$WORK_W/staging" \
  exec python -m uvicorn app.main:create_app --factory --port "$PORT" --log-level warning ) 2>/dev/null &
SERVER_PID=$!
for _ in $(seq 1 60); do curl -sf "$URL/health" >/dev/null && break; sleep 0.5; done
curl -sf "$URL/health" >/dev/null || fail "the server did not start"
A reverse "tcp:$PORT" "tcp:$PORT" >/dev/null || fail "adb reverse"
cd "$ROOT/packages/sync_core"
READER="dart run bin/reader.dart"
$READER init --key "$WORK_W/reader.key" > "$WORK/rinit.txt" || fail "reader init"
$READER fingerprint --key "$WORK_W/reader.key" > "$WORK/fp.txt"
FP="$(grep -oE 'fingerprint: +[0-9a-f-]+' "$WORK/fp.txt" | awk '{print $2}')"
PUB="$(grep -oE 'public key: +[0-9a-f]{64}' "$WORK/fp.txt" | awk '{print $3}')"
echo "pc:    reader key $FP"
cd "$ROOT"

# 2. A fresh app, and the shells.
for s in "${SUFFIXES[@]}"; do A uninstall "$PKG.$s" >/dev/null 2>&1; done
A uninstall "$PKG" >/dev/null 2>&1
if [ "${SKIP_BUILD:-0}" != "1" ]; then
  flutter build apk --debug >"$WORK/build.log" 2>&1 || { tail -20 "$WORK/build.log"; fail "build"; }
fi
for i in 0 1 2 3 4 5 6 7 8; do
  A install -r "$(win "$ROOT/build/app/generated/shellAssets/debug/shells/s$i.apk")" >/dev/null || fail "install shell $i"
done
echo "pc:    shells 0-8 installed"
(
  for _ in $(seq 1 1200); do
    if A shell pm list packages 2>/dev/null | tr -d '\r' | grep -qx "package:$PKG"; then
      for p in RECORD_AUDIO CAMERA ACCESS_FINE_LOCATION ACCESS_COARSE_LOCATION READ_MEDIA_IMAGES READ_MEDIA_VIDEO READ_EXTERNAL_STORAGE; do
        A shell pm grant "$PKG" "android.permission.$p" >/dev/null 2>&1 || true
      done
      exit 0
    fi
    sleep 0.3
  done
) &
GRANTER=$!

# 3. The test, answered while it runs.
flutter test integration_test/together_device_test.dart -d "$DEVICE" \
  --dart-define=SECURE_WINDOW=false --dart-define=END_PROCESS_ON_LOCK=false \
  --dart-define=SYNC_SERVER="$URL" --dart-define=READER_PUB="$PUB" > "$LOG" 2>&1 &
TEST_PID=$!
LOST=""
declare -A H S
SNAPPED=0
while kill -0 "$TEST_PID" 2>/dev/null; do
  if [ -z "$LOST" ] && grep -q "^\[together\] lose shells" "$LOG"; then
    LOST="$(grep -oE '^\[together\] lose shells [0-9 ]+' "$LOG" | head -1 | sed 's/.*shells //')"
    for i in $LOST; do A uninstall "$PKG.${SUFFIXES[$i]}" >/dev/null && echo "pc:    uninstalled shell $i"; done
    A shell run-as "$PKG" touch files/together_lost
  fi
  if [ "$SNAPPED" = 0 ] && grep -q "^\[together\] snapshot" "$LOG"; then
    for i in 0 1 2 3 4 5 6 7 8; do
      h="$(shell_hash "$i")"
      [ -n "$h" ] && { H[$i]="$h"; S[$i]="$(shell_size "$i")"; }
    done
    echo "pc:    shells with a store before the duress PIN: ${!H[*]}"
    SNAPPED=1
    A shell run-as "$PKG" touch files/together_snapshot
  fi
  sleep 1
done
wait "$TEST_PID"
grep -E "^\[together\] (shells|pieces|offered|released|lost|done)|All tests passed|Some tests failed|\[E\]" "$LOG" | sed 's/^/phone: /'
if ! grep -q "All tests passed" "$LOG"; then
  grep -E "Expected|Actual|Exception|Error|reason|Timed out" "$LOG" | head -20
  fail "phone side (KEEP_WORK=1 keeps $LOG)"
fi
grep -q "^\[together\] offered fingerprint $FP" "$LOG" || fail "the phone was offered another key than $FP"

# 4a. The shells after the duress PIN.
[ "${#H[@]}" -gt 0 ] || fail "no shell had a store before the duress PIN"
for i in "${!H[@]}"; do
  [ "$(shell_size "$i")" = "${S[$i]}" ] || fail "shell $i size changed: $(shell_size "$i"), was ${S[$i]}"
  [ "$(shell_hash "$i")" != "${H[$i]}" ] || fail "shell $i was not overwritten by the duress PIN"
done
echo "pc:    after the duress PIN every shell left kept its size and was overwritten (${!H[*]})"

# 4b. The reader restores everything.
SECRET="$(grep -oE '^\[together\] secret=[0-9a-f]+' "$LOG" | cut -d= -f2)"
printf '%s\n' "$SECRET" > "$WORK/code.txt"
cd "$ROOT/packages/sync_core"
$READER join --key "$WORK_W/reader.key" --server "$URL" --code-file "$WORK_W/code.txt" >/dev/null || fail "reader join"
$READER get --key "$WORK_W/reader.key" "$WORK_W/restored" > "$WORK/get.txt" 2>&1 || { tail -5 "$WORK/get.txt"; fail "reader get"; }
BAD=0
while read -r _ _ rest; do
  HASH="${rest##* }"
  NAME="${rest% *}"
  if [ ! -f "$WORK/restored/$NAME" ]; then echo "MISSING   $NAME"; BAD=1; continue; fi
  if [ "$(sha256sum "$WORK/restored/$NAME" | cut -d' ' -f1)" = "$HASH" ]; then echo "IDENTICAL $NAME"; else echo "DIFFERENT $NAME"; BAD=1; fi
done < <(grep -E '^\[together\] sha256 ' "$LOG" | tr -d '\r')
[ "$BAD" = 0 ] || fail "the reader did not restore everything identically"
echo "RESULT: together OK: doors, shells, sealed backup, two shells lost, duress; reader restored everything"
