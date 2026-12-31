#!/bin/bash
# Build one unit for one phase, driving the existing phase-specific pipeline
# scripts unchanged. Dry-run by default (prints the commands it would run);
# --apply actually runs them and, on success, registers a `staged` entry in
# the registry with the fingerprint captured via scripts/lib-fingerprint.sh
# (the exact same logic casket-check.sh uses, so a build always matches what
# the next check will compare against).
#
# Usage: casket-build.sh --phase a|a-rpm|b|b-operand --unit UNIT [--arch x86_64] [--jobs N] [--outdir DIR] [--apply] [--keep-stage] [--allow-no-token] [--refresh-operand-cache]
#   UNIT is a minor (a/b/b-operand, e.g. 4.20) or "all" (a-rpm, the only unit it has).
#
# On success it also deletes the unit's 50-out staging trees, which are pure
# derived output -- leaving them behind is what filled the root fs on
# 2026-08-09 (see lib-reclaim.sh). Fetched tarballs are always kept, so a
# rebuild re-downloads nothing. --keep-stage opts out.
#
# a-rpm (Phase A's RPM/SRPM sibling -- see README.md "Operations" section) still
# needs its manual collect + merge first (phase-a-rpm-collect.sh, then the
# merge in docs/a-rpm-collection.md) -- this only drives phase-a-rpm-package.sh
# over whatever phase-a-rpm/srpms/ already holds. Out of scope for automation
# on purpose (several input streams, merged by a human).
#
# --apply for a/b/b-operand needs a GitHub token (GITHUB_TOKEN/GH_TOKEN, or the
# gh CLI's credential via ensure_github_token): without one, submodule pins
# silently degrade to branch heads. It refuses to build instead;
# --allow-no-token builds anyway, knowingly.
#
# b-operand reuses a product's previous stage when its head bundle digest (and
# the stage-producing code) is unchanged, if CASKET_OPERAND_CACHE is set -- see
# lib-operand-cache.sh. --refresh-operand-cache ignores cached entries for this
# build and re-stores every product.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
# shellcheck source=lib-fingerprint.sh
source "$SCRIPT_DIR/lib-fingerprint.sh"
# shellcheck source=lib-minor.sh
source "$SCRIPT_DIR/lib-minor.sh"
# shellcheck source=lib-reclaim.sh
source "$SCRIPT_DIR/lib-reclaim.sh"
# shellcheck source=lib-operand-cache.sh
source "$SCRIPT_DIR/lib-operand-cache.sh"

PHASE=""; UNIT=""; ARCH="x86_64"; JOBS=6; OUT_DIR="${CASKET_OUT}"; APPLY=0; ALLOW_NO_TOKEN=0
while (( $# )); do
    case "$1" in
        --phase)  PHASE="$2"; shift 2 ;;
        --unit)   UNIT="$2";  shift 2 ;;
        --arch)   ARCH="$2";  shift 2 ;;
        --jobs)   JOBS="$2";  shift 2 ;;
        --outdir) OUT_DIR="$2"; shift 2 ;;
        --apply)  APPLY=1;    shift ;;
        --keep-stage) export CASKET_KEEP_STAGE=1; shift ;;
        --allow-no-token) ALLOW_NO_TOKEN=1; shift ;;
        --refresh-operand-cache) export CASKET_OPERAND_CACHE_REFRESH=1; shift ;;
        -h|--help)
            echo "casket-build.sh --phase a|a-rpm|b|b-operand --unit UNIT [--arch x86_64] [--jobs N] [--outdir DIR] [--apply] [--keep-stage] [--allow-no-token] [--refresh-operand-cache]"
            exit 0 ;;
        *) die "unknown arg: $1" ;;
    esac
done
case "$PHASE" in a|a-rpm|b|b-operand) ;; *) die "--phase required: a|a-rpm|b|b-operand" ;; esac
[[ -n "$UNIT" ]] || die "--unit required"

# Host-local settings (the dep/submodule stores) come from the same file the
# auto-update unit loads, so a hand run builds exactly like the unattended one.
# The scripts' fallback for an unset store is a directory inside the repo on the
# root fs: the 2026-09-26 hand run wrote 181G there and re-downloaded
# everything /mnt/hdd/casket-dep-store already held.
load_build_env
if (( APPLY )) && [[ "$PHASE" != a-rpm ]]; then
    missing=""
    for v in CASKET_DEP_STORE CASKET_SUBMODULE_STORE; do
        [[ -n "${!v:-}" ]] || missing="$missing $v"
    done
    [[ -z "$missing" ]] || die "unset:$missing -- set them in ${CASKET_BUILD_ENV:-~/.config/casket/build.env} (see systemd/casket-build.env.example) or export them"
fi

# a-rpm fetches nothing from GitHub; every other phase collects submodules.
if (( APPLY )) && [[ "$PHASE" != a-rpm ]] && ! ensure_github_token; then
    if (( ALLOW_NO_TOKEN )); then
        log "WARNING: no GitHub token — submodule pins will fall back to branch heads (exact=0); continuing because of --allow-no-token"
    else
        die "no GitHub token (GITHUB_TOKEN/GH_TOKEN unset and \`gh auth token\` gave none): submodule pins would silently fall back to branch heads. Run \`gh auth login\`, export GITHUB_TOKEN, or pass --allow-no-token"
    fi
fi

# Serialize --apply builds against casket-auto-update.sh and other manual
# casket-build.sh runs using the same lock file. When invoked by
# casket-auto-update.sh, CASKET_AUTO_UPDATE_LOCKED=1 is already held on fd 9.
if (( APPLY )) && [[ "${CASKET_AUTO_UPDATE_LOCKED:-0}" != 1 ]]; then
    require_cmd flock
    LOCK_FILE="$CASKET_WORK/state/auto-update.lock"
    mkdir -p "$(dirname "$LOCK_FILE")"
    exec 8>"$LOCK_FILE"
    flock -n 8 || die "another build or auto-update holds $LOCK_FILE; exiting"
fi

# Phase a merges into the per-minor casket through fuse-overlayfs (no root);
# fail before the fetch, not hours later in package-minor.sh.
if (( APPLY )) && [[ "$PHASE" == a ]]; then
    require_cmd fuse-overlayfs jq
fi

# Where the packaging script reports the path it actually wrote. casket-build
# must NOT re-derive that name: both sides used `date -u`, but evaluated hours
# apart, and a build that straddles a UTC midnight then looks for a file that
# was never created (b-operand 4.19, 2026-08-16: 8h50m, 13G stranded). See
# lib.sh record_artifact / artifact_path_from.
ARTIFACT_FILE="$(mktemp -t casket-artifact.XXXXXX)"
trap 'rm -f "$ARTIFACT_FILE"' EXIT

run() {
    echo "+ $*"
    # `if` (not `(( APPLY )) && ...`) so a dry-run (APPLY=0, i.e. the `((`
    # test itself "fails") doesn't trip `set -e` and abort the whole script.
    if (( APPLY )); then
        "$@"
    fi
}

# preflight_output <basename> — the packager refuses an existing dated output
# (refuse_existing_output in lib.sh), but only after hours of discover/fetch.
# Check the same name before any of that. The packager still checks again, for
# a build that crosses a UTC midnight.
preflight_output() {
    if (( APPLY )); then
        refuse_existing_output "$OUT_DIR/$1"
    elif [[ -e "$OUT_DIR/$1" ]]; then
        log "WARN: $OUT_DIR/$1 already exists; --apply would refuse to build (see refuse_existing_output in lib.sh)"
    fi
}

register() {
    local fingerprint="$1" artifact_path="$2" mount_path="$3"
    [[ -s "$artifact_path" ]] || die "expected artifact not found: $artifact_path"
    local entry_id
    entry_id=$(python3 "$REGISTRY_PY" add --phase "$PHASE" --unit "$UNIT" \
        --fingerprint "$fingerprint" --artifact-path "$artifact_path" --mount-path "$mount_path")
    log "registered entry_id=$entry_id (status=staged) for ${PHASE}-${UNIT}"
}

# Reclaim this unit's derived staging trees now that the casket is on disk and
# registered. The guard and the removal live in lib-reclaim.sh (with tests in
# tests/test_reclaim.sh); this wrapper only adds the dry-run check and the
# free-space line. See lib-reclaim.sh for why this is not optional.
reclaim() {
    (( APPLY )) || return 0
    reclaim_stage "$CASKET_WORK" "$@"
    log "reclaimed ${RECLAIMED_COUNT} staging dir(s); $(df -h --output=avail "$CASKET_WORK" | tail -1 | tr -d ' ') free"
}

build_a() {
    local patch mount_path live staged inputs kind x y
    local merge_args=()
    patch="$(fetch_patch "$UNIT")"
    [[ -n "$patch" ]] || die "could not resolve current patch for minor $UNIT (stable channel unreachable?)"
    log "phase a: minor=$UNIT -> current patch=$patch"
    preflight_output "casket-$(date -u +%Y%m%d)-ocp${UNIT}.$(casket_ext)"
    # One casket per minor (#40): the new patch is merged into the live
    # per-minor casket, and on a minor's first such build every live
    # per-patch casket is merged in too (lib-minor.sh minor_build_inputs).
    # Resolved before the hours of fetching, so a missing input fails fast.
    mount_path="$(mount_path_for a "$UNIT")"
    # A registry that cannot be read must stop the build: read as "nothing
    # live", it would package the new patch alone, and the swap would retire
    # every z-stream the minor had.
    live="$(python3 "$REGISTRY_PY" list --phase a --unit "$UNIT" --status live --json)" \
        || die "could not read the registry; refusing to build phase a $UNIT"
    staged="$(python3 "$REGISTRY_PY" list --phase a --unit "$UNIT" --status staged --json)" \
        || die "could not read the registry; refusing to build phase a $UNIT"
    # A staged, never swapped build holds a patch the live casket lacks, and
    # its stage is already reclaimed. Merging on top of live and swapping
    # would retire it as superseded and drop that patch for good.
    if [[ "$(jq 'length' <<<"$staged")" != 0 ]]; then
        die "phase a $UNIT has an unswapped staged build ($(jq -r 'map("entry \(.entry_id) = \(.fingerprint)") | join(", ")' <<<"$staged")); swap it first (casket-swap.sh --phase a --unit $UNIT), or retire it if it is unwanted -- building on top of live would drop its patch"
    fi
    inputs="$(minor_build_inputs "$UNIT" "$patch" "$mount_path" "$live")" || exit 1
    while IFS=$'\t' read -r kind x y; do
        case "$kind" in
            base) merge_args+=(--base "$x"); log "phase a: merging into live $x" ;;
            add)  merge_args+=(--add "$x=$y"); log "phase a: absorbing live per-patch casket $x ($y)" ;;
        esac
    done <<<"$inputs"
    # Every z-stream between the newest live patch and the one being built
    # goes into this one package-minor run (#46), so mksquashfs still runs
    # once per minor per build. Most were already collected by the weekly
    # casket-fetch-zstreams.sh; the channel is read here too, so one the
    # weekly run missed is fetched now instead of being skipped for good once
    # the fingerprint moves past it. discover / fetch / manifest are
    # idempotent (minutes on a collected patch) and retry any tarball the
    # weekly run failed to fetch. An unreadable graph stops the build: the
    # gap could not be seen, and building would close it over.
    local p newest_live channel="" pending=() stages=()
    newest_live="$(minor_live_newest "$UNIT" "$live")"
    if [[ -n "$newest_live" ]]; then
        channel="$(fetch_patches "$UNIT")" \
            || die "could not list $UNIT patches from the update graph; refusing to build -- the z-streams between live $newest_live and $patch would be skipped for good"
    fi
    mapfile -t pending < <(minor_absorb_patches "$UNIT" "$newest_live" "$patch" "$channel")
    (( ${#pending[@]} )) && log "phase a: absorbing ${#pending[@]} intermediate z-stream(s): ${pending[*]}"
    for p in "${pending[@]}" "$patch"; do
        run "$SCRIPT_DIR/discover.sh"  -v "$p" -a "$ARCH"
        run "$SCRIPT_DIR/fetch-git.sh" -v "$p" --jobs "$JOBS"
        run "$SCRIPT_DIR/manifest.sh"  -v "$p"
        run "$SCRIPT_DIR/package.sh"   -v "$p" --stage-only
        merge_args+=(--add "$p=$(version_dir "$p")/50-out/stage")
        stages+=("$(version_dir "$p")/50-out")
    done
    run "$SCRIPT_DIR/package-minor.sh" -m "$UNIT" "${merge_args[@]}" \
        -o "$OUT_DIR" --artifact-out "$ARTIFACT_FILE"
    (( APPLY )) || return 0
    # The fingerprint stays the newest patch, so casket-check.sh compares the
    # minor's casket against the channel exactly as before.
    register "$patch" "$(artifact_path_from "$ARTIFACT_FILE" \
        "$OUT_DIR/casket-$(date -u +%Y%m%d)-ocp${UNIT}.$(casket_ext)")" "$mount_path"
    reclaim "${stages[@]}"
}

build_b() {
    local digest mount_path
    digest="$(fetch_catalog_digest "$UNIT")"
    [[ -n "$digest" ]] || die "could not resolve catalog digest for minor $UNIT (registry unreachable?)"
    log "phase b: minor=$UNIT -> catalog digest=$digest"
    preflight_output "casket-$(date -u +%Y%m%d)-ocp${UNIT}-operators.$(casket_ext)"
    run "$SCRIPT_DIR/phase-b-discover.sh"      -v "$UNIT" -a "$ARCH"
    run "$SCRIPT_DIR/phase-b-fetch-bundles.sh" -v "$UNIT" --jobs "$JOBS"
    run "$SCRIPT_DIR/phase-b-fetch-source.sh"  -v "$UNIT" --jobs "$JOBS"
    run "$SCRIPT_DIR/phase-b-resolve-v2.sh"    -v "$UNIT" --jobs "$JOBS"
    run "$SCRIPT_DIR/phase-b-package.sh"       -v "$UNIT" -o "$OUT_DIR" --artifact-out "$ARTIFACT_FILE"
    (( APPLY )) || return 0
    mount_path="$(mount_path_for b "$UNIT")"
    register "$digest" "$(artifact_path_from "$ARTIFACT_FILE" \
        "$OUT_DIR/casket-$(date -u +%Y%m%d)-ocp${UNIT}-operators.$(casket_ext)")" "$mount_path"
    # No catalog flag is passed above, so CATALOG_SUFFIX is empty and the stage
    # is plain phase-b/<minor>. certified/community are built by another path.
    reclaim "$CASKET_WORK/phase-b/$UNIT/50-out"
}

# skip_operand_product <pkg> <reason> — leave <pkg> out of this minor's
# layered casket. combine.sh takes every product that has a 50-out/stage on
# disk, so a stage left behind by an earlier build (one that died after
# packaging, before reclaim) would otherwise ship under THIS build's catalog
# fingerprint although nothing in this run produced it. Removing it here keeps
# "combined" == "built or cache-restored in this run". Dry-run deletes nothing.
skip_operand_product() {
    log "skipping $1 for $UNIT ($2)"
    (( APPLY )) || return 0
    rm -rf "$CASKET_WORK/phase-b-operand/$1/$UNIT/50-out"
}

build_b_operand() {
    local digest mount_path pkg infix
    digest="$(fetch_catalog_digest "$UNIT")"
    [[ -n "$digest" ]] || die "could not resolve catalog digest for minor $UNIT (registry unreachable?)"
    log "phase b-operand: minor=$UNIT -> catalog digest=$digest (shared with phase b)"
    preflight_output "casket-$(date -u +%Y%m%d)-layered-ocp${UNIT}.$(casket_ext)"
    while IFS=$'\t' read -r pkg infix; do
        [[ -z "$pkg" || "$pkg" == \#* ]] && continue
        # With the full catalog in products.tsv, any per-product failure must
        # skip just that product, never the minor: a package can be absent
        # from an older minor's catalog (trustee-operator: v4.15+ only), its
        # CSV can lack relatedImages (images.tsv empty -> fetch-source dies),
        # or none of its operand images resolve to a public source.
        if ! run "$SCRIPT_DIR/phase-b-operand-discover.sh" -p "$pkg" -v "$UNIT" -a "$ARCH"; then
            skip_operand_product "$pkg" "discover failed — not in this catalog?"
            continue
        fi
        # Unchanged head bundle + unchanged code => the stage is the one we
        # built last time. Discover still ran (cheap: seeded from Phase B's
        # catalog extraction, bundle pulled only when the head moved) because
        # it is what tells us the head.
        if operand_cache_enabled; then
            if (( APPLY )); then
                operand_cache_restore "$pkg" "$UNIT" "$ARCH" && continue
            else
                echo "+ (operand-cache: look up $pkg by head bundle digest in $CASKET_OPERAND_CACHE)"
            fi
        fi
        if ! run "$SCRIPT_DIR/phase-b-operand-fetch-source.sh" -p "$pkg" -v "$UNIT" --jobs "$JOBS"; then
            skip_operand_product "$pkg" "fetch-source failed — no operand images?"
            continue
        fi
        # OSC: the podvm payload's guest-components/kata sources are pinned in
        # the CAA repo's versions.yaml, not in any image label — pull them too.
        if [[ "$pkg" == "sandboxed-containers-operator" ]]; then
            run "$SCRIPT_DIR/phase-b-operand-osc-extras.sh" -p "$pkg" -v "$UNIT"
        fi
        if ! run "$SCRIPT_DIR/phase-b-operand-package.sh"  -p "$pkg" -v "$UNIT" -i "$infix" --stage-only; then
            skip_operand_product "$pkg" "package failed"
            continue
        fi
        if (( APPLY )); then
            operand_cache_store "$pkg" "$UNIT" "$ARCH" || log "operand-cache: $pkg not cached (continuing)"
        fi
    done < "$CONFIG_DIR/phase-b-operand-products.tsv"
    if (( APPLY )); then operand_cache_prune || log "operand-cache: prune failed (continuing)"; fi
    run "$SCRIPT_DIR/phase-b-operand-combine.sh" -v "$UNIT" -o "$OUT_DIR" --artifact-out "$ARTIFACT_FILE"
    (( APPLY )) || return 0
    mount_path="$(mount_path_for b-operand "$UNIT")"
    register "$digest" "$(artifact_path_from "$ARTIFACT_FILE" \
        "$OUT_DIR/casket-$(date -u +%Y%m%d)-layered-ocp${UNIT}.$(casket_ext)")" "$mount_path"
    # One stage per product per minor -- ~190 of them, the largest single
    # contributor to the 2026-08-09 fill. combine.sh has already consumed them.
    #
    # _layered/<minor> must go in the SAME call, and must not be forgotten:
    # combine.sh hardlinks it (cp -al) to those per-product stages, so deleting
    # only the 50-out dirs transfers sole ownership of the data to _layered
    # instead of freeing it. 154G for 4.16 alone.
    reclaim "$CASKET_WORK"/phase-b-operand/*/"$UNIT"/50-out \
            "$CASKET_WORK/phase-b-operand/_layered/$UNIT"
}

build_a_rpm() {
    [[ "$UNIT" == "all" ]] || die "phase a-rpm has a single unit: --unit all"
    local fingerprint mount_path
    # Collection is deliberately NOT run from here.
    #
    # phase-a-rpm/srpms/ is the merge point of three independent streams
    # (node-OS base, node-OS extensions, in-container RPM layer) and only the
    # first is automated. Running the collector from the build would populate
    # that directory with one stream and then package it -- the "3270 -> 795"
    # regression docs/a-rpm-collection.md was written to prevent. The
    # collector therefore writes to srpms-<date>/ and the merge stays a
    # human step.
    #
    #   scripts/phase-a-rpm-collect.sh            # -> phase-a-rpm/srpms-<date>/
    #   scripts/repackage-srpms-refresh.sh ...    # incremental overlay
    #
    preflight_output "casket-$(date -u +%Y%m%d)-ocp-srpms.$(casket_ext)"
    log "phase a-rpm: packaging whatever is already merged into phase-a-rpm/srpms/"
    log "phase a-rpm:   (collect + merge are separate; see docs/a-rpm-collection.md)"
    run "$SCRIPT_DIR/phase-a-rpm-package.sh" -o "$OUT_DIR" --artifact-out "$ARTIFACT_FILE"
    (( APPLY )) || return 0
    fingerprint="$(phase_a_rpm_fingerprint)" \
        || die "a-rpm fingerprint unreachable (update graph and mirror both failed for a minor); artifact built but not registered"
    mount_path="$(mount_path_for a-rpm all)"
    register "$fingerprint" "$(artifact_path_from "$ARTIFACT_FILE" \
        "$OUT_DIR/casket-$(date -u +%Y%m%d)-ocp-srpms.$(casket_ext)")" "$mount_path"
    # phase-a-rpm/srpms/ is the collected + merged input (manual) and stays;
    # only the packaging stage is derived.
    reclaim "$CASKET_WORK/phase-a-rpm/50-out"
}

require_cmd curl awk jq oc python3
case "$PHASE" in
    a) build_a ;;
    a-rpm) build_a_rpm ;;
    b) build_b ;;
    b-operand) build_b_operand ;;
esac
(( APPLY )) || echo "(dry-run; re-run with --apply to actually build + register)"
