#!/bin/bash
# Regression tests for casket-cleanup.sh --entry-ids and casket-build.sh --apply flock.
# Network-free, against throwaway state directories.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLEANUP="$HERE/../scripts/casket-cleanup.sh"
BUILD="$HERE/../scripts/casket-build.sh"
REGISTRY_PY="$HERE/../scripts/registry.py"

fail=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/state" "$TMP/hdd"

echo x > "$TMP/hdd/1.sqfs.xz"
echo x > "$TMP/hdd/2.sqfs.xz"
cat > "$TMP/state/registry.json" <<JSON
{"artifacts":[
  {"entry_id":1,"id":"b-4.18","phase":"b","unit":"4.18","status":"retired","built_at":"2026-09-01T00:00:00Z","retired_at":"2026-09-02T00:00:00Z","artifact_path":"$TMP/hdd/1.sqfs.xz","mount_path":"$TMP/srv/b418","fingerprint":"f1"},
  {"entry_id":2,"id":"b-4.19","phase":"b","unit":"4.19","status":"retired","built_at":"2026-09-01T00:00:00Z","retired_at":"2026-09-02T00:00:00Z","artifact_path":"$TMP/hdd/2.sqfs.xz","mount_path":"$TMP/srv/b419","fingerprint":"f2"}
]}
JSON

echo "# casket-cleanup.sh --entry-ids binding"
OUT=$(CASKET_WORK="$TMP" REGISTRY_PY="$REGISTRY_PY" bash "$CLEANUP" 2>&1); RC=$?
TOKEN=$(awk '/^approval_token: /{print $2}' <<<"$OUT")
{ (( RC == 0 )) && grep -qF "candidate entry_ids: 1,2" <<<"$OUT" && [[ -n "$TOKEN" ]]; } \
    && pass "dry-run reports candidate entry_ids and approval_token" \
    || { bad "dry-run reports candidate entry_ids and approval_token"; echo "$OUT" | sed 's/^/       /'; }

OUT=$(CASKET_WORK="$TMP" REGISTRY_PY="$REGISTRY_PY" bash "$CLEANUP" --approval-token deadbeef0000 --apply 2>&1); RC=$?
{ (( RC != 0 )) && grep -qF "cleanup approval_token changed" <<<"$OUT" && [[ -f "$TMP/hdd/1.sqfs.xz" && -f "$TMP/hdd/2.sqfs.xz" ]]; } \
    && pass "mismatched --approval-token aborts before deleting anything" \
    || { bad "mismatched --approval-token aborts before deleting anything"; echo "$OUT" | sed 's/^/       /'; }

OUT=$(CASKET_WORK="$TMP" REGISTRY_PY="$REGISTRY_PY" bash "$CLEANUP" --entry-ids 1 --apply 2>&1); RC=$?
{ (( RC != 0 )) && grep -qF "cleanup candidates changed" <<<"$OUT" && [[ -f "$TMP/hdd/1.sqfs.xz" && -f "$TMP/hdd/2.sqfs.xz" ]]; } \
    && pass "mismatched --entry-ids aborts before deleting anything" \
    || { bad "mismatched --entry-ids aborts before deleting anything"; echo "$OUT" | sed 's/^/       /'; }

OUT=$(CASKET_WORK="$TMP" REGISTRY_PY="$REGISTRY_PY" bash "$CLEANUP" --entry-ids 2,1 --approval-token "$TOKEN" --apply 2>&1); RC=$?
{ (( RC == 0 )) && [[ ! -e "$TMP/hdd/1.sqfs.xz" && ! -e "$TMP/hdd/2.sqfs.xz" ]]; } \
    && pass "matching --entry-ids and --approval-token deletes approved entries" \
    || { bad "matching --entry-ids and --approval-token deletes approved entries"; echo "$OUT" | sed 's/^/       /'; }

echo "# casket-build.sh --apply flock serialization"
LOCK="$TMP/state/auto-update.lock"
(
    flock -x 9
    OUT=$(CASKET_WORK="$TMP" CASKET_DEP_STORE="$TMP" CASKET_SUBMODULE_STORE="$TMP" GITHUB_TOKEN=dummy \
        bash "$BUILD" --phase a --unit 4.20 --apply 2>&1)
    RC=$?
    { (( RC != 0 )) && grep -qF "holds $LOCK" <<<"$OUT"; } \
        && pass "casket-build.sh --apply exits when auto-update.lock is held" \
        || { bad "casket-build.sh --apply exits when auto-update.lock is held"; echo "$OUT" | sed 's/^/       /'; exit 1; }
) 9>"$LOCK" || fail=$((fail+1))

if (( fail )); then
    printf '\n%d test(s) failed\n' "$fail"; exit 1
fi
echo "all tests passed"
