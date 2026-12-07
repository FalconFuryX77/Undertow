#!/usr/bin/env bash
# Sealed mode, phone and PC (docs/SEALED_DESIGN.md):
#   1. on the PC: a sync server (its own port, data in build/tmp) and the
#      reader's key file; only the public key goes to the phone;
#   2. on the phone (integration_test/sealed_device_test.dart): the same
#      sealed bytes as the PC; a vault backs up, sees the reader key in its
#      log, confirms it, starts over sealed, and releases what the backup
#      holds, leaving nothing readable;
#   3. on the PC: the reader joins the new account with its recovery code
#      and restores every file, byte for byte, from the server.
# Emulator or a test phone only: `flutter test` reinstalls the app, which
# erases its data (tool/phone_guard.sh refuses if a vault is there).
#
# Usage: tool/sealed_phone_test.sh [device-id]   (default emulator-5554)
set -uo pipefail

DEVICE="${1:-emulator-5554}"
ADB="${ADB:-adb}"
PORT="${PORT:-8096}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$ROOT/build/tmp"
WORK="$(mktemp -d "$ROOT/build/tmp/sealed_phone.XXXXXX")" # build/ is not committed
WORK_W="$(cygpath -m "$WORK" 2>/dev/null || echo "$WORK")"
LOG="$WORK/phone.log"
URL="http://127.0.0.1:$PORT"
export UNDERTOW_READER_PASSPHRASE="test passphrase, not secret"

source "$ROOT/tool/phone_guard.sh"
phone_guard "$ADB" "$DEVICE" "${PKG:-com.videotrimmer.local}" || exit 1

cleanup() {
  [ -n "${SERVER_PID:-}" ] && kill "$SERVER_PID" 2>/dev/null
  if command -v powershell >/dev/null 2>&1; then
    powershell -NoProfile -Command "Get-CimInstance Win32_Process -Filter \"Name='python.exe'\" | Where-Object { \$_.CommandLine -match 'uvicorn' -and \$_.CommandLine -match '--port $PORT' } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force }" >/dev/null 2>&1 || true
  fi
  "$ADB" -s "$DEVICE" reverse --remove "tcp:$PORT" >/dev/null 2>&1 || true
  sleep 1
  [ "${KEEP_WORK:-0}" = 1 ] && echo "work folder kept: $WORK" || rm -rf "$WORK"
}
trap cleanup EXIT

( cd "$ROOT/server" && \
  SYNC_DB_URL="sqlite:///$WORK_W/sync.db" SYNC_BLOB_DIR="$WORK_W/blobs" SYNC_STAGING_DIR="$WORK_W/staging" \
  exec python -m uvicorn app.main:create_app --factory --port "$PORT" --log-level warning ) 2>/dev/null &
SERVER_PID=$!
for _ in $(seq 1 60); do
  curl -sf "$URL/health" >/dev/null && break
  sleep 0.5
done
curl -sf "$URL/health" >/dev/null || { echo "RESULT: the server did not start"; exit 1; }
"$ADB" -s "$DEVICE" reverse "tcp:$PORT" "tcp:$PORT" >/dev/null || { echo "RESULT: adb reverse failed"; exit 1; }

# 1. The reader's key, on the PC.
cd "$ROOT/packages/sync_core"
READER="dart run bin/reader.dart"
$READER init --key "$WORK_W/reader.key" > "$WORK/rinit.txt" || { echo "RESULT: reader init failed"; exit 1; }
$READER fingerprint --key "$WORK_W/reader.key" > "$WORK/fp.txt"
FP="$(grep -oE 'fingerprint: +[0-9a-f-]+' "$WORK/fp.txt" | awk '{print $2}')"
PUB="$(grep -oE 'public key: +[0-9a-f]{64}' "$WORK/fp.txt" | awk '{print $3}')"
echo "pc:    reader key $FP"

# 2. The phone.
cd "$ROOT"
flutter test integration_test/sealed_device_test.dart -d "$DEVICE" \
  --dart-define=SYNC_SERVER="$URL" --dart-define=READER_PUB="$PUB" > "$LOG" 2>&1
grep -E "^\[sealed\] (offered|released|phone side|account)|All tests passed|Some tests failed|\[E\]" "$LOG" | sed 's/^/phone: /'
if ! grep -q "All tests passed" "$LOG"; then
  grep -E "Expected|Actual|Exception|Error|Reason|reason" "$LOG" | head -20
  echo "RESULT: phone side FAILED (KEEP_WORK=1 keeps the log)"
  exit 1
fi
grep -q "^\[sealed\] offered fingerprint $FP" "$LOG" || { echo "RESULT: the phone was offered another key than $FP"; exit 1; }
grep -q "^\[sealed\] vector pieceSha256=" "$LOG" || { echo "RESULT: the vectors test did not run"; exit 1; }
SECRET="$(grep -oE '^\[sealed\] secret=[0-9a-f]+' "$LOG" | cut -d= -f2)"
printf '%s\n' "$SECRET" > "$WORK/code.txt"

# 3. The reader joins the new account and restores it.
cd "$ROOT/packages/sync_core"
$READER join --key "$WORK_W/reader.key" --server "$URL" --code-file "$WORK_W/code.txt" | sed 's/^/pc:    /'
$READER get --key "$WORK_W/reader.key" "$WORK_W/restored" > "$WORK/get.txt" 2>&1 || { tail -5 "$WORK/get.txt"; echo "RESULT: reader get failed"; exit 1; }

FAIL=0
while read -r _ _ rest; do
  HASH="${rest##* }"
  NAME="${rest% *}"
  if [ ! -f "$WORK/restored/$NAME" ]; then echo "MISSING   $NAME"; FAIL=1; continue; fi
  GOT="$(sha256sum "$WORK/restored/$NAME" | cut -d' ' -f1)"
  if [ "$GOT" = "$HASH" ]; then echo "IDENTICAL $NAME"; else echo "DIFFERENT $NAME"; FAIL=1; fi
done < <(grep -E '^\[sealed\] sha256 ' "$LOG" | tr -d '\r')

[ "$FAIL" = 0 ] && echo "RESULT: phone -> sealed backup -> reader OK; nothing readable left on the phone" \
  || { echo "RESULT: the reader did NOT restore everything identically"; exit 1; }
