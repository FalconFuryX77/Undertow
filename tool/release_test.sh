#!/usr/bin/env bash
# "Keep on this phone" on a device or emulator, end to end:
# integration_test/release_device_test.dart fills a vault with a photo and
# a video, backs it up to a sync server started here, turns on Previews
# only and backs up again (the originals go), locks and unlocks, opens the
# kept copies in the real viewer, checks the offline message, fetches both
# back and compares their SHA-256 with what went in, and checks that the
# vault file kept its size throughout.
#
# Usage: tool/release_test.sh [device-id]   (default emulator-5554)
#
# Starts its own server on this PC (port 8093, data in a temporary folder)
# and reaches it from the device through adb reverse; both are removed
# when the run ends, whatever happens.
set -uo pipefail

DEVICE="${1:-emulator-5554}"
ADB="${ADB:-adb}"
PORT="${PORT:-8093}" # not 8080, which other tools may be using through their own adb reverse
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
LOG="$WORK/device.log"
WORK_W="$(cygpath -m "$WORK" 2>/dev/null || echo "$WORK")"

cleanup() {
  [ -n "${SERVER_PID:-}" ] && kill "$SERVER_PID" 2>/dev/null
  # On Windows the server is a native process that may outlive its shell.
  if command -v powershell >/dev/null 2>&1; then
    powershell -NoProfile -Command "Get-CimInstance Win32_Process -Filter \"Name='python.exe'\" | Where-Object { \$_.CommandLine -match 'uvicorn' -and \$_.CommandLine -match '--port $PORT' } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force }" >/dev/null 2>&1 || true
  fi
  "$ADB" -s "$DEVICE" reverse --remove "tcp:$PORT" >/dev/null 2>&1 || true
  sleep 1
  rm -rf "$WORK"
}
trap cleanup EXIT

( cd "$ROOT/server" && \
  SYNC_DB_URL="sqlite:///$WORK_W/sync.db" SYNC_BLOB_DIR="$WORK_W/blobs" SYNC_STAGING_DIR="$WORK_W/staging" \
  exec python -m uvicorn app.main:create_app --factory --port "$PORT" --log-level warning ) &
SERVER_PID=$!
for _ in $(seq 1 60); do
  curl -sf "http://127.0.0.1:$PORT/health" >/dev/null && break
  sleep 0.5
done
curl -sf "http://127.0.0.1:$PORT/health" >/dev/null || { echo "RESULT: the server did not start"; exit 1; }

"$ADB" -s "$DEVICE" reverse "tcp:$PORT" "tcp:$PORT" >/dev/null || { echo "RESULT: adb reverse failed"; exit 1; }

ADB="$ADB" bash "$ROOT/tool/device_test.sh" integration_test/release_device_test.dart "$DEVICE" \
  --dart-define=SYNC_SERVER="http://127.0.0.1:$PORT" > "$LOG" 2>&1
STATUS=$?
grep -E "^\[release\]|All tests passed|Some tests failed|\[E\]|Expected|Actual|Timed out" "$LOG" | sed 's/^/device: /'
if [ "$STATUS" = 0 ] && grep -q "All tests passed" "$LOG"; then
  echo "RESULT: keep less on the phone OK on $DEVICE"
else
  echo "RESULT: FAILED on $DEVICE"
  tail -40 "$LOG"
  exit 1
fi
