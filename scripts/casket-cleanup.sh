#!/bin/bash
# List (and, with --apply-plan, delete) retired casket artifacts older than a
# retention window. Retired = casket-swap.sh already moved production off
# them; they're rollback insurance only. Dry-run by default.
#
# Plan manifests (2026-12, #23): the dry-run can write the exact deletion set
# to a file (--plan-out). Each planned deletion pins the registry entry
# (entry_id, id, artifact_path, retired_at, status) and the file's size+mtime.
# --apply-plan takes the build lock and the registry lock, re-verifies EVERY
# planned deletion first, and deletes nothing unless all of them still match;
# it then deletes exactly that set -- entries that crossed the retention cutoff
# after the review are left for the next plan. A bare --apply (no plan) is
# refused unless --unpinned says so explicitly.
#
#   casket-cleanup.sh --plan-out /tmp/cleanup.json      # review
#   casket-cleanup.sh --apply-plan /tmp/cleanup.json    # delete exactly that
#
# Usage: casket-cleanup.sh [--older-than-days N] [--plan-out FILE]
#        casket-cleanup.sh --apply-plan FILE
#        casket-cleanup.sh [--older-than-days N] --apply --unpinned
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
# shellcheck source=lib-plan.sh
source "$SCRIPT_DIR/lib-plan.sh"
set +e +o pipefail

USAGE="casket-cleanup.sh [--older-than-days N] [--plan-out FILE] | --apply-plan FILE | [--older-than-days N] --apply --unpinned"
DAYS=14; APPLY=0; UNPINNED=0; PLAN_OUT=""; APPLY_PLAN=""
while (( $# )); do
    case "$1" in
        --older-than-days) DAYS="$2"; shift 2 ;;
        --plan-out) PLAN_OUT="$2"; shift 2 ;;
        --apply-plan) APPLY_PLAN="$2"; APPLY=1; shift 2 ;;
        --apply) APPLY=1; shift ;;
        --unpinned) UNPINNED=1; shift ;;
        --entry-ids|--approval-token)
            die "$1 was replaced by plan manifests: dry-run with --plan-out FILE, then --apply-plan FILE" ;;
        -h|--help) echo "$USAGE"; exit 0 ;;
        *) die "unknown arg: $1" ;;
    esac
done
require_cmd python3 jq date du sort paste sha256sum stat flock
[[ "$DAYS" =~ ^[0-9]+$ ]] || die "--older-than-days needs a non-negative integer, got '$DAYS'"

[[ -n "$PLAN_OUT" && $APPLY -eq 1 ]] && die "--plan-out is for the dry-run; apply the written plan with --apply-plan"
[[ -n "$APPLY_PLAN" && $UNPINNED -eq 1 ]] && die "--unpinned and --apply-plan are mutually exclusive"
if (( APPLY )) && [[ -z "$APPLY_PLAN" ]] && (( ! UNPINNED )); then
    die "--apply needs a reviewed plan: dry-run with --plan-out FILE, then --apply-plan FILE (or pass --unpinned to delete whatever is current)"
fi

if (( APPLY )); then
    LOCK_FILE="$CASKET_WORK/state/auto-update.lock"
    mkdir -p "$(dirname "$LOCK_FILE")"
    exec 8>"$LOCK_FILE"
    flock -n 8 || die "another build or auto-update holds $LOCK_FILE; exiting"
    registry_lock_acquire
fi

# deletion_json ENTRY_JSON — the pinned form of one deletion.
deletion_json() {
    local path
    path=$(jq -r '.artifact_path' <<<"$1")
    jq -S -c --argjson stat "$(artifact_stat "$path")" \
        '{entry_id, id, artifact_path, retired_at, status} + {stat: $stat}' <<<"$1"
}

# active_users_of PATH — entry_ids of non-retired (staged/live) entries whose
# artifact_path is PATH. A same-day rebuild once could overwrite a casket in
# place, leaving a retired and a live entry on one file; deleting the retired
# one's artifact would then delete the live casket. Fails (non-zero) when the
# registry can't be read, so callers treat "unknown" as "in use".
# Paths are compared resolved: the registry stores whatever spelling the
# packager was given (--outdir /out vs /out/.), so the same file can appear
# under two different strings.
active_users_of() {
    local rows want id p users=()
    rows=$(python3 "$REGISTRY_PY" list --json) || return 1
    want=$(realpath -m -- "$1")
    while IFS=$'\t' read -r id p; do
        [[ -n "$id" && "$(realpath -m -- "$p")" == "$want" ]] && users+=("$id")
    done < <(jq -r '.[] | select(.status != "retired" and .artifact_path) | "\(.entry_id)\t\(.artifact_path)"' <<<"$rows")
    (IFS=,; printf '%s\n' "${users[*]}")
}

delete_one() {   # delete_one ENTRY_ID PATH
    local users
    if ! users=$(active_users_of "$2"); then
        log "WARN: registry unreadable; not deleting $2 (entry_id=$1)"
        return 1
    fi
    if [[ -n "$users" ]]; then
        log "WARN: $2 is still the artifact of non-retired entry_id(s) $users; not deleting it (entry_id=$1 kept)"
        return 1
    fi
    if rm -f -- "$2"; then
        log "  deleted $2"
    else
        log "WARN: could not delete $2 -- registry entry_id=$1 kept"
        return 1
    fi
    python3 "$REGISTRY_PY" remove --entry-id "$1" --expect-status retired \
        && log "  removed entry_id=$1 from registry"
}

# ---------------------------------------------------------------- apply-plan
if [[ -n "$APPLY_PLAN" ]]; then
    PLANNED=$(plan_load "$APPLY_PLAN" casket-cleanup) || exit 1
    mapfile -t PLANNED_DELS < <(jq -c '.deletions[]' <<<"$PLANNED")
    (( ${#PLANNED_DELS[@]} )) || { echo "plan has no deletions; nothing to do"; exit 0; }
    # Verify all preconditions before the first deletion.
    problems=()
    for d in "${PLANNED_DELS[@]}"; do
        eid=$(jq -r .entry_id <<<"$d")
        cur=$(python3 "$REGISTRY_PY" get --entry-id "$eid" 2>/dev/null)
        if [[ -z "$cur" ]]; then
            problems+=("entry_id=$eid no longer in the registry")
            continue
        fi
        now=$(deletion_json "$cur")
        [[ "$now" == "$(jq -S -c . <<<"$d")" ]] \
            || problems+=("entry_id=$eid changed: planned $(jq -S -c . <<<"$d") current $now")
        dpath=$(jq -r .artifact_path <<<"$d")
        if ! users=$(active_users_of "$dpath"); then
            problems+=("entry_id=$eid: registry unreadable while checking $dpath")
        elif [[ -n "$users" ]]; then
            problems+=("entry_id=$eid: $dpath is still the artifact of non-retired entry_id(s) $users")
        fi
    done
    if (( ${#problems[@]} )); then
        for p in "${problems[@]}"; do log "  $p"; done
        die "refusing to apply a stale plan (nothing deleted); re-run the dry-run with --plan-out and re-approve"
    fi
    log "plan $APPLY_PLAN matches current state (plan_id $(jq -r .plan_id <<<"$PLANNED")); deleting ${#PLANNED_DELS[@]} artifact(s)"
    rc=0
    for d in "${PLANNED_DELS[@]}"; do
        delete_one "$(jq -r .entry_id <<<"$d")" "$(jq -r .artifact_path <<<"$d")" || rc=1
    done
    exit $rc
fi

# ------------------------------------------------------- dry-run / unpinned
CUTOFF=$(date -u -d "-${DAYS} days" +%Y-%m-%dT%H:%M:%SZ)
log "retention: $DAYS days (cutoff $CUTOFF)"

DELS=()
while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue
    retired_at=$(echo "$entry" | jq -r '.retired_at // empty')
    [[ -n "$retired_at" ]] || continue
    [[ "$retired_at" < "$CUTOFF" ]] || continue
    path=$(jq -r '.artifact_path' <<<"$entry")
    users=$(active_users_of "$path") || die "registry unreadable while checking $path"
    if [[ -n "$users" ]]; then
        log "SKIP entry_id=$(jq -r .entry_id <<<"$entry"): $path is still the artifact of non-retired entry_id(s) $users"
        continue
    fi
    DELS+=("$(deletion_json "$entry")")
done < <(python3 "$REGISTRY_PY" list --status retired --json | jq -c '.[]')

if (( ${#DELS[@]} == 0 )); then
    echo "nothing older than $DAYS days"
    exit 0
fi

for d in "${DELS[@]}"; do
    path=$(jq -r .artifact_path <<<"$d")
    size="(missing)"
    [[ -e "$path" ]] && size=$(du -h "$path" 2>/dev/null | awk '{print $1}')
    jq -r --arg size "$size" '"entry_id=\(.entry_id) id=\(.id) retired_at=\(.retired_at) size=\($size) path=\(.artifact_path)"' <<<"$d"
done

if (( APPLY )); then
    rc=0
    for d in "${DELS[@]}"; do
        delete_one "$(jq -r .entry_id <<<"$d")" "$(jq -r .artifact_path <<<"$d")" || rc=1
    done
    exit $rc
fi

PLAN=$(printf '%s\n' "${DELS[@]}" | jq -S -s -c \
    --argjson version "$PLAN_VERSION" --argjson days "$DAYS" --arg cutoff "$CUTOFF" \
    '{kind: "casket-cleanup", version: $version, older_than_days: $days, cutoff: $cutoff,
      deletions: sort_by(.entry_id)}')
echo "candidate entry_ids: $(jq -r '[.deletions[].entry_id] | map(tostring) | join(",")' <<<"$PLAN")"
echo "plan_id: $(plan_id_of "$PLAN")"
if [[ -n "$PLAN_OUT" ]]; then
    plan_write "$PLAN_OUT" "$PLAN" >/dev/null || exit 1
    echo "plan: written to $PLAN_OUT -- review it, then: $0 --apply-plan $PLAN_OUT"
else
    echo "(dry-run; write a plan with --plan-out FILE, then --apply-plan FILE to delete files + remove registry entries)"
fi
