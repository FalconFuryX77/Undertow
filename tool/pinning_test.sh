#!/usr/bin/env bash
# Certificate pinning on a device (Stage 4b): integration_test/pinning_device_test.dart
# against two TLS servers on this PC with the TEST-ONLY certificates in
# packages/sync_core/test/tls: the real one, and an impostor with a
# certificate for the same name from the same CA. A switch
# (tool/tls_switch.py) on port 8445 decides which one answers; the test
# flips it through port 8446. Afterwards, the impostor's log must show no
# request at all: nothing reached it, from the app or the background sender.
#
# Usage: tool/pinning_test.sh <device-id>
set -uo pipefail

DEVICE="${1:?device id}"
ADB="${ADB:-adb}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TLS="$ROOT/packages/sync_core/test/tls"
WORK="$ROOT/build/tmp/pinning_test"
pin() { python -c "import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])" "$(cygpath -m "$TLS/pins.json" 2>/dev/null || echo "$TLS/pins.json")" "$1"; }
RIGHT="$(pin right)"
WRONG="$(pin impostor)"

rm -rf "$WORK"; mkdir -p "$WORK/right" "$WORK/impostor"
WORK_W="$(cygpath -m "$WORK" 2>/dev/null || echo "$WORK")"
TLS_W="$(cygpath -m "$TLS" 2>/dev/null || echo "$TLS")"
PIDS=()
cleanup() {
  for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
  # On Windows the servers outlive the subshells that started them.
  if command -v powershell >/dev/null 2>&1; then
    powershell -NoProfile -Command "Get-CimInstance Win32_Process | Where-Object { \$_.CommandLine -match 'uvicorn.*--port 844[34]|tls_switch.py 8445' } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force }" >/dev/null 2>&1 || true
  fi
  for port in 8445 8446; do "$ADB" -s "$DEVICE" reverse --remove "tcp:$port" >/dev/null 2>&1 || true; done
}
trap cleanup EXIT

serve() { # name port
  ( cd "$ROOT/server" && SYNC_DB_URL="sqlite:///$WORK_W/$1/sync.db" SYNC_BLOB_DIR="$WORK_W/$1/blobs" \
      SYNC_STAGING_DIR="$WORK_W/$1/staging" SYNC_INVITE_CODES=dev-invite \
      exec python -m uvicorn app.main:create_app --factory --host 127.0.0.1 --port "$2" \
      --ssl-keyfile "$TLS_W/$1.key" --ssl-certfile "$TLS_W/$1.pem" ) > "$WORK/$1.log" 2>&1 &
  PIDS+=($!)
}
serve right 8443
serve impostor 8444
python "$ROOT/tool/tls_switch.py" 8445 8446 right=8443 impostor=8444 > "$WORK/switch.log" 2>&1 &
PIDS+=($!)
for _ in $(seq 1 60); do
  curl -sk https://127.0.0.1:8443/health >/dev/null && curl -sk https://127.0.0.1:8444/health >/dev/null \
    && curl -s http://127.0.0.1:8446/stats >/dev/null && break
  sleep 0.5
done
# The health checks above reached the impostor directly; count from here.
curl -sk https://127.0.0.1:8443/health >/dev/null && curl -sk https://127.0.0.1:8444/health >/dev/null || { echo "RESULT: FAIL (servers did not start; logs in $WORK)"; exit 1; }
IMPOSTOR_FROM=$(grep -c 'HTTP/1.1"' "$WORK/impostor.log" || true)
"$ADB" -s "$DEVICE" reverse tcp:8445 tcp:8445 >/dev/null
"$ADB" -s "$DEVICE" reverse tcp:8446 tcp:8446 >/dev/null

bash "$ROOT/tool/device_test.sh" integration_test/pinning_device_test.dart "$DEVICE" \
  "--dart-define=SYNC_SERVER=https://127.0.0.1:8445#pin=$RIGHT" \
  "--dart-define=SYNC_WRONG_PIN=$WRONG" \
  "--dart-define=SYNC_SWITCH=http://127.0.0.1:8446" \
  --dart-define=SYNC_INVITE=dev-invite > "$WORK/device.log" 2>&1
STATUS=$?
grep -E '^\[pin\]|All tests passed|Some tests failed|Timed out|Expected|Actual' "$WORK/device.log"
IMPOSTOR_TO=$(grep -c 'HTTP/1.1"' "$WORK/impostor.log" || true)
echo "switch: $(curl -s http://127.0.0.1:8446/stats)"
echo "requests the impostor received during the test: $((IMPOSTOR_TO - IMPOSTOR_FROM))"
if [ "$STATUS" = 0 ] && [ "$IMPOSTOR_TO" = "$IMPOSTOR_FROM" ]; then
  echo "RESULT: PASS"
else
  echo "RESULT: FAIL (logs in $WORK)"
  exit 1
fi
