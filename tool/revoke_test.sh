#!/usr/bin/env bash
# Stage 4d on a device or emulator, end to end:
# integration_test/revoke_device_test.dart restores a backed-up vault
# through the first-run UI, answers the question about the other phone
# ("revoke it after it has sent what it holds"), then checks that the old
# phone is refused a full login at once, that its queue still arrives, that
# its empty-queue report gets it revoked, and that it is refused for good.
#
# Usage: tool/revoke_test.sh [device-id]   (default emulator-5554)
#
# Starts its own server on this PC (port 8097, data in a temporary folder)
# and reaches it from the device through adb reverse; both are removed
# when the run ends, whatever happens.
set -uo pipefail

DEVICE="${1:-emulator-5554}"
ADB="${ADB:-adb}"
PORT="${PORT:-8097}" # not 8080, which other tools may be using through their own adb reverse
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

ADB="$ADB" bash "$ROOT/tool/device_test.sh" integration_test/revoke_device_test.dart "$DEVICE" \
  --dart-define=SYNC_SERVER="http://127.0.0.1:$PORT" > "$LOG" 2>&1
STATUS=$?
grep -E "^\[revoke\]|All tests passed|Some tests failed|\[E\]|Expected|Actual|Timed out" "$LOG" | sed 's/^/device: /'
if [ "$STATUS" = 0 ] && grep -q "All tests passed" "$LOG"; then
  echo "RESULT: revoke choices OK on $DEVICE"
else
  echo "RESULT: FAILED on $DEVICE"
  tail -40 "$LOG"
  exit 1
fi
