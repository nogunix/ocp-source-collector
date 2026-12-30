#!/bin/bash
# Regression tests for casket-swap.sh's staleness guard. Dry-run only, against
# a throwaway registry, so nothing is mounted.
#
# The bug being guarded: the staged entry swapped in is simply the highest
# entry_id, with no comparison against live. 8 b-operand builds from
# 2026-08-15..21 sat staged behind a live 08-29..09-01 build; any
# `casket-swap.sh --apply` on those units would have silently downgraded
# production.
#
# Run: tests/test_swap.sh   (exit 0 = pass)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SWAP="$HERE/../scripts/casket-swap.sh"
REGISTRY_PY="$HERE/../scripts/registry.py"

fail=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/state" "$TMP/hdd"

# entry <entry_id> <phase> <unit> <status> <built_at> <mount>
entry() {
    local art="$TMP/hdd/$1.sqfs.xz"
    echo x > "$art"
    printf '{"entry_id":%s,"id":"%s-%s","phase":"%s","unit":"%s","status":"%s","built_at":"%s","artifact_path":"%s","mount_path":"%s","fingerprint":"f%s","retired_at":null}' \
        "$1" "$2" "$3" "$2" "$3" "$4" "$5" "$art" "$6" "$1"
}
registry() {   # registry <entry-json>...
    local IFS=,
    printf '{"artifacts":[%s]}\n' "$*" > "$TMP/state/registry.json"
}
# swap <args...> -> sets OUT and RC
swap() {
    OUT=$(CASKET_SRV="$TMP/srv" CASKET_WORK="$TMP" REGISTRY_PY="$REGISTRY_PY" bash "$SWAP" "$@" 2>&1); RC=$?
}
has()  { grep -qF -- "$1" <<<"$OUT"; }

echo "# replacement phases refuse a staged build older than live"
registry "$(entry 1 b 4.20 live   2026-09-01T00:00:00Z "$TMP/srv/b420")" \
         "$(entry 2 b 4.20 staged 2026-08-15T00:00:00Z "$TMP/srv/b420")"
swap --phase b --unit 4.20
{ (( RC != 0 )) && has "is OLDER than live"; } && pass "older staged is refused" \
    || { bad "older staged is refused"; echo "$OUT" | sed 's/^/       /'; }
has "mount -o loop" && bad "refusal happens before any mount step" || pass "refusal happens before any mount step"

swap --phase b --unit 4.20 --allow-older
{ (( RC == 0 )) && has "proceeding because of --allow-older"; } && pass "--allow-older overrides for a rollback" \
    || { bad "--allow-older overrides for a rollback"; echo "$OUT" | sed 's/^/       /'; }

echo "# newer staged, or nothing live yet, goes through"
registry "$(entry 1 b-operand 4.22 live   2026-09-01T00:00:00Z "$TMP/srv/l422")" \
         "$(entry 2 b-operand 4.22 staged 2026-09-07T00:00:00Z "$TMP/srv/l422")"
swap --phase b-operand --unit 4.22
{ (( RC == 0 )) && has "mount -o loop"; } && pass "newer staged is allowed" \
    || { bad "newer staged is allowed"; echo "$OUT" | sed 's/^/       /'; }

registry "$(entry 5 a-rpm all staged 2026-09-24T00:00:00Z "$TMP/srv/srpms")"
swap --phase a-rpm --unit all
(( RC == 0 )) && pass "no live entry: allowed" || { bad "no live entry: allowed"; echo "$OUT" | sed 's/^/       /'; }

echo "# phase a replaces its per-minor casket in place (#40)"
registry "$(entry 1 a 4.20 live   2026-09-04T00:00:00Z "$TMP/srv/sources-ocp4.20")" \
         "$(entry 2 a 4.20 staged 2026-08-01T00:00:00Z "$TMP/srv/sources-ocp4.20")"
swap --phase a --unit 4.20
{ (( RC != 0 )) && has "is OLDER than live"; } && pass "phase a: older staged per-minor build is refused" \
    || { bad "phase a: older staged per-minor build is refused"; echo "$OUT" | sed 's/^/       /'; }

echo "# phase a: the first per-minor swap absorbs the per-patch mounts"
registry "$(entry 1 a 4.19 live   2026-09-04T00:00:00Z "$TMP/srv/ocp4.19.30")" \
         "$(entry 2 a 4.19 live   2026-10-04T00:00:00Z "$TMP/srv/ocp4.19.35")" \
         "$(entry 3 a 4.19 staged 2026-11-01T00:00:00Z "$TMP/srv/sources-ocp4.19")"
swap --phase a --unit 4.19 --plan-out "$TMP/absorb.json"
{ (( RC == 0 )) && has "absorbed: live entries on other mountpoints are retired and unmounted: $TMP/srv/ocp4.19.30 $TMP/srv/ocp4.19.35" \
  && [[ $(jq -c '[.retire_entry_ids, .unmount_paths, .mount_action, .mount_path]' "$TMP/absorb.json") == \
        "[[1,2],[\"$TMP/srv/ocp4.19.30\",\"$TMP/srv/ocp4.19.35\"],\"add\",\"$TMP/srv/sources-ocp4.19\"]" ]]; } \
    && pass "plan retires every per-patch live entry and lists their mounts to unmount" \
    || { bad "plan retires every per-patch live entry and lists their mounts to unmount"; echo "$OUT" | sed 's/^/       /'; cat "$TMP/absorb.json"; }

echo "# phase a: a per-patch build staged before the per-minor layout is refused"
registry "$(entry 1 a 4.18 live   2026-09-04T00:00:00Z "$TMP/srv/ocp4.18.40")" \
         "$(entry 2 a 4.18 live   2026-10-04T00:00:00Z "$TMP/srv/ocp4.18.41")" \
         "$(entry 3 a 4.18 staged 2026-11-01T00:00:00Z "$TMP/srv/ocp4.18.42")"
swap --phase a --unit 4.18
{ (( RC != 0 )) && has "is a per-patch phase-a build" && ! has "mount -o loop"; } \
    && pass "legacy per-patch staged entry cannot retire the other patches" \
    || { bad "legacy per-patch staged entry cannot retire the other patches"; echo "$OUT" | sed 's/^/       /'; }

echo "# a registry that cannot be read is not 'nothing live'"
registry "$(entry 1 b 4.17 live   2026-09-04T00:00:00Z "$TMP/srv/b417")" \
         "$(entry 2 b 4.17 staged 2026-10-04T00:00:00Z "$TMP/srv/b417")"
FAKEPY="$TMP/fakereg.py"
cat > "$FAKEPY" <<PY
import subprocess, sys
if "list" in sys.argv and "live" in sys.argv:
    sys.exit("boom")
sys.exit(subprocess.call([sys.executable, "$REGISTRY_PY", *sys.argv[1:]]))
PY
OUT=$(CASKET_SRV="$TMP/srv" CASKET_WORK="$TMP" REGISTRY_PY="$FAKEPY" bash "$SWAP" --phase b --unit 4.17 2>&1); RC=$?
{ (( RC != 0 )) && has "could not read the live entries"; } && pass "failed live read aborts the swap" \
    || { bad "failed live read aborts the swap"; echo "$OUT" | sed 's/^/       /'; }

echo "# leftover staged entries are retired"
registry "$(entry 1 b-operand 4.18 live   2026-09-01T00:00:00Z "$TMP/srv/l418")" \
         "$(entry 2 b-operand 4.18 staged 2026-08-15T00:00:00Z "$TMP/srv/l418")" \
         "$(entry 3 b-operand 4.18 staged 2026-09-06T00:00:00Z "$TMP/srv/l418")"
swap --phase b-operand --unit 4.18
{ (( RC == 0 )) && has "superseded: older staged entries 2 will be retired"; } && pass "superseded staged entry_id is announced for retirement" \
    || { bad "superseded staged entry_id is announced for retirement"; echo "$OUT" | sed 's/^/       /'; }
grep -q '"status": *"staged"' <(python3 -c 'import json,sys; [print(json.dumps(e)) for e in json.load(open(sys.argv[1]))["artifacts"] if e["entry_id"]==2]' "$TMP/state/registry.json") \
    && pass "dry-run leaves the registry untouched" || bad "dry-run leaves the registry untouched"

registry "$(entry 1 a 4.21 live   2026-10-02T00:00:00Z "$TMP/srv/sources-ocp4.21")" \
         "$(entry 2 a 4.21 staged 2026-10-13T00:00:00Z "$TMP/srv/sources-ocp4.21")" \
         "$(entry 3 a 4.21 staged 2026-10-30T00:00:00Z "$TMP/srv/sources-ocp4.21")"
swap --phase a --unit 4.21
{ (( RC == 0 )) && has "superseded: older staged entries 2 will be retired" && ! has "absorbed:"; } \
    && pass "phase a retires superseded staged builds like every phase" \
    || { bad "phase a retires superseded staged builds like every phase"; echo "$OUT" | sed 's/^/       /'; }

echo "# plan manifests (--plan-out / --apply-plan)"
PLAN="$TMP/swap-plan.json"
swap --phase a --unit 4.21 --plan-out "$PLAN"
{ (( RC == 0 )) && [[ -s "$PLAN" ]] && has "plan_id:" \
  && [[ $(jq -r '.kind, .staged.entry_id, .mount_action, (.retire_entry_ids|length), (.unmount_paths|length)' "$PLAN" | paste -sd' ') == "casket-swap 3 add 2 0" ]]; } \
    && pass "dry-run --plan-out writes the full transition" \
    || { bad "dry-run --plan-out writes the full transition"; echo "$OUT" | sed 's/^/       /'; cat "$PLAN" 2>/dev/null; }

swap --phase a --unit 4.21 --apply
{ (( RC != 0 )) && has "--apply needs a reviewed plan"; } && pass "bare --apply is refused" \
    || { bad "bare --apply is refused"; echo "$OUT" | sed 's/^/       /'; }
swap --phase a --unit 4.21 --entry-id 3
{ (( RC != 0 )) && has "replaced by plan manifests"; } && pass "legacy --entry-id points at the plan workflow" \
    || { bad "legacy --entry-id points at the plan workflow"; echo "$OUT" | sed 's/^/       /'; }
swap --phase a --unit 4.21 --plan-out "$PLAN" --apply
{ (( RC != 0 )) && has "--plan-out is for the dry-run"; } && pass "--plan-out with --apply is refused" \
    || { bad "--plan-out with --apply is refused"; echo "$OUT" | sed 's/^/       /'; }

registry "$(entry 1 b 4.20 live   2026-09-01T00:00:00Z "$TMP/srv/b420")" \
         "$(entry 2 b 4.20 staged 2026-09-10T00:00:00Z "$TMP/srv/b420")" \
         "$(entry 3 b 4.20 staged 2026-09-20T00:00:00Z "$TMP/srv/b420")"
swap --phase b --unit 4.20 --plan-out "$PLAN"
[[ $(jq -c '.retire_entry_ids' "$PLAN") == "[1,2]" && $(jq -r '.live.entry_id' "$PLAN") == 1 ]] \
    && pass "replace-in-place plan lists previous live + superseded staged for retirement" \
    || { bad "replace-in-place plan lists previous live + superseded staged for retirement"; cat "$PLAN"; }

# --apply-plan needs root (mount); run the rest only where we are root
# (the CI container), with mount/umount/mountpoint stubbed on PATH.
if [[ $EUID -eq 0 ]]; then
    STUB="$TMP/stub"; mkdir -p "$STUB"
    cat > "$STUB/mount" <<'SH'
#!/bin/bash
echo "${@: -1}" >> "$MOUNTED"
SH
    cat > "$STUB/umount" <<'SH'
#!/bin/bash
grep -vxF -- "${@: -1}" "$MOUNTED" > "$MOUNTED.tmp"; mv "$MOUNTED.tmp" "$MOUNTED"
SH
    cat > "$STUB/mountpoint" <<'SH'
#!/bin/bash
grep -qxF -- "${@: -1}" "$MOUNTED"
SH
    chmod +x "$STUB"/*
    export MOUNTED="$TMP/mounted"; : > "$MOUNTED"
    sswap() { OUT=$(PATH="$STUB:$PATH" CASKET_SRV="$TMP/srv" CASKET_WORK="$TMP" REGISTRY_PY="$REGISTRY_PY" bash "$SWAP" "$@" 2>&1); RC=$?; }
    status_of() { jq -r --argjson id "$1" '.artifacts[] | select(.entry_id==$id) | .status' "$TMP/state/registry.json"; }

    cp "$PLAN" "$TMP/tampered.json"
    jq '.allow_older = true' "$PLAN" > "$TMP/tampered.json"
    sswap --apply-plan "$TMP/tampered.json"
    { (( RC != 0 )) && has "modified after it was written" && [[ $(status_of 3) == staged ]]; } \
        && pass "hand-edited plan is rejected" || { bad "hand-edited plan is rejected"; echo "$OUT" | sed 's/^/       /'; }

    # A newer build staged after the review must not be swapped in by the old plan.
    REG_BEFORE=$(cat "$TMP/state/registry.json")
    jq --arg art "$TMP/hdd/3.sqfs.xz" '.artifacts += [{"entry_id":4,"id":"b-4.20","phase":"b","unit":"4.20","status":"staged","built_at":"2026-09-30T00:00:00Z","artifact_path":$art,"mount_path":"'"$TMP/srv/b420"'","fingerprint":"f4","retired_at":null}]' \
        <<<"$REG_BEFORE" > "$TMP/state/registry.json"
    sswap --apply-plan "$PLAN"
    { (( RC != 0 )) && has "refusing to apply a stale plan" && [[ ! -s "$MOUNTED" ]]; } \
        && pass "stale plan (new staged build) aborts before mounting" \
        || { bad "stale plan (new staged build) aborts before mounting"; echo "$OUT" | sed 's/^/       /'; }

    # Same entry, artifact rebuilt in place -> mtime/size differ -> stale.
    printf '%s\n' "$REG_BEFORE" > "$TMP/state/registry.json"
    cp -p "$TMP/hdd/3.sqfs.xz" "$TMP/art3.bak"; echo rebuilt > "$TMP/hdd/3.sqfs.xz"
    sswap --apply-plan "$PLAN"
    { (( RC != 0 )) && has "refusing to apply a stale plan"; } \
        && pass "artifact rewritten after review aborts" || { bad "artifact rewritten after review aborts"; echo "$OUT" | sed 's/^/       /'; }
    cp -p "$TMP/art3.bak" "$TMP/hdd/3.sqfs.xz"

    sswap --apply-plan "$PLAN"
    { (( RC == 0 )) && grep -qxF "$TMP/srv/b420" "$MOUNTED" \
      && [[ "$(status_of 1) $(status_of 2) $(status_of 3)" == "retired retired live" ]]; } \
        && pass "matching plan mounts and applies exactly the planned transitions" \
        || { bad "matching plan mounts and applies exactly the planned transitions"; echo "$OUT" | sed 's/^/       /'; }
    [[ -e "$TMP/state/registry.json.lock" ]] && pass "apply ran under the registry lock file" || bad "apply ran under the registry lock file"

    sswap --apply-plan "$PLAN"
    { (( RC != 0 )) && has "no staged build"; } && pass "re-applying a consumed plan is refused" \
        || { bad "re-applying a consumed plan is refused"; echo "$OUT" | sed 's/^/       /'; }

    # First per-minor swap of a minor: the absorbed per-patch mounts go away.
    registry "$(entry 1 a 4.19 live   2026-09-04T00:00:00Z "$TMP/srv/ocp4.19.30")" \
             "$(entry 2 a 4.19 live   2026-10-04T00:00:00Z "$TMP/srv/ocp4.19.35")" \
             "$(entry 3 a 4.19 staged 2026-11-01T00:00:00Z "$TMP/srv/sources-ocp4.19")"
    printf '%s\n' "$TMP/srv/ocp4.19.30" "$TMP/srv/ocp4.19.35" > "$MOUNTED"
    sswap --phase a --unit 4.19 --plan-out "$TMP/absorb.json"
    sswap --apply-plan "$TMP/absorb.json"
    { (( RC == 0 )) && [[ "$(cat "$MOUNTED")" == "$TMP/srv/sources-ocp4.19" ]] \
      && [[ "$(status_of 1) $(status_of 2) $(status_of 3)" == "retired retired live" ]]; } \
        && pass "absorbing swap mounts the per-minor casket, retires and unmounts the per-patch ones" \
        || { bad "absorbing swap mounts the per-minor casket, retires and unmounts the per-patch ones"; echo "$OUT" | sed 's/^/       /'; cat "$MOUNTED"; }
else
    echo "  skip --apply-plan tests (need root; run in the CI container)"
fi

if (( fail )); then
    printf '\n%d test(s) failed\n' "$fail"; exit 1
fi
printf '\nall tests passed\n'
