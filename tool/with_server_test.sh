#!/usr/bin/env bash
# Runs one device test against a sync server started here: the server on
# this PC (its own port, data in a temporary folder), reached from the
# device through adb reverse; both are removed when the run ends, whatever
# happens. Prints the test's own [tag] lines and a RESULT line.
#
# Usage: tool/with_server_test.sh integration_test/<file>.dart [device-id] [flutter test args]
#   e.g. tool/with_server_test.sh integration_test/restore_flow_test.dart
set -uo pipefail

TEST="${1:?test file}"
DEVICE="${2:-emulator-5554}"
ADB="${ADB:-adb}"
PORT="${PORT:-8098}" # not 8080, which other tools may be using through their own adb reverse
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

ADB="$ADB" bash "$ROOT/tool/device_test.sh" "$TEST" "$DEVICE" \
  --dart-define=SYNC_SERVER="http://127.0.0.1:$PORT" "${@:3}" > "$LOG" 2>&1
STATUS=$?
grep -E "^\[[a-z0-9]+\]|All tests passed|Some tests failed|\[E\]|Expected|Actual|Timed out" "$LOG" | sed 's/^/device: /'
if [ "$STATUS" = 0 ] && grep -q "All tests passed" "$LOG"; then
  echo "RESULT: $TEST OK on $DEVICE"
else
  echo "RESULT: FAILED on $DEVICE"
  tail -40 "$LOG"
  exit 1
fi
