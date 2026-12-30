#!/bin/bash
# Point production at the latest staged build for one phase+unit.
#
# 2026-07-11 rework: caskets are no longer listed in /etc/fstab (that had
# grown past 50 lines). The mount source of truth is the registry (live
# entries) plus config/static-mounts.tsv, materialized by
# scripts/casket-mounts.sh (run at boot by systemd/casket-mounts.service).
# A swap is therefore just: replace the mount in place, then transition the
# registry entry to live.
#
# Every phase mounts by a stable path (scripts/lib.sh mount_path_for), so a
# rebuild replaces the old content in place and the previous live entry is
# retired (file kept on disk for rollback until casket-cleanup.sh).
#
# Phase a used to be the exception: one casket and one mountpoint per z-stream
# PATCH (/srv/sources-ocp<patch>), swapped additively so older patches stayed
# live. Since #40 it is one per-minor casket at /srv/sources-ocp<minor> that
# carries every collected patch as by-ocp/<patch>/ (casket-build.sh merges the
# new patch into it). The first per-minor swap of a minor therefore retires
# the per-patch entries it absorbed, which live on OTHER mountpoints; those
# are listed in the plan as unmount_paths and unmounted after the registry
# update (casket-mounts.sh would also drop them, at the next reconcile).
#
# Staleness guard (2026-09-25): the staged entry picked is simply the one with
# the highest entry_id, and nothing used to compare it with live. A staged
# build left behind by an earlier run is therefore swapped in as a silent
# DOWNGRADE -- 8 b-operand entries from 08-15..08-21 sat staged behind a live
# 08-29..09-01 build until they were retired by hand on 2026-09-23. When the
# swap REPLACES a mount (same mount_path as live), a staged build older than
# live is refused, dry-run included, unless --allow-older is given for a
# deliberate rollback.
#
# Plan manifests (2026-12, #23): the reviewed transition is bound by a plan
# file instead of the old --entry-id / --approval-token pins, which captured
# only the staged entry. The plan records the staged entry (with the artifact's
# size+mtime), the live entry it replaces, the mountpoint and whether it is a
# remount or a new mount, the entries --apply will retire, and --allow-older.
# --apply-plan takes the registry lock, recomputes that same plan from current
# state, and refuses unless it is identical; the lock is held through the mount
# and the registry transitions, so nothing can change in between. A bare
# --apply (no plan) is refused unless --unpinned says so explicitly.
#
#   casket-swap.sh --phase b --unit 4.20 --plan-out /tmp/swap-b-4.20.json    # review
#   sudo casket-swap.sh --apply-plan /tmp/swap-b-4.20.json                    # apply exactly that
#
# Usage: casket-swap.sh --phase a|a-rpm|b|b-operand --unit UNIT [--allow-older] [--plan-out FILE]
#        casket-swap.sh --apply-plan FILE
#        casket-swap.sh --phase ... --unit ... --apply --unpinned [--allow-older]
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
# shellcheck source=lib-plan.sh
source "$SCRIPT_DIR/lib-plan.sh"
set +e +o pipefail   # we do our own error handling below; don't abort mid-loop

USAGE="casket-swap.sh --phase a|a-rpm|b|b-operand --unit UNIT [--allow-older] [--plan-out FILE] | --apply-plan FILE | --apply --unpinned"
PHASE=""; UNIT=""; APPLY=0; ALLOW_OLDER=0; UNPINNED=0; PLAN_OUT=""; APPLY_PLAN=""
while (( $# )); do
    case "$1" in
        --phase) PHASE="$2"; shift 2 ;;
        --unit)  UNIT="$2";  shift 2 ;;
        --plan-out) PLAN_OUT="$2"; shift 2 ;;
        --apply-plan) APPLY_PLAN="$2"; APPLY=1; shift 2 ;;
        --apply) APPLY=1;    shift ;;
        --unpinned) UNPINNED=1; shift ;;
        --allow-older) ALLOW_OLDER=1; shift ;;
        --entry-id|--approval-token)
            die "$1 was replaced by plan manifests: dry-run with --plan-out FILE, then --apply-plan FILE" ;;
        -h|--help) echo "$USAGE"; exit 0 ;;
        *) die "unknown arg: $1" ;;
    esac
done
require_cmd python3 jq mountpoint sha256sum stat flock

[[ -n "$PLAN_OUT" && $APPLY -eq 1 ]] && die "--plan-out is for the dry-run; apply the written plan with --apply-plan"
[[ -n "$APPLY_PLAN" && $UNPINNED -eq 1 ]] && die "--unpinned and --apply-plan are mutually exclusive"
if (( APPLY )) && [[ -z "$APPLY_PLAN" ]] && (( ! UNPINNED )); then
    die "--apply needs a reviewed plan: dry-run with --plan-out FILE, then --apply-plan FILE (or pass --unpinned to apply whatever is current)"
fi

PLANNED=""
if [[ -n "$APPLY_PLAN" ]]; then
    PLANNED=$(plan_load "$APPLY_PLAN" casket-swap) || exit 1
    p_phase=$(jq -r .phase <<<"$PLANNED"); p_unit=$(jq -r .unit <<<"$PLANNED")
    [[ -z "$PHASE" || "$PHASE" == "$p_phase" ]] || die "--phase $PHASE does not match the plan ($p_phase)"
    [[ -z "$UNIT"  || "$UNIT"  == "$p_unit"  ]] || die "--unit $UNIT does not match the plan ($p_unit)"
    PHASE="$p_phase"; UNIT="$p_unit"
    # --allow-older is part of what was reviewed; it comes from the plan.
    (( ALLOW_OLDER )) && [[ $(jq -r .allow_older <<<"$PLANNED") != true ]] \
        && die "--allow-older was not part of the reviewed plan; re-run the dry-run with it"
    [[ $(jq -r .allow_older <<<"$PLANNED") == true ]] && ALLOW_OLDER=1
fi
case "$PHASE" in a|a-rpm|b|b-operand) ;; *) die "--phase required: a|a-rpm|b|b-operand" ;; esac
[[ -n "$UNIT" ]] || die "--unit required"

if (( APPLY )) && [[ $EUID -ne 0 ]]; then
    die "--apply mounts/unmounts; re-run with sudo"
fi
# Hold the registry lock from the first read to the last transition: every
# precondition checked below stays true through the mount and the updates.
(( APPLY )) && registry_lock_acquire

STAGED_JSON=$(python3 "$REGISTRY_PY" get --phase "$PHASE" --unit "$UNIT" --status staged 2>/dev/null)
[[ -n "$STAGED_JSON" ]] || die "no staged build for ${PHASE}-${UNIT}; run casket-build.sh --phase $PHASE --unit $UNIT --apply first"
STAGED_ENTRY_ID=$(echo "$STAGED_JSON" | jq -r '.entry_id')
STAGED_ARTIFACT=$(echo "$STAGED_JSON" | jq -r '.artifact_path')
STAGED_MOUNT=$(echo "$STAGED_JSON" | jq -r '.mount_path')
STAGED_BUILT=$(echo "$STAGED_JSON" | jq -r '.built_at // empty')
[[ -s "$STAGED_ARTIFACT" ]] || die "staged artifact missing on disk: $STAGED_ARTIFACT"
# A phase-a build staged before #40 is one per-patch casket. Swapped as a
# replacement it would retire and unmount every other live patch of the minor.
if [[ "$PHASE" == a && "$STAGED_MOUNT" != "$(mount_path_for a "$UNIT")" ]]; then
    die "staged entry_id=$STAGED_ENTRY_ID is a per-patch phase-a build ($STAGED_MOUNT), from before the per-minor layout; retire it (registry.py transition --entry-id $STAGED_ENTRY_ID --to retired) and rebuild with casket-build.sh --phase a --unit $UNIT --apply"
fi

LIVE_JSON=$(python3 "$REGISTRY_PY" get --phase "$PHASE" --unit "$UNIT" --status live 2>/dev/null)
LIVE_ARTIFACT=""; LIVE_MOUNT=""; LIVE_BUILT=""
if [[ -n "$LIVE_JSON" ]]; then
    LIVE_ARTIFACT=$(echo "$LIVE_JSON" | jq -r '.artifact_path')
    LIVE_MOUNT=$(echo "$LIVE_JSON" | jq -r '.mount_path')
    LIVE_BUILT=$(echo "$LIVE_JSON" | jq -r '.built_at // empty')
fi

# Other staged entries for this unit are never swapped (the highest entry_id
# wins), so they only ever accumulate. For the replace-in-place phases they are
# superseded builds of the same mount and --apply retires them (2026-11-11: the
# auto-update had left 8 such b-operand entries behind, each a 12-15G casket
# that casket-cleanup.sh could not reclaim while it stayed "staged").
OTHER_STAGED=$(python3 "$REGISTRY_PY" list --phase "$PHASE" --unit "$UNIT" --status staged 2>/dev/null \
    | awk -F'\t' -v keep="$STAGED_ENTRY_ID" 'NR>1 && $1!=keep {print $1}' | paste -sd' ')

run() {
    echo "+ $*"
    if (( APPLY )); then
        "$@" || return $?
    fi
}

echo "unit:     ${PHASE}-${UNIT}"
echo "entry_id: $STAGED_ENTRY_ID"
echo "mount:    $STAGED_MOUNT"
echo "current:  ${LIVE_ARTIFACT:-<none live yet>}${LIVE_BUILT:+  (built $LIVE_BUILT)}"
echo "new:      $STAGED_ARTIFACT${STAGED_BUILT:+  (built $STAGED_BUILT)}"
if [[ -n "$OTHER_STAGED" ]]; then
    echo "superseded: older staged entries $OTHER_STAGED will be retired"
fi

# ISO-8601 UTC strings compare correctly as strings.
if [[ -n "$LIVE_BUILT" && -n "$STAGED_BUILT" && "$LIVE_MOUNT" == "$STAGED_MOUNT" \
      && "$STAGED_BUILT" < "$LIVE_BUILT" ]]; then
    if (( ALLOW_OLDER )); then
        log "WARNING: staged build is OLDER than live -- proceeding because of --allow-older"
    else
        die "staged entry_id=$STAGED_ENTRY_ID (built $STAGED_BUILT) is OLDER than live (built $LIVE_BUILT); swapping it would downgrade $STAGED_MOUNT. Retire it (registry.py transition --entry-id $STAGED_ENTRY_ID --to retired), or pass --allow-older for a deliberate rollback"
    fi
fi

# The complete transition --apply would perform: retire every live entry of
# the unit (transition --retire-previous) plus the superseded staged ones, and
# unmount the retired live entries that sit on another mountpoint (phase a's
# per-patch mounts absorbed by a per-minor casket).
# A failed read must not pass for "nothing live": --retire-previous would
# still retire every live entry, unreviewed.
ALL_LIVE_JSON=$(python3 "$REGISTRY_PY" list --phase "$PHASE" --unit "$UNIT" --status live --json) \
    || die "could not read the live entries of ${PHASE}-${UNIT} from the registry"
ALL_LIVE_IDS=$(jq -r '.[].entry_id' <<<"$ALL_LIVE_JSON" | paste -sd' ')
RETIRE_IDS="$ALL_LIVE_IDS $OTHER_STAGED"
UNMOUNT_PATHS=$(jq -c --arg keep "$STAGED_MOUNT" \
    '[.[].mount_path | select(. != null and . != "" and . != $keep)] | unique' <<<"$ALL_LIVE_JSON")
if [[ "$UNMOUNT_PATHS" != "[]" ]]; then
    echo "absorbed: live entries on other mountpoints are retired and unmounted: $(jq -r 'join(" ")' <<<"$UNMOUNT_PATHS")"
fi
MOUNT_ACTION=add
mountpoint -q "$STAGED_MOUNT" 2>/dev/null && MOUNT_ACTION=remount
CURRENT_PLAN=$(jq -n -S -c \
    --argjson version "$PLAN_VERSION" \
    --arg phase "$PHASE" --arg unit "$UNIT" \
    --argjson staged "$(jq -c '{entry_id, artifact_path, built_at, fingerprint, status}' <<<"$STAGED_JSON")" \
    --argjson staged_stat "$(artifact_stat "$STAGED_ARTIFACT")" \
    --argjson live "$( [[ -n "$LIVE_JSON" ]] && jq -c '{entry_id, artifact_path, built_at, mount_path}' <<<"$LIVE_JSON" || echo null)" \
    --arg mount_path "$STAGED_MOUNT" --arg mount_action "$MOUNT_ACTION" \
    --arg retire "$RETIRE_IDS" \
    --argjson unmount "$UNMOUNT_PATHS" \
    --argjson allow_older "$( (( ALLOW_OLDER )) && echo true || echo false)" \
    '{kind: "casket-swap", version: $version, phase: $phase, unit: $unit,
      staged: ($staged + {stat: $staged_stat}), live: $live,
      mount_path: $mount_path, mount_action: $mount_action,
      retire_entry_ids: ($retire | split(" ") | map(select(length > 0) | tonumber) | unique),
      unmount_paths: $unmount,
      allow_older: $allow_older}')
echo "plan_id:  $(plan_id_of "$CURRENT_PLAN")"

if [[ -n "$PLAN_OUT" ]]; then
    plan_write "$PLAN_OUT" "$CURRENT_PLAN" >/dev/null || exit 1
    echo "plan:     written to $PLAN_OUT -- review it, then: sudo $0 --apply-plan $PLAN_OUT"
fi
if [[ -n "$APPLY_PLAN" ]]; then
    plan_require_match "$PLANNED" "$CURRENT_PLAN" "$APPLY_PLAN"
    log "plan $APPLY_PLAN matches current state (plan_id $(plan_id_of "$CURRENT_PLAN"))"
fi

# 1. Replace the mount in place (no fstab involved).
if mountpoint -q "$STAGED_MOUNT" 2>/dev/null; then
    echo "SWAP: remount $STAGED_MOUNT"
    run umount "$STAGED_MOUNT" || { echo "  busy -> umount -l"; run umount -l "$STAGED_MOUNT"; }
else
    echo "ADD: new mountpoint $STAGED_MOUNT"
    run mkdir -p "$STAGED_MOUNT"
fi
run mount -o loop,ro "$STAGED_ARTIFACT" "$STAGED_MOUNT"

# 2. Verify, then make it official in the registry.
if (( APPLY )); then
    if ! mountpoint -q "$STAGED_MOUNT"; then
        die "$STAGED_MOUNT not mounted after swap -- registry left untouched, investigate before re-running"
    fi
    RETIRE_FLAG=(--retire-previous)
    python3 "$REGISTRY_PY" transition --entry-id "$STAGED_ENTRY_ID" --to live --expect-status staged \
        --mount-path "$STAGED_MOUNT" "${RETIRE_FLAG[@]}" \
        || die "registry transition of entry_id=$STAGED_ENTRY_ID failed AFTER $STAGED_MOUNT was remounted -- registry and mounts now disagree, fix by hand"
    # Only claim a retirement that happened: a unit's first swap has no live
    # entry, and printing "(previous live retired)" there sent the operator
    # looking for an entry that never existed (b-5.0, 2026-11-11).
    retired_note=""
    [[ -n "$LIVE_ARTIFACT" ]] && retired_note=" (previous live retired)"
    log "registry: entry_id=$STAGED_ENTRY_ID -> live$retired_note"
    if [[ -n "$OTHER_STAGED" ]]; then
        for id in $OTHER_STAGED; do
            if python3 "$REGISTRY_PY" transition --entry-id "$id" --to retired --expect-status staged >/dev/null; then
                log "registry: entry_id=$id -> retired (superseded staged build)"
            else
                log "WARN: could not retire superseded staged entry_id=$id"
            fi
        done
    fi
    # Retired now, so casket-mounts.sh would drop them too; unmount here so
    # readers stop seeing them right away. A busy mount detaches lazily.
    while IFS= read -r mp; do
        [[ -n "$mp" ]] || continue
        mountpoint -q "$mp" 2>/dev/null || continue
        if umount "$mp" 2>/dev/null || umount -l "$mp"; then
            log "unmounted absorbed $mp"
        else
            log "WARN: could not unmount $mp (casket-mounts.sh --apply will retry)"
        fi
    done < <(jq -r '.[]' <<<"$UNMOUNT_PATHS")
    log "reboot persistence comes from systemd/casket-mounts.service (casket-mounts.sh --apply)"
else
    echo "(dry-run; write a plan with --plan-out FILE, then sudo ... --apply-plan FILE to remount + update registry)"
fi
