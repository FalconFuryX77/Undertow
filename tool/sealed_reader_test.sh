#!/usr/bin/env bash
# Sealed mode on the PC alone, against the real server (docs/SEALED_DESIGN.md):
#   1. a stand-in phone (sync_cli) makes a backup account;
#   2. the reader makes its key and joins with the recovery code, which
#      publishes its key in the backup log;
#   3. the stand-in phone finds that key in the log, checks it against the
#      recovery code, and backs up a folder sealed to it;
#   4. the reader restores everything, byte for byte;
#   5. the stand-in phone, with every key of the account, restores nothing;
#   6. a wrong passphrase opens nothing; "off" is published.
# No phone, no adb. Prints RESULT lines.
#
# Usage: tool/sealed_reader_test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${PORT:-8097}"
mkdir -p "$ROOT/build/tmp"
WORK="$(mktemp -d "$ROOT/build/tmp/sealed_reader.XXXXXX")" # build/ is not committed
WORK_W="$(cygpath -m "$WORK" 2>/dev/null || echo "$WORK")"
URL="http://127.0.0.1:$PORT"
export UNDERTOW_READER_PASSPHRASE="test passphrase, not secret"

cleanup() {
  [ -n "${SERVER_PID:-}" ] && kill "$SERVER_PID" 2>/dev/null
  if command -v powershell >/dev/null 2>&1; then
    powershell -NoProfile -Command "Get-CimInstance Win32_Process -Filter \"Name='python.exe'\" | Where-Object { \$_.CommandLine -match 'uvicorn' -and \$_.CommandLine -match '--port $PORT' } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force }" >/dev/null 2>&1 || true
  fi
  sleep 1
  rm -rf "$WORK"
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

cd "$ROOT/packages/sync_core"
CLI="dart run bin/sync_cli.dart"
READER="dart run bin/reader.dart"
FAIL=0
ok() { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; FAIL=1; }

# 1. The stand-in phone.
$CLI init --server "$URL" --state "$WORK_W/phone.json" > "$WORK/init.txt" || { echo "RESULT: init failed"; exit 1; }
SECRET="$(grep -oE 'recovery secret: +[0-9a-f]+' "$WORK/init.txt" | grep -oE '[0-9a-f]{64}')"
printf '%s\n' "$SECRET" > "$WORK/code.txt"

# 2. The reader.
$READER init --key "$WORK_W/reader.key" > "$WORK/rinit.txt" || { echo "RESULT: reader init failed"; exit 1; }
FP="$(grep -oE 'fingerprint: +[0-9a-f-]+' "$WORK/rinit.txt" | awk '{print $2}')"
grep -qE 'reader code: +([0-9a-f]{4} ){15}[0-9a-f]{4}' "$WORK/rinit.txt" && ok "init shows a reader code" || bad "init shows no reader code"
$READER join --key "$WORK_W/reader.key" --server "$URL" --code-file "$WORK_W/code.txt" > "$WORK/join.txt" \
  && ok "the reader joined" || bad "join failed: $(cat "$WORK/join.txt")"
grep -q "published reader key $FP" "$WORK/join.txt" && ok "join published key $FP" || bad "join did not publish $FP"

# 3. Some material, backed up sealed.
mkdir -p "$WORK/in"
head -c 2700000 /dev/urandom > "$WORK/in/clip.mp4"
head -c 300000 /dev/urandom > "$WORK/in/photo.jpg"
printf 'a short note about a meeting\n' > "$WORK/in/note.txt"
$CLI backup --state "$WORK_W/phone.json" --sealed-code "$SECRET" "$WORK_W/in" > "$WORK/backup.txt" \
  || bad "sealed backup failed: $(tail -3 "$WORK/backup.txt")"
grep -q "sealing to reader $FP" "$WORK/backup.txt" && ok "the phone found and checked reader key $FP" || bad "the phone sealed to another key"

# 4. The reader gets everything back.
$READER get --key "$WORK_W/reader.key" "$WORK_W/out" > "$WORK/get.txt" 2>&1 || bad "reader get failed: $(tail -3 "$WORK/get.txt")"
for f in clip.mp4 photo.jpg note.txt; do
  if [ -f "$WORK/out/$f" ] && [ "$(sha256sum < "$WORK/in/$f")" = "$(sha256sum < "$WORK/out/$f")" ]; then
    ok "IDENTICAL $f"
  else
    bad "reader did not restore $f identically"
  fi
done
$READER list --key "$WORK_W/reader.key" > "$WORK/list.txt" 2>&1
[ "$(grep -c '^sealed ' "$WORK/list.txt")" = 3 ] && ok "list shows 3 sealed files with titles" || bad "list: $(cat "$WORK/list.txt")"

# 5. The stand-in phone holds every key of the account but the reader's.
$CLI restore --state "$WORK_W/phone.json" "$WORK_W/phone_out" > "$WORK/prestore.txt" 2>&1
N="$(ls "$WORK/phone_out" 2>/dev/null | grep -vc '\.part$')"
[ "$N" = 0 ] && ok "the phone restores nothing sealed" || bad "the phone restored $N files"
grep -q "SealedException" "$WORK/prestore.txt" && ok "the phone is told the files are sealed" || bad "no SealedException from the phone: $(tail -2 "$WORK/prestore.txt")"

# 6. A wrong passphrase opens nothing; off is published.
UNDERTOW_READER_PASSPHRASE="wrong" $READER list --key "$WORK_W/reader.key" > "$WORK/wrong.txt" 2>&1 \
  && bad "a wrong passphrase opened the key file" || { grep -q "wrong passphrase" "$WORK/wrong.txt" && ok "a wrong passphrase is refused"; }
$READER off --key "$WORK_W/reader.key" --code-file "$WORK_W/code.txt" > "$WORK/off.txt" 2>&1 && ok "off published" || bad "off failed"
$CLI backup --state "$WORK_W/phone.json" --sealed-code "$SECRET" "$WORK_W/in/note.txt" > "$WORK/after_off.txt" 2>&1 \
  && bad "the phone still sealed after off" || ok "after off, no reader key is current"

# The key file holds no readable secret.
grep -qa "$SECRET" "$WORK/reader.key" && bad "the recovery code is in the key file" || ok "no recovery code in the key file"

if [ "$FAIL" = 0 ]; then echo "RESULT: sealed backup -> reader OK; the phone reads none of it"; else echo "RESULT: FAILED"; exit 1; fi
