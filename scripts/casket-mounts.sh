#!/bin/bash
# Reconcile the casket mounts (squashfs or erofs) under /srv against the
# desired state:
#   desired = state/registry.json entries with status=live
#           + config/static-mounts.tsv (caskets outside the registry: the two
#             RHEL caskets, catalog caskets, anything hand-managed)
#
# This replaces the old one-fstab-line-per-casket operation (which had grown
# past 50 lines): fstab no longer lists caskets at all; boot-time mounting is
# systemd/casket-mounts.service running this script with --apply.
#
# Actions per mountpoint (scope: /srv/sources-* only — never touches anything
# else):
#   missing            -> mount -o loop,ro <artifact> <mountpoint>
#   wrong backing file -> umount (lazy on busy) + mount the desired artifact
#   not desired        -> umount (a retired casket whose registry entry moved)
#
# Dry-run by default; --apply needs root. Idempotent.
#
# Usage: casket-mounts.sh [--apply]
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
set +e +o pipefail

APPLY=0
[[ "${1:-}" == "--apply" ]] && APPLY=1
[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && { echo "casket-mounts.sh [--apply]"; exit 0; }
require_cmd python3 jq awk losetup mountpoint
(( APPLY )) && [[ $EUID -ne 0 ]] && die "--apply mounts/unmounts; re-run with sudo"

STATIC_TSV="$CONFIG_DIR/static-mounts.tsv"

# --- desired state: mount_path -> artifact_path --------------------------
# The registry is read on its own and a failure is fatal. If the read ran inside
# the merged process substitution below, an unreadable registry would leave only
# the static rows: WANT would still be non-empty, and every registry-managed
# mount would fall into the "not desired" loop and get unmounted.
# A MISSING registry is different: registry.py reads it as empty and exits 0.
# A view-only host that uses only static-mounts.tsv legitimately has none, but
# so does a boot where state/ isn't mounted yet or CASKET_WORK is wrong. Mount
# the static rows either way, and never unmount on a missing registry.
REGISTRY_FILE="$CASKET_WORK/state/registry.json"
REGISTRY_MISSING=0
[[ -e "$REGISTRY_FILE" ]] || { REGISTRY_MISSING=1; log "WARN: $REGISTRY_FILE does not exist; mounting static entries only and unmounting nothing"; }
LIVE_JSON=$(python3 "$REGISTRY_PY" list --status live --json) \
    || die "cannot read the registry (registry.py list failed); refusing to reconcile mounts"
LIVE_ROWS=$(jq -r '.[] | select(.mount_path and .artifact_path) | "\(.artifact_path)\t\(.mount_path)"' <<<"$LIVE_JSON") \
    || die "registry list output is not valid JSON; refusing to reconcile mounts"
declare -A WANT
while IFS=$'\t' read -r artifact mnt; do
    [[ -z "$artifact" || "$artifact" == \#* || -z "$mnt" ]] && continue
    WANT["$mnt"]="$artifact"
done < <(
    [[ -n "$LIVE_ROWS" ]] && printf '%s\n' "$LIVE_ROWS"
    [[ -f "$STATIC_TSV" ]] && grep -vE '^[[:space:]]*(#|$)' "$STATIC_TSV"
)
[[ ${#WANT[@]} -gt 0 ]] || die "desired state is empty (registry unreadable and no $STATIC_TSV?) — refusing to unmount everything"

# --- current state: casket mounts under /srv/sources-* -------------------
# Both filesystems count: CASKET_FORMAT selects squashfs or erofs per build, so
# a fleet mid-migration carries each. Matching only squashfs would leave erofs
# caskets out of HAVE, and every run would then treat a mounted casket as
# missing and stack another mount on top of it.
declare -A HAVE
while read -r dev mnt fstype _; do
    [[ ( "$fstype" == "squashfs" || "$fstype" == "erofs" ) && "$mnt" == /srv/sources-* ]] || continue
    backing=$(losetup -nO BACK-FILE "$dev" 2>/dev/null | head -1 | awk '{$1=$1};1')
    HAVE["$mnt"]="${backing:-unknown}"
done < "${CASKET_PROC_MOUNTS:-/proc/mounts}"   # override: tests only

# `if`, not `(( APPLY )) && ...`: in a dry-run the latter returns 1, and every
# planned MOUNT/SWAP then set fail=1 and made the dry-run exit non-zero.
run() {
    echo "+ $*"
    if (( APPLY )); then "$@"; fi
}

n_ok=0 n_mount=0 n_remount=0 n_umount=0 fail=0
for mnt in "${!WANT[@]}"; do
    artifact="${WANT[$mnt]}"
    if [[ ! -s "$artifact" ]]; then
        echo "SKIP  $mnt (artifact missing on disk: $artifact)"; fail=1; continue
    fi
    if [[ -z "${HAVE[$mnt]:-}" ]]; then
        echo "MOUNT $mnt <- $artifact"
        run mkdir -p "$mnt"
        run mount -o loop,ro "$artifact" "$mnt" || fail=1
        n_mount=$((n_mount+1))
    elif [[ "${HAVE[$mnt]}" != "$artifact" ]]; then
        echo "SWAP  $mnt: ${HAVE[$mnt]} -> $artifact"
        run umount "$mnt" || run umount -l "$mnt"
        run mount -o loop,ro "$artifact" "$mnt" || fail=1
        n_remount=$((n_remount+1))
    else
        n_ok=$((n_ok+1))
    fi
done
for mnt in "${!HAVE[@]}"; do
    if [[ -z "${WANT[$mnt]:-}" ]]; then
        if (( REGISTRY_MISSING )); then
            echo "KEEP  $mnt (was ${HAVE[$mnt]}; not desired, but the registry is missing)"
            continue
        fi
        echo "UMOUNT $mnt (was ${HAVE[$mnt]}; no longer desired)"
        run umount "$mnt" || run umount -l "$mnt"
        n_umount=$((n_umount+1))
    fi
done

log "reconcile: ok=$n_ok mount=$n_mount swap=$n_remount umount=$n_umount$( ((APPLY)) || echo ' (dry-run)')"
exit "$fail"
