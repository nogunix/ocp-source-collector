#!/bin/bash
# Lightweight weekly Phase A z-stream fetch (#46). For every minor in
# config/minors.txt, collect each GA patch of its stable channel that is newer
# than anything the minor's live casket holds, but only up to
# 40-manifest/MANIFEST.json: discover.sh -> fetch-git.sh -> manifest.sh. No
# stage, no mksquashfs, no registry entry, no swap, no OpenGrok re-index.
#
# Why: z-streams ship about weekly, but casket-auto-update.sh only builds every
# 3 weeks, and each build packaged just the channel's newest patch -- the ones
# in between (4.20.47..4.20.50 between 4.20.46 and 4.20.51) were never
# collected. Fetching takes ~1-4 min per minor with $CASKET_GIT_STORE set;
# packaging (mksquashfs) is what costs hours, so only the cheap half runs
# weekly. The next casket-build.sh --phase a picks the fetched patches up
# (lib-minor.sh minor_pending_patches) and packages them with the newest patch
# in a single package-minor.sh run.
#
# Self-healing: the candidates are "every channel patch newer than the newest
# live patch", not "the newest patch", so a skipped or failed week is caught
# up by the next one. A patch whose MANIFEST.json already exists is skipped,
# even if some tarballs failed: the build re-runs fetch-git.sh on it, which
# retries exactly those, and a tarball that can never be fetched must not turn
# every weekly run red. A minor with no live casket is skipped:
# there is no baseline, and its first build takes the newest patch anyway.
#
# Usage: casket-fetch-zstreams.sh [--apply] [--minor M]... [--arch A] [--jobs N]
#   default: dry-run, prints what it would fetch
#
# Shares state/auto-update.lock with casket-auto-update.sh / casket-build.sh:
# if a build holds it, this run exits 0 and the next week catches up.
# Output: journal via stdout + state/zstream-fetch.status (one line per minor).
# Exit: non-zero if any minor's channel or registry was unreadable or a
# patch's discover/fetch/manifest did not produce a MANIFEST.json.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
# shellcheck source=lib-fingerprint.sh
source "$SCRIPT_DIR/lib-fingerprint.sh"
# shellcheck source=lib-minor.sh
source "$SCRIPT_DIR/lib-minor.sh"
set +e +o pipefail

APPLY=0; ARCH=x86_64; JOBS=6; MINORS=()
# set +e is in effect: a bare `shift 2` with one argument left fails without
# shifting and the loop would spin forever, so a missing value dies here.
needval() { (( $2 >= 2 )) || die "$1 needs a value"; }
while (( $# )); do
    case "$1" in
        --apply) APPLY=1; shift ;;
        --minor) needval "$1" $#; MINORS+=("$2"); shift 2 ;;
        --arch)  needval "$1" $#; ARCH="$2"; shift 2 ;;
        --jobs)  needval "$1" $#; JOBS="$2"; shift 2 ;;
        -h|--help)
            echo "casket-fetch-zstreams.sh [--apply] [--minor M]... [--arch A] [--jobs N]"
            echo "  default: dry-run; --minor defaults to every minor in config/minors.txt"
            exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
require_cmd curl jq python3 flock
(( ${#MINORS[@]} )) || mapfile -t MINORS < <(read_units "$CONFIG_DIR/minors.txt")
for m in "${MINORS[@]}"; do
    [[ "$m" =~ ^[0-9]+\.[0-9]+$ ]] || die "bad minor: '$m'"
done

# Same host-local settings as casket-build.sh: without CASKET_GIT_STORE every
# patch gets its own full copy of every tarball under ocp<patch>/10-git on the
# root fs, instead of links into the shared store.
load_build_env
if (( APPLY )) && [[ -z "${CASKET_GIT_STORE:-}" ]]; then
    log "WARNING: CASKET_GIT_STORE is unset -- each patch stores full tarball copies under $CASKET_WORK"
fi

STATUS_FILE="$CASKET_WORK/state/zstream-fetch.status"
LOCK_FILE="$CASKET_WORK/state/auto-update.lock"
mkdir -p "$CASKET_WORK/state"
if (( APPLY )) && [[ "${CASKET_AUTO_UPDATE_LOCKED:-0}" != 1 ]]; then
    exec 9>"$LOCK_FILE"
    flock -n 9 || { log "a build or auto-update holds $LOCK_FILE; skipping (next run catches up)"; exit 0; }
fi

FAIL=0
SUMMARY=""
note() {   # note <minor> <verdict> <detail>
    log "a/$1: $2 ($3)"
    SUMMARY+="$(printf '%-8s %-12s %s' "$1" "$2" "$3")"$'\n'
}

manifest_of() { printf '%s/40-manifest/MANIFEST.json' "$(version_dir "$1")"; }

fetch_one_patch() {
    local p="$1"
    "$SCRIPT_DIR/discover.sh"  -v "$p" -a "$ARCH" \
        && "$SCRIPT_DIR/fetch-git.sh" -v "$p" --jobs "$JOBS" \
        && "$SCRIPT_DIR/manifest.sh"  -v "$p"
}

for minor in "${MINORS[@]}"; do
    if ! live="$(python3 "$REGISTRY_PY" list --phase a --unit "$minor" --status live --json)"; then
        note "$minor" REGISTRY-ERR "could not read the registry"; FAIL=1; continue
    fi
    newest="$(minor_live_newest "$minor" "$live")"
    if [[ -z "$newest" ]]; then
        note "$minor" no-live "no live casket; its first build takes the newest patch"; continue
    fi
    if ! patches="$(fetch_patches "$minor")"; then
        note "$minor" UNREACHABLE "update graph did not answer"; FAIL=1; continue
    fi
    todo=() have=()
    while IFS= read -r p; do
        minor_ver_gt "$p" "$newest" || continue
        if [[ -s "$(manifest_of "$p")" ]]; then have+=("$p"); else todo+=("$p"); fi
    done <<<"$patches"
    if (( ! ${#todo[@]} )); then
        note "$minor" up-to-date "live=$newest${have[*]:+ fetched=${have[*]}}"; continue
    fi
    if (( ! APPLY )); then
        note "$minor" would-fetch "live=$newest fetch=${todo[*]} (dry-run)"; continue
    fi
    failed=() partial=() done_=()
    for p in "${todo[@]}"; do
        log "a/$minor: fetching $p"
        # manifest.sh is the last step and writes MANIFEST.json last, so a
        # non-empty one after the chain returned 0 means the patch is collected.
        if fetch_one_patch "$p" && [[ -s "$(manifest_of "$p")" ]]; then
            done_+=("$p")
            n="$(jq -r '.totals.tarballs_fail // 0' "$(manifest_of "$p")" 2>/dev/null)"
            [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )) && partial+=("$p:$n")
        else
            failed+=("$p")
        fi
    done
    detail="live=$newest"
    (( ${#done_[@]} ))   && detail+=" fetched=${done_[*]}"
    (( ${#partial[@]} )) && detail+=" tarball-fails=${partial[*]} (retried by the build)"
    if (( ${#failed[@]} )); then
        note "$minor" FETCH-FAILED "$detail failed=${failed[*]} (see journal; next run retries)"; FAIL=1
    else
        note "$minor" fetched "$detail; packaged by the next casket-build.sh --phase a"
    fi
done

# errexit is off: a failed write must not be reported as written.
if {
    echo "# casket-fetch-zstreams run $(date -Is)$( (( APPLY )) || echo ' (dry-run)')"
    printf '%s' "$SUMMARY"
} > "$STATUS_FILE"; then
    log "summary written to $STATUS_FILE"
else
    log "ERROR: could not write $STATUS_FILE"; FAIL=1
fi
exit "$FAIL"
