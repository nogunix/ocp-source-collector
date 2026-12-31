#!/bin/bash
# Preflight check for a new host (docs/setup.md). Verifies what the selected
# usage mode needs and prints OK/WARN/FAIL per item — read-only, changes
# nothing. Exit non-zero if any FAIL.
#
# Usage: casket-doctor.sh [--view|--build]
#   --view  (default) viewing already-built caskets: mounts + optional search
#   --build building caskets too: adds tools, registry auth, output dir
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
set +e +o pipefail

MODE="view"
[[ "${1:-}" == "--build" ]] && MODE="build"
[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && { echo "casket-doctor.sh [--view|--build]"; exit 0; }

FAIL=0
ok()   { printf 'OK    %s\n' "$*"; }
warn() { printf 'WARN  %s\n' "$*"; }
bad()  { printf 'FAIL  %s\n' "$*"; FAIL=1; }

# fs_mount_of <path> -> mount point holding <path>, or of its nearest existing
# ancestor (a store dir may not exist yet). `df -P` is the same on GNU and BSD.
fs_mount_of() {
    local p="$1"
    while [[ -n "$p" && ! -e "$p" ]]; do p="$(dirname "$p")"; done
    df -P "${p:-/}" 2>/dev/null | awk 'NR==2 {print $NF}'
}

# leftover_stages <work> -> staging dirs a finished build should have
# reclaimed: any 50-out/ (ocp<VER>/, phase-a-rpm/, phase-b*/<minor>/,
# phase-b-operand/<pkg>/<minor>/) and b-operand's _layered/<minor> farm.
leftover_stages() {
    local w="$1"
    find "$w" -mindepth 2 -maxdepth 4 -type d -name 50-out -prune -print 2>/dev/null
    find "$w/phase-b-operand/_layered" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null
}

# leftover_phase_a_workdirs <work> <registry-json> -> ocp<VER>/ dirs whose
# patch is already in a casket, so the whole work dir is disposable:
#   - at or below the newest patch of a LIVE phase-a entry of the same minor.
#     "At or below", not "equal": a per-minor casket's fingerprint is only its
#     newest patch, and the intermediate z-streams it absorbed (#46) are never
#     one; everything between live baselines went into the live casket.
#   - exactly the fingerprint of a STAGED entry. Not the patches below it: a
#     staged build may still be retired instead of swapped, and then the next
#     build needs those collected patches again.
# Patches newer than that are the weekly fetch's pending work
# (casket-fetch-zstreams.sh), never flagged.
leftover_phase_a_workdirs() {
    local w="$1" json="$2" d ver minor newest
    [[ -n "$json" ]] || return 0
    declare -A top=()
    while IFS=$'\t' read -r minor newest; do
        [[ -n "$minor" ]] && top[$minor]="$newest"
    done < <(jq -r '
        [.[] | select(.status == "live") | .fingerprint // empty
             | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))]
        | group_by(split(".")[0:2] | join("."))
        | .[] | max_by(split(".") | map(tonumber))
        | "\(split(".")[0:2] | join("."))\t\(.)"' <<<"$json" 2>/dev/null)
    for d in "$w"/ocp[0-9]*/; do
        [[ -d "$d" ]] || continue
        d="${d%/}"; ver="${d##*/ocp}"
        [[ "$ver" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || continue
        if jq -e --arg v "$ver" 'any(.[]; .fingerprint == $v and .status == "staged")' \
                <<<"$json" >/dev/null 2>&1; then
            printf '%s\n' "$d"; continue
        fi
        newest="${top[${ver%.*}]:-}"
        [[ -n "$newest" ]] || continue
        # ver <= newest, numerically
        [[ "$(printf '%s\n%s\n' "$ver" "$newest" | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)" == "$newest" ]] \
            && printf '%s\n' "$d"
    done
}

[[ "${CASKET_DOCTOR_LIB_ONLY:-0}" == "1" ]] && return 0 2>/dev/null

echo "# casket-doctor ($MODE mode)  CASKET_WORK=$CASKET_WORK"

# --- common: viewing ---------------------------------------------------
for c in jq awk python3; do
    command -v "$c" >/dev/null && ok "tool: $c" || bad "tool missing: $c"
done
command -v rg >/dev/null && ok "tool: rg (casket-mcp search)" || warn "rg missing (casket-mcp text search degraded)"

if [[ -f "$CONFIG_DIR/static-mounts.tsv" ]]; then
    n=$(grep -cvE '^\s*(#|$)' "$CONFIG_DIR/static-mounts.tsv")
    ok "config/static-mounts.tsv: $n entries"
    while IFS=$'\t' read -r artifact mnt; do
        [[ -z "$artifact" || "$artifact" == \#* ]] && continue
        [[ -s "$artifact" ]] || bad "static-mounts artifact missing: $artifact"
    done < "$CONFIG_DIR/static-mounts.tsv"
else
    warn "config/static-mounts.tsv not found (fine if everything is registry-managed)"
fi

if [[ -r "$CASKET_WORK/state/registry.json" ]]; then
    live=$(python3 "$REGISTRY_PY" list --status live --json 2>/dev/null | jq 'length')
    ok "registry: ${live:-0} live entries"
else
    warn "state/registry.json unreadable (fine on a view-only host using static-mounts only)"
fi

mounted=$(awk '($3=="squashfs" || $3=="erofs") && $2 ~ /^\/srv\/sources-/' /proc/mounts 2>/dev/null | wc -l)
if (( mounted > 0 )); then
    ok "mounts: $mounted casket(s) under /srv/sources-*"
else
    warn "no casket mounts yet — run: sudo ./scripts/casket-mounts.sh --apply"
fi

systemctl is-enabled casket-mounts.service >/dev/null 2>&1 \
    && ok "boot service: casket-mounts.service enabled" \
    || warn "boot service not enabled — mounts won't survive reboot (sudo ./scripts/install-mounts-service.sh)"

# --- optional search backends (informational) ---------------------------
curl -s -o /dev/null -m 3 -w '%{http_code}' "${OPENGROK_URL:-http://localhost:8080}/" 2>/dev/null | grep -q 200 \
    && ok "opengrok: webapp up" || warn "opengrok: not running (optional; casket-mcp/ripgrep still work)"

# --- build mode extras ---------------------------------------------------
if [[ "$MODE" == "build" ]]; then
    for c in oc curl sha256sum mksquashfs xz rpm2cpio cpio tar xargs flock; do
        command -v "$c" >/dev/null && ok "tool: $c" || bad "tool missing: $c"
    done
    command -v mkfs.erofs >/dev/null && ok "tool: mkfs.erofs (CASKET_FORMAT=erofs)" \
        || warn "mkfs.erofs missing (only needed for CASKET_FORMAT=erofs)"
    SRPMIX7="${SRPMIX7:-${SCRIPT_DIR}/../srpmix7/srpmix7}"
    if [[ -x "$SRPMIX7" ]]; then
        ok "srpmix7: $SRPMIX7"
    else
        warn "srpmix7 not found at $SRPMIX7 (a-rpm uses built-in fallback; run: git submodule update --init)"
    fi
    for dist in el8 el9 el10; do
        img="casket-srpm-expand:${dist}"
        if command -v podman >/dev/null 2>&1 && podman image exists "$img" 2>/dev/null; then
            ok "container: $img"
        else
            warn "container image $img not found (a-rpm uses host fallback for .${dist} SRPMs)"
        fi
    done
    if [[ -r "$AUTHFILE" ]]; then
        ok "authfile: $AUTHFILE"
        for reg in quay.io registry.redhat.io; do
            jq -e --arg r "$reg" '.auths[$r] // .auths[("https://" + $r)] // empty' "$AUTHFILE" >/dev/null 2>&1 \
                && ok "auth: $reg present" || warn "auth: $reg not in authfile (needed for pulls from it)"
        done
    else
        bad "authfile unreadable: $AUTHFILE (set AUTHFILE or install a pull secret)"
    fi
    if [[ -d "$CASKET_OUT" && -w "$CASKET_OUT" ]]; then
        ok "output dir writable: $CASKET_OUT ($(df -h --output=avail "$CASKET_OUT" | tail -1 | tr -d ' ') free)"
    else
        bad "output dir missing/unwritable: $CASKET_OUT (set CASKET_OUT or mkdir)"
    fi
    avail_gb=$(df -BG --output=avail "$CASKET_WORK" | tail -1 | tr -dc 0-9)
    (( avail_gb >= 200 )) && ok "work space: ${avail_gb}G free at CASKET_WORK" \
        || warn "work space: only ${avail_gb}G free at CASKET_WORK (a full B rebuild wants ~150G transient)"
fi

# --- storage tiers (docs/operations.md "Storage tiers") ------------------
# Fast storage (CASKET_WORK) is for the active stage and the OpenGrok index;
# persistent caches belong on bulk storage. Both checks are WARN-only.
if [[ "$MODE" == "build" ]]; then
    load_build_env
    work_fs="$(fs_mount_of "$CASKET_WORK")"
    for v in CASKET_DEP_STORE CASKET_GIT_STORE CASKET_SRPM_DIR; do
        val="${!v:-}"
        if [[ -z "$val" ]]; then
            case "$v" in
                CASKET_DEP_STORE) warn "$v unset: collect-deps falls back to \$CASKET_WORK/dep-store on the work fs ($work_fs)" ;;
                CASKET_GIT_STORE) warn "$v unset: every minor keeps its own copy of each git tarball under \$CASKET_WORK" ;;
            esac
            continue
        fi
        # The SRPM corpus only exists on an a-rpm build host.
        [[ "$v" == CASKET_SRPM_DIR && ! -d "$val" ]] && continue
        fs="$(fs_mount_of "$val")"
        if [[ -n "$fs" && "$fs" == "$work_fs" ]]; then
            warn "$v=$val is on the same filesystem as CASKET_WORK ($fs); move this cache to bulk storage"
        else
            ok "$v=$val on ${fs:-?} (not the work fs)"
        fi
    done
    # Store->stage staging is hardlinks, so this store sharing the stage's fs is
    # deliberate (operational-pitfalls.md "Cross-filesystem hardlink trap").
    [[ -n "${CASKET_SUBMODULE_STORE:-}" ]] \
        && ok "CASKET_SUBMODULE_STORE=$CASKET_SUBMODULE_STORE on $(fs_mount_of "$CASKET_SUBMODULE_STORE") (hardlinked into stages)"
    # Same for the per-product b-operand cache (lib-operand-cache.sh): a hit is
    # a hardlink restore into 50-out/stage, a full copy across filesystems.
    if [[ -n "${CASKET_OPERAND_CACHE:-}" ]]; then
        ofs="$(fs_mount_of "$CASKET_OPERAND_CACHE")"
        if [[ -n "$ofs" && "$ofs" != "$work_fs" ]]; then
            warn "CASKET_OPERAND_CACHE=$CASKET_OPERAND_CACHE is on $ofs, not the work fs ($work_fs): every cache hit is a full copy"
        else
            ok "CASKET_OPERAND_CACHE=$CASKET_OPERAND_CACHE on ${ofs:-?} (hardlinked into stages)"
        fi
    fi

    # Leftover intermediates. A running build owns its stage, so say nothing then.
    if pgrep -f 'casket-build.sh|collect-deps.py|mksquashfs' >/dev/null 2>&1; then
        ok "leftover check skipped: a build is running"
    else
        while IFS= read -r d; do
            warn "leftover stage: $d (casket-build.sh reclaims these; delete if no build needs it)"
        done < <(leftover_stages "$CASKET_WORK")
        if [[ -r "$CASKET_WORK/state/registry.json" ]]; then
            while IFS= read -r d; do
                warn "leftover workdir: $d (its casket is registered; ocp<VER>/ is disposable once the .sqfs.xz exists)"
            done < <(leftover_phase_a_workdirs "$CASKET_WORK" \
                        "$(python3 "$REGISTRY_PY" list --phase a --json 2>/dev/null)")
        fi
    fi
fi

(( FAIL )) && echo "# result: FAIL (fix the FAIL lines above)" || echo "# result: OK"
exit "$FAIL"
