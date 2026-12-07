#!/usr/bin/env bash
# An engine that does not know a newer record kind must read a log that
# holds one: the Stage 4d erase-receipt key and the sealed-mode reader-key
# announcement (sync_core at stage-4c-release, or any ref given). Checks
# out that ref in a temporary git worktree, copies in each fixture and its
# test (packages/sync_core/test/fixtures/backup_<kind>.json,
# test/old_engine_reads_<kind>_test.dart), runs the tests with that ref's
# engine, and removes the worktree.
#
# Usage: tool/old_engine_reads_new_log.sh [ref]   (default stage-4c-release)
set -uo pipefail
REF="${1:-stage-4c-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WT="$ROOT/build/tmp/old_engine_$$"
cleanup() { git -C "$ROOT" worktree remove --force "$WT" >/dev/null 2>&1 || rm -rf "$WT"; }
trap cleanup EXIT
git -C "$ROOT" worktree add --detach "$WT" "$REF" >/dev/null 2>&1 || { echo "RESULT: no worktree for $REF"; exit 1; }
cd "$WT/packages/sync_core" && dart pub get >/dev/null 2>&1
FAIL=0
for KIND in receipt_key reader_key; do
  cp "$ROOT/packages/sync_core/test/fixtures/backup_$KIND.json" "$WT/packages/sync_core/test/fixtures/"
  cp "$ROOT/packages/sync_core/test/old_engine_reads_${KIND}_test.dart" "$WT/packages/sync_core/test/"
  if dart test "test/old_engine_reads_${KIND}_test.dart"; then
    echo "RESULT: the engine at $REF reads a log with the $KIND record kind"
  else
    echo "RESULT: FAILED: the engine at $REF does not read a log with the $KIND record kind"
    FAIL=1
  fi
done
exit $FAIL
