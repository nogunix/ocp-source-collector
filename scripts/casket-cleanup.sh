#!/bin/bash
# List (and, with --apply, delete) retired casket artifacts older than a
# retention window. Retired = casket-swap.sh already moved production off
# them; they're rollback insurance only. Dry-run by default.
#
# Usage: casket-cleanup.sh [--older-than-days N] [--entry-ids ID[,ID...]] [--approval-token TOKEN] [--apply]
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
set +e +o pipefail

DAYS=14; APPLY=0; EXPECT_IDS=""; EXPECT_SET=0; EXPECT_TOKEN=""
while (( $# )); do
    case "$1" in
        --older-than-days) DAYS="$2"; shift 2 ;;
        --entry-ids) EXPECT_IDS="$2"; EXPECT_SET=1; shift 2 ;;
        --approval-token) EXPECT_TOKEN="$2"; shift 2 ;;
        --apply) APPLY=1; shift ;;
        -h|--help) echo "casket-cleanup.sh [--older-than-days N] [--entry-ids ID[,ID...]] [--approval-token TOKEN] [--apply]"; exit 0 ;;
        *) die "unknown arg: $1" ;;
    esac
done
require_cmd python3 jq date du sort paste tr sha256sum flock

if (( APPLY )); then
    LOCK_FILE="$CASKET_WORK/state/auto-update.lock"
    mkdir -p "$(dirname "$LOCK_FILE")"
    exec 8>"$LOCK_FILE"
    flock -n 8 || die "another build or auto-update holds $LOCK_FILE; exiting"
fi

CUTOFF=$(date -u -d "-${DAYS} days" +%Y-%m-%dT%H:%M:%SZ)
log "retention: $DAYS days (cutoff $CUTOFF)"

CAND_IDS=()
CAND_PATHS=()
CAND_TOKENS=()
CAND_LINES=()
while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue
    retired_at=$(echo "$entry" | jq -r '.retired_at // empty')
    [[ -n "$retired_at" ]] || continue
    [[ "$retired_at" < "$CUTOFF" ]] || continue
    entry_id=$(echo "$entry" | jq -r '.entry_id')
    id=$(echo "$entry" | jq -r '.id')
    path=$(echo "$entry" | jq -r '.artifact_path')
    size="(missing)"
    [[ -e "$path" ]] && size=$(du -h "$path" 2>/dev/null | awk '{print $1}')
    CAND_IDS+=("$entry_id")
    CAND_PATHS+=("$path")
    CAND_TOKENS+=("${entry_id}:${path}:${retired_at}")
    CAND_LINES+=("entry_id=$entry_id id=$id retired_at=$retired_at size=$size path=$path")
done < <(python3 "$REGISTRY_PY" list --status retired --json | jq -c '.[]')

ACTUAL_NORM=""
ACTUAL_TOKEN=""
if (( ${#CAND_IDS[@]} )); then
    ACTUAL_NORM=$(printf '%s\n' "${CAND_IDS[@]}" | sort -nu | paste -sd,)
    ACTUAL_TOKEN=$(printf '%s\n' "${CAND_TOKENS[@]}" | LC_ALL=C sort | sha256sum | cut -c1-12)
fi

if (( EXPECT_SET )); then
    EXPECT_NORM=$(printf '%s\n' "$EXPECT_IDS" | tr ',' '\n' | sed '/^$/d' | sort -nu | paste -sd,)
    if [[ "$ACTUAL_NORM" != "$EXPECT_NORM" ]]; then
        die "cleanup candidates changed (expected [$EXPECT_NORM], got [$ACTUAL_NORM]); re-run dry-run and re-approve"
    fi
fi

if [[ -n "$EXPECT_TOKEN" && "$ACTUAL_TOKEN" != "$EXPECT_TOKEN" ]]; then
    die "cleanup approval_token changed (expected $EXPECT_TOKEN, got $ACTUAL_TOKEN); re-run dry-run and re-approve"
fi

if (( ${#CAND_IDS[@]} == 0 )); then
    echo "nothing older than $DAYS days"
    exit 0
fi

for line in "${CAND_LINES[@]}"; do
    echo "$line"
done

if (( APPLY )); then
    for i in "${!CAND_IDS[@]}"; do
        entry_id="${CAND_IDS[$i]}"
        path="${CAND_PATHS[$i]}"
        rm -f "$path" && log "  deleted $path"
        python3 "$REGISTRY_PY" remove --entry-id "$entry_id" && log "  removed entry_id=$entry_id from registry"
    done
else
    echo "candidate entry_ids: $ACTUAL_NORM"
    echo "approval_token: $ACTUAL_TOKEN"
    echo "(dry-run; re-run with --apply to delete files + remove registry entries)"
fi
