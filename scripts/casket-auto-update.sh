#!/bin/bash
# Unattended freshness-driven rebuild: for every enabled phase/unit, compare
# the current upstream fingerprint against the registry and, when it moved,
# run casket-build.sh --apply to stage a fresh casket. The production swap
# stays human-gated (casket-swap.sh --apply) per the boundary documented in
# docs/operations.md — this script never touches fstab or mounts.
#
# Designed to run from the casket-auto-update.timer systemd user unit (see
# systemd/ in the repo). Also fine to run by hand.
#
# Cadence (--min-interval-days N): the timer wakes weekly, but since 2026-09-12
# production only wants a run every 3 weeks, and systemd OnCalendar cannot say
# "every 3rd week". So the unit passes --min-interval-days 18 and the run skips
# itself (exit 0, one journal line) unless that long has passed since the last
# COMPLETED apply run started, recorded in state/auto-update.last-run. Stamping
# at completion with the run's start time is deliberate: a run killed by
# TimeoutStartSec leaves no stamp and is retried at the next weekly wake, while
# a long completed run (~21h for a+b, ~55h for b-operand) won't push the 3-week
# interval past the 21-day Friday mark (e.g. 20d 3h < 21d caused a skip on
# 2026-11-20). Passing 18 gives 14d (week 2) < 18 <= 21d minus jitter/runtime.
# --force bypasses the guard for a manual `systemctl --user start`.
#
# Split runs (--phases LIST --state NAME): since 2026-10, b-operand runs from
# its own unit (casket-auto-update-operand.service) so it gets its own
# TimeoutStartSec. b-operand alone takes 5-8.5h/minor, 60h+ for 9 minors, and
# A+B on top no longer fit one 72h budget. --phases narrows the run to those
# phases (still only ones enabled in config/auto-update-phases.txt), and
# --state NAME gives it its own state/NAME.{last-run,status} so each split
# run keeps its own cadence. The lock stays shared: registry.py now locks its
# own writes (#18), but two builds still must not run side by side (stage
# trees, disk budget), so the split runs keep serializing on one lock.
#
# Skip logic (why we don't rebuild in a loop while waiting for the swap):
#   current == live fingerprint    -> fresh, nothing to do
#   current == staged fingerprint  -> already built, awaiting human swap
#   otherwise                      -> build + register staged
#
# Enabled phases come from config/auto-update-phases.txt (one per line).
# a-rpm is intentionally not automatable: collection (phase-a-rpm-collect.sh,
# container-based, entitled via ~/.config/casket/rhsm.env) writes a dated
# srpms-<date>/ that a human merges with the other SRPM streams -- see
# docs/a-rpm-collection.md.
#
# Output: journald via stdout (systemd captures it) + a one-line-per-unit
# summary in state/auto-update.status for quick "what's pending" checks.
# Exit: non-zero if any build failed or any fingerprint was unreachable
# (so the systemd unit shows as failed and is visible in systemctl).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
# shellcheck source=lib-fingerprint.sh
source "$SCRIPT_DIR/lib-fingerprint.sh"
# shellcheck source=lib-freshness.sh
source "$SCRIPT_DIR/lib-freshness.sh"   # interval_elapsed (cadence guard)
set +e +o pipefail

require_cmd curl awk jq oc sha256sum python3 flock

# collect-submodules.py reads the pinned submodule commit from the GitHub
# trees API (mode 160000); nothing else exposes it. Unauthenticated that API
# allows 60 requests/hour while a single operators casket needs ~70, so
# without a token the run does not FAIL -- it quietly falls back to
# .gitmodules branch heads and records every row exact=0 (APPROX), which is
# worse than failing because it looks like success.
#
# ensure_github_token (lib.sh) prefers an exported token and otherwise borrows
# the gh CLI's credential; a user unit runs as the invoking user, so
# ~/.config/gh is readable and gh is on the unit's PATH. casket-build.sh
# refuses --apply without a token, so a lost credential now fails the builds
# instead of staging branch-head submodules.
if ! ensure_github_token; then
    log "WARNING: no GITHUB_TOKEN/GH_TOKEN and no usable gh credential —"
    log "WARNING:   casket-build.sh will refuse a/b/b-operand builds (gh auth login to fix)"
fi

DRY=1
MIN_INTERVAL_DAYS=0
FORCE=0
ONLY_PHASES=""
STATE_NAME=auto-update
while (( $# )); do
    case "$1" in
        --apply) DRY=0; shift ;;
        --min-interval-days) MIN_INTERVAL_DAYS="${2:-}"; shift 2 ;;
        --force) FORCE=1; shift ;;
        --phases) ONLY_PHASES="${2:-}"; shift 2 ;;
        --state) STATE_NAME="${2:-}"; shift 2 ;;
        -h|--help)
            echo "casket-auto-update.sh [--apply] [--min-interval-days N] [--force] [--phases LIST] [--state NAME]"
            echo "  default: dry-run, report only"
            echo "  --min-interval-days N  skip unless N days since last completed apply run started"
            echo "  --force                ignore --min-interval-days"
            echo "  --phases LIST          comma-separated subset of config/auto-update-phases.txt"
            echo "  --state NAME           state/NAME.{last-run,status} (default: auto-update)"
            exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done

PHASES_FILE="$CONFIG_DIR/auto-update-phases.txt"
[[ "$STATE_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "bad --state name: $STATE_NAME"
# A misspelt --phases entry would otherwise match nothing and "succeed".
IFS=, read -ra _sel <<< "$ONLY_PHASES"
for p in "${_sel[@]}"; do
    case "$p" in a|b|b-operand|a-rpm) ;; *) die "unknown phase in --phases: $p" ;; esac
done
STATUS_FILE="$CASKET_WORK/state/$STATE_NAME.status"
STAMP_FILE="$CASKET_WORK/state/$STATE_NAME.last-run"
LOCK_FILE="$CASKET_WORK/state/auto-update.lock"
[[ -f "$PHASES_FILE" ]] || die "missing $PHASES_FILE"

# Serialize whole runs: a second timer firing (or a manual run) while builds
# are still going must wait, not interleave with a half-written registry.
exec 9>"$LOCK_FILE"
flock -n 9 || { log "another auto-update run holds $LOCK_FILE; exiting"; exit 0; }
export CASKET_AUTO_UPDATE_LOCKED=1

# Cadence guard. Only a real (--apply) run is rate-limited: a dry-run costs
# nothing but fingerprint fetches and is the documented way to ask "what would
# it build?" at any time. Record RUN_START so completion stamps when this cycle
# began rather than when it ended.
RUN_START=$(date -u +%s)
if (( ! DRY && ! FORCE )); then
    last=$(stat -c %Y "$STAMP_FILE" 2>/dev/null) || last=0
    last=${last:-0}
    if ! interval_elapsed "$last" "$RUN_START" "$MIN_INTERVAL_DAYS"; then
        log "skipping: last completed run was $(( (RUN_START - last) / 86400 ))d ago," \
            "below --min-interval-days $MIN_INTERVAL_DAYS (--force to override)"
        exit 0
    fi
fi

FAIL=0
SUMMARY=""

registry_fp() {
    # registry_fp <phase> <unit> <status>
    python3 "$REGISTRY_PY" get --phase "$1" --unit "$2" --status "$3" 2>/dev/null \
        | jq -r '.fingerprint // empty'
}

note() {
    # note <phase> <unit> <verdict> <detail>
    log "$1/$2: $3 ($4)"
    SUMMARY+="$(printf '%-10s %-8s %-14s %s' "$1" "$2" "$3" "$4")"$'\n'
}

process_unit() {
    local phase="$1" unit="$2" current="$3"
    if [[ -z "$current" ]]; then
        note "$phase" "$unit" UNREACHABLE "fingerprint fetch failed"; FAIL=1; return
    fi
    local live staged
    live=$(registry_fp "$phase" "$unit" live)
    staged=$(registry_fp "$phase" "$unit" staged)
    if [[ "$current" == "$live" ]]; then
        note "$phase" "$unit" fresh "live=$live"; return
    fi
    if [[ "$current" == "$staged" ]]; then
        note "$phase" "$unit" awaiting-swap "staged=$staged; run casket-swap.sh --phase $phase --unit $unit --plan-out FILE, then sudo casket-swap.sh --apply-plan FILE"; return
    fi
    if (( DRY )); then
        note "$phase" "$unit" would-build "current=$current live=${live:-<none>} (dry-run)"; return
    fi
    log "$phase/$unit: stale (current=$current live=${live:-<none>}) -> building"
    if "$SCRIPT_DIR/casket-build.sh" --phase "$phase" --unit "$unit" --apply; then
        note "$phase" "$unit" built "staged $current; awaiting swap"
    else
        note "$phase" "$unit" BUILD-FAILED "see journal"; FAIL=1
    fi
}

phase_selected() {
    [[ -z "$ONLY_PHASES" ]] || [[ ",$ONLY_PHASES," == *",$1,"* ]]
}

while IFS= read -r phase; do
    phase_selected "$phase" || continue
    case "$phase" in
        a)
            while IFS= read -r minor; do
                process_unit a "$minor" "$(fetch_patch "$minor")"
            done < <(read_units "$CONFIG_DIR/minors.txt") ;;
        b|b-operand)
            while IFS= read -r minor; do
                process_unit "$phase" "$minor" "$(fetch_catalog_digest "$minor")"
            done < <(read_units "$CONFIG_DIR/minors.txt") ;;
        a-rpm)
            # Check-only: never auto-build (collect + merge are manual steps).
            current=$(phase_a_rpm_fingerprint)
            # Empty = a minor's patch could not be fetched. Without this it fell
            # through to "fresh" (and before that, hashed "<minor>:" into a
            # bogus manual-needed).
            if [[ -z "$current" ]]; then
                note a-rpm all UNREACHABLE "fingerprint fetch failed"; FAIL=1; continue
            fi
            live=$(registry_fp a-rpm all live)
            if [[ -n "$current" && "$current" != "$live" ]]; then
                note a-rpm all manual-needed "run the A-rpm pipeline by hand (docs/a-rpm-collection.md)"
            else
                note a-rpm all fresh "live=${live:-<none>}"
            fi ;;
        *) die "unknown phase in $PHASES_FILE: $phase" ;;
    esac
done < <(read_units "$PHASES_FILE")

{
    echo "# casket-auto-update run $(date -Is)"
    printf '%s' "$SUMMARY"
} > "$STATUS_FILE"
log "summary written to $STATUS_FILE"

# Stamp a completed apply run, failures included: one unit that cannot build
# must not silently demote the whole schedule back to weekly. Recording RUN_START
# (not completion time) keeps a ~21h or multi-day run from eating into the next
# cycle's interval. A run that never reaches this line (killed, timed out)
# leaves the old stamp and is retried at the next weekly wake.
if (( ! DRY )); then
    touch -d "@$RUN_START" "$STAMP_FILE"
    log "cadence stamp updated: $STAMP_FILE (start=$RUN_START)"
fi

exit "$FAIL"
