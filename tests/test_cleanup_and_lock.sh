#!/bin/bash
# Regression tests for casket-cleanup.sh plan manifests and casket-build.sh --apply flock.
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

echo "# casket-cleanup.sh plan manifests"
cleanup() { OUT=$(CASKET_WORK="$TMP" REGISTRY_PY="$REGISTRY_PY" bash "$CLEANUP" "$@" 2>&1); RC=$?; }
both_present() { [[ -f "$TMP/hdd/1.sqfs.xz" && -f "$TMP/hdd/2.sqfs.xz" ]]; }
PLAN="$TMP/cleanup-plan.json"
cleanup --plan-out "$PLAN"
{ (( RC == 0 )) && grep -qF "candidate entry_ids: 1,2" <<<"$OUT" && grep -qF "plan_id:" <<<"$OUT" \
  && [[ $(jq -c '[.deletions[].entry_id]' "$PLAN") == "[1,2]" ]] && both_present; } \
    && pass "dry-run --plan-out pins the deletion set and deletes nothing" \
    || { bad "dry-run --plan-out pins the deletion set and deletes nothing"; echo "$OUT" | sed 's/^/       /'; }

cleanup --apply
{ (( RC != 0 )) && grep -qF -- "--apply needs a reviewed plan" <<<"$OUT" && both_present; } \
    && pass "bare --apply is refused" || { bad "bare --apply is refused"; echo "$OUT" | sed 's/^/       /'; }

cleanup --entry-ids 1,2 --apply
{ (( RC != 0 )) && grep -qF "replaced by plan manifests" <<<"$OUT" && both_present; } \
    && pass "legacy --entry-ids points at the plan workflow" || { bad "legacy --entry-ids points at the plan workflow"; echo "$OUT" | sed 's/^/       /'; }

jq '.deletions[0].artifact_path = "/etc/passwd"' "$PLAN" > "$TMP/tampered.json"
cleanup --apply-plan "$TMP/tampered.json"
{ (( RC != 0 )) && grep -qF "modified after it was written" <<<"$OUT" && both_present; } \
    && pass "hand-edited plan is rejected" || { bad "hand-edited plan is rejected"; echo "$OUT" | sed 's/^/       /'; }

cp -p "$TMP/hdd/2.sqfs.xz" "$TMP/2.bak"; echo replaced-in-place >> "$TMP/hdd/2.sqfs.xz"
cleanup --apply-plan "$PLAN"
{ (( RC != 0 )) && grep -qF "entry_id=2 changed" <<<"$OUT" && both_present; } \
    && pass "one changed artifact aborts the whole plan before any deletion" \
    || { bad "one changed artifact aborts the whole plan before any deletion"; echo "$OUT" | sed 's/^/       /'; }
cp -p "$TMP/2.bak" "$TMP/hdd/2.sqfs.xz"

# A third entry that becomes eligible after the review is NOT deleted.
echo x > "$TMP/hdd/3.sqfs.xz"
jq --arg p "$TMP/hdd/3.sqfs.xz" '.artifacts += [{"entry_id":3,"id":"b-4.20","phase":"b","unit":"4.20","status":"retired","built_at":"2026-09-01T00:00:00Z","retired_at":"2026-09-02T00:00:00Z","artifact_path":$p,"mount_path":"/x","fingerprint":"f3"}]' \
    "$TMP/state/registry.json" > "$TMP/r.json" && mv "$TMP/r.json" "$TMP/state/registry.json"
cleanup --apply-plan "$PLAN"
{ (( RC == 0 )) && [[ ! -e "$TMP/hdd/1.sqfs.xz" && ! -e "$TMP/hdd/2.sqfs.xz" && -e "$TMP/hdd/3.sqfs.xz" ]] \
  && [[ $(jq -c '[.artifacts[].entry_id]' "$TMP/state/registry.json") == "[3]" ]]; } \
    && pass "matching plan deletes exactly the planned set" \
    || { bad "matching plan deletes exactly the planned set"; echo "$OUT" | sed 's/^/       /'; }

cleanup --apply-plan "$PLAN"
{ (( RC != 0 )) && grep -qF "no longer in the registry" <<<"$OUT" && [[ -e "$TMP/hdd/3.sqfs.xz" ]]; } \
    && pass "re-applying a consumed plan is refused" || { bad "re-applying a consumed plan is refused"; echo "$OUT" | sed 's/^/       /'; }

echo "# registry entry IDs stay monotonic after removal"
NEW_ID=$(python3 "$REGISTRY_PY" --registry "$TMP/state/registry.json" add --phase b --unit 4.21 --fingerprint f --artifact-path /x)
[[ "$NEW_ID" == 4 ]] && pass "next entry_id is 4 even though only entry 3 remains" || bad "next entry_id is 4 even though only entry 3 remains (got $NEW_ID)"


echo "# casket-cleanup.sh never deletes a file a non-retired entry still uses"
# A same-day rebuild used to overwrite a casket in place, leaving the retired
# entry 3 and the staged entry 4 on one artifact_path.
PLAN2="$TMP/cleanup-plan2.json"
cleanup --plan-out "$PLAN2"
[[ $(jq -c '[.deletions[].entry_id]' "$PLAN2" 2>/dev/null) == "[3]" ]] \
    || { bad "setup: plan2 should hold entry 3"; echo "$OUT" | sed 's/^/       /'; }
jq --arg p "$TMP/hdd/3.sqfs.xz" '(.artifacts[] | select(.entry_id == 4) | .artifact_path) = $p' \
    "$TMP/state/registry.json" > "$TMP/r.json" && mv "$TMP/r.json" "$TMP/state/registry.json"
cleanup --apply-plan "$PLAN2"
{ (( RC != 0 )) && grep -qF "still the artifact of non-retired entry_id(s) 4" <<<"$OUT" && [[ -e "$TMP/hdd/3.sqfs.xz" ]]; } \
    && pass "--apply-plan refuses a path shared with a staged/live entry" \
    || { bad "--apply-plan refuses a path shared with a staged/live entry"; echo "$OUT" | sed 's/^/       /'; }
cleanup --plan-out "$TMP/cleanup-plan3.json"
{ (( RC == 0 )) && grep -qF "SKIP entry_id=3" <<<"$OUT" && grep -qF "nothing older than" <<<"$OUT" && [[ -e "$TMP/hdd/3.sqfs.xz" ]]; } \
    && pass "dry-run leaves out a path shared with a staged/live entry" \
    || { bad "dry-run leaves out a path shared with a staged/live entry"; echo "$OUT" | sed 's/^/       /'; }
# Same file, different spelling (--outdir /out vs /out/.) still counts.
jq --arg p "$TMP/hdd/./3.sqfs.xz" '(.artifacts[] | select(.entry_id == 4) | .artifact_path) = $p' \
    "$TMP/state/registry.json" > "$TMP/r.json" && mv "$TMP/r.json" "$TMP/state/registry.json"
cleanup --apply --unpinned
{ (( RC == 0 )) && [[ -e "$TMP/hdd/3.sqfs.xz" ]]; } \
    && pass "--apply --unpinned keeps a path shared (under another spelling) with a staged/live entry" \
    || { bad "--apply --unpinned keeps a path shared (under another spelling) with a staged/live entry"; echo "$OUT" | sed 's/^/       /'; }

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
