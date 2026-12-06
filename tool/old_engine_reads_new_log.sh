#!/usr/bin/env bash
# Stage 4d: an engine that does not know the erase-receipt record kind
# (sync_core at stage-4c-release, or any ref given) must read a log that
# holds one. Checks out that ref in a temporary git worktree, copies in the
# fixture and its test (packages/sync_core/test/fixtures/
# backup_receipt_key.json, test/old_engine_reads_receipt_key_test.dart),
# runs the test with that ref's engine, and removes the worktree.
#
# Usage: tool/old_engine_reads_new_log.sh [ref]   (default stage-4c-release)
set -uo pipefail
REF="${1:-stage-4c-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WT="$ROOT/build/tmp/old_engine_$$"
cleanup() { git -C "$ROOT" worktree remove --force "$WT" >/dev/null 2>&1 || rm -rf "$WT"; }
trap cleanup EXIT
git -C "$ROOT" worktree add --detach "$WT" "$REF" >/dev/null 2>&1 || { echo "RESULT: no worktree for $REF"; exit 1; }
cp "$ROOT/packages/sync_core/test/fixtures/backup_receipt_key.json" "$WT/packages/sync_core/test/fixtures/"
cp "$ROOT/packages/sync_core/test/old_engine_reads_receipt_key_test.dart" "$WT/packages/sync_core/test/"
cd "$WT/packages/sync_core" && dart pub get >/dev/null 2>&1
if dart test test/old_engine_reads_receipt_key_test.dart; then
  echo "RESULT: the engine at $REF reads a log with the erase-receipt record kind"
else
  echo "RESULT: FAILED: the engine at $REF does not read it"
  exit 1
fi
