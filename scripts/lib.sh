#!/bin/bash
# Common helpers for casket-ocp pipeline.

set -euo pipefail

# Default CASKET_WORK to this checkout (parent of scripts/), not $HOME: the
# documented `sudo ./scripts/casket-swap.sh --apply` otherwise resolves to
# /root/<repo> and can't see the registry.
_CASKET_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${CASKET_WORK:=$(dirname "$_CASKET_LIB_DIR")}"
export CASKET_WORK
: "${AUTHFILE:=${HOME:-/root}/.docker/config.json}"
# Final .sqfs.xz artifacts land here (big, read-mostly storage).
: "${CASKET_OUT:=/mnt/hdd/casket-ocp}"
export CASKET_OUT
: "${RELEASE_REGISTRY:=quay.io/openshift-release-dev/ocp-release}"
: "${CONFIG_DIR:=${CASKET_WORK}/config}"
: "${REGISTRY_PY:=${CASKET_WORK}/scripts/registry.py}"
# Casket image format: sqfs (squashfs + xz, legacy default) or erofs (erofs + zstd,
# better random-read performance for source browsing). Inspired by srpmix7's mkcasket
# which supports both. RHEL 9+ kernels mount erofs natively.
: "${CASKET_FORMAT:=sqfs}"
# Per-product b-operand stage cache keyed by head bundle digest
# (scripts/lib-operand-cache.sh). Unset/empty = off: every product is rebuilt on
# each catalog digest change, as before. Usually set in ~/.config/casket/build.env.
#
# Storage tiers (docs/operations.md "Storage tiers"). Fast storage holds only
# the OpenGrok index/xrefs and the active single-unit stage/; persistent caches
# belong on bulk storage through the CASKET_*_STORE knobs below, normally set
# in ~/.config/casket/build.env (systemd/casket-build.env.example).
#   CASKET_GIT_STORE  shared git source tarball store, keyed by (repo, commit).
#                     Unset (the default) keeps the old behaviour: each
#                     per-minor 10-git/ / 20-git/ downloads its own copy.
#   CASKET_SRPM_DIR   merged SRPM corpus phase-a-rpm-package.sh extracts from.
#                     Read-only input, so it can live on bulk storage.
# Do NOT pre-set CASKET_OPERAND_CACHE or CASKET_GIT_STORE to "": load_build_env
# skips variables that are already set in the environment (${!key+x}), so
# pre-setting them here silently ignored build.env. Track whether CASKET_SRPM_DIR
# came from the default below so build.env can still override the default while
# an explicitly exported caller value still wins.
_CASKET_SRPM_DIR_DEFAULTED=0
if [[ -z "${CASKET_SRPM_DIR+x}" ]]; then
    CASKET_SRPM_DIR="${CASKET_WORK}/phase-a-rpm/srpms"
    _CASKET_SRPM_DIR_DEFAULTED=1
fi
export CASKET_SRPM_DIR

log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }

require_cmd() {
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 || die "missing command: $c"
    done
}

# --- artifact path handoff -------------------------------------------------
# A packaging script names its output once, at the top, from `date -u`.
# casket-build.sh used to rebuild that name itself, from a SECOND `date -u`
# evaluated after the build returned. Both are UTC, so this is not the
# local-vs-UTC bug package.sh already carries a comment about -- it is the
# same expression evaluated hours apart. A build long enough to straddle a UTC
# midnight then makes the two disagree and the register step dies with
# "expected artifact not found" on a casket that built perfectly:
# b-operand 4.19 on 2026-08-16, an 8h50m build, 13G stranded unregistered.
# b-operand runs 3-9h per minor, so this is reachable on any given week.
#
# The producer now records the path it actually wrote and the caller reads it
# back, so the name is decided exactly once.

# load_build_env — read host-local build settings (the store locations) from
# ${CASKET_BUILD_ENV:-~/.config/casket/build.env}, the same file
# casket-auto-update.service loads with EnvironmentFile=. KEY=VALUE lines
# only; a variable already set in the environment is left alone. See
# systemd/casket-build.env.example.
load_build_env() {
    local f="${CASKET_BUILD_ENV:-$HOME/.config/casket/build.env}" line key val
    [[ -r "$f" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
        key="${BASH_REMATCH[1]}" val="${BASH_REMATCH[2]}"
        [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]] && val="${BASH_REMATCH[1]}"
        if [[ "$key" == "CASKET_SRPM_DIR" && "${_CASKET_SRPM_DIR_DEFAULTED:-0}" == "1" ]]; then
            export CASKET_SRPM_DIR="$val"
            _CASKET_SRPM_DIR_DEFAULTED=0
        elif [[ -z "${!key+x}" ]]; then
            export "$key=$val"
        fi
    done < "$f"
}

# ensure_github_token — make a GitHub token available to child processes.
# An exported GITHUB_TOKEN/GH_TOKEN wins; otherwise borrow the gh CLI's
# credential live (no second copy on disk to go stale behind `gh auth login`).
# Returns 0 when a token is available.
#
# collect-submodules.py reads pinned submodule commits from the git trees API,
# which allows 60 requests/hour unauthenticated. Without a token a build does
# not fail: it falls back to .gitmodules branch heads and records them exact=0.
# casket-auto-update.sh always borrowed gh's token, but a hand-run
# casket-build.sh did not, and the 2026-09-26 manual b-operand rebuild shipped
# 32-51 branch-head submodules per minor (ZTWIM's operator among them).
ensure_github_token() {
    if [[ -z "${GITHUB_TOKEN:-}" && -z "${GH_TOKEN:-}" ]] && command -v gh >/dev/null 2>&1; then
        local t
        t="$(gh auth token 2>/dev/null)" || t=""
        [[ -n "$t" ]] && export GITHUB_TOKEN="$t"
    fi
    [[ -n "${GITHUB_TOKEN:-}" || -n "${GH_TOKEN:-}" ]]
}

# record_artifact <path> [file] — called by a packaging script after its
# mksquashfs succeeded. No file requested (the usual manual invocation) is not
# an error, it just does nothing.
record_artifact() {
    local path="$1" out="${2:-}"
    [[ -n "$out" ]] || return 0
    printf '%s\n' "$path" > "$out" \
        || log "WARNING: could not record artifact path to $out"
}

# artifact_path_from <file> <fallback> — called by casket-build.sh. Falls back
# to the caller's guess when the file is missing or empty, so a half-updated
# checkout (or a packaging script invoked without the flag) behaves exactly as
# it did before rather than failing outright.
artifact_path_from() {
    local f="${1:-}" fallback="${2:-}" p=""
    if [[ -n "$f" && -s "$f" ]]; then
        # `read` returns non-zero at EOF without a trailing newline but HAS
        # already filled p, so the failure must not clear it -- a truncated
        # write would otherwise silently fall back to the caller's guess,
        # which is the exact bug this helper exists to prevent.
        IFS= read -r p < "$f" || :
    fi
    if [[ -n "$p" ]]; then
        printf '%s\n' "$p"
    else
        printf '%s\n' "$fallback"
    fi
}

# File extension for the current CASKET_FORMAT.
casket_ext() {
    case "$CASKET_FORMAT" in
        sqfs)  echo "sqfs.xz" ;;
        erofs) echo "erofs.zstd" ;;
        *) die "unknown CASKET_FORMAT: $CASKET_FORMAT (want sqfs or erofs)" ;;
    esac
}

# refuse_existing_output <path> — die if a packager's dated output already
# exists. A second build of a unit on the same UTC day gets the same name, most
# likely the live or staged casket. Overwriting it would leave two registry
# entries on one artifact_path (casket-cleanup would later delete the live
# casket as the retired one's file); moving it aside would leave the entry
# that references it pointing at nothing. casket_mkfs writes through a
# .partial name, so a failed build never leaves a file here.
refuse_existing_output() {
    [[ -e "$1" ]] || return 0
    die "$1 already exists: today's build of this unit, probably the live or staged casket. Do not move or delete it (a registry entry may point at it); build into another directory (-o DIR / casket-build.sh --outdir DIR) or wait for the next UTC day. If no entry references it (scripts/registry.py list), it is a leftover and can be removed."
}

# casket_mkfs <stage_dir> <output_path> [extra squashfs flags...]
# Builds a casket image from <stage_dir>. Extra flags are passed to mksquashfs
# only (erofs ignores them). Both tools get -all-root (or --all-root).
# The image is written to <output_path>.partial and renamed into place only on
# success, so a failed or killed build never leaves a truncated file under the
# final name (refuse_existing_output would then block every retry that day).
casket_mkfs() {
    local stage="$1" out="$2" tmp
    shift 2
    tmp="$out.partial"
    mkdir -p "$(dirname "$out")"
    rm -f "$tmp"
    # `if !` so a failure reaches the cleanup even under the callers' set -e.
    if ! _casket_mkfs_image "$stage" "$tmp" "$@"; then
        rm -f "$tmp"
        return 1
    fi
    mv -f "$tmp" "$out"
}

# _casket_mkfs_image <stage_dir> <image_path> [extra squashfs flags...]
_casket_mkfs_image() {
    local stage="$1" tmp="$2"
    shift 2
    case "$CASKET_FORMAT" in
        sqfs)
            require_cmd mksquashfs
            mksquashfs "$stage" "$tmp" \
                -comp xz "$@" \
                -no-progress -all-root -noappend
            ;;
        erofs)
            require_cmd mkfs.erofs
            # Every flag here is load-bearing; measured on ocp4.14.58
            # (20.25 GB, 1.87M files) against the 1.47 GB xz squashfs:
            #   bare `-z zstd`                       8.74 GB, 331s metadata walk
            #   + dedupe,fragments,ztailpacking,L12  1.86 GB,   9.4s
            #   + -C 131072                          1.61 GB,   7.0s
            # 64% of the tree is under 4 KB, so without fragments/ztailpacking
            # each of those files burns a whole 4 KB block (4.57 GB of floor on
            # this tree alone); -C matches squashfs's 128 KB compression window,
            # which the default 4 KB pcluster is 32x smaller than.
            mkfs.erofs --all-root \
                -z zstd,level=12 -C 131072 \
                -E dedupe,fragments,ztailpacking \
                "$tmp" "$stage"
            ;;
        *) die "unknown CASKET_FORMAT: $CASKET_FORMAT (want sqfs or erofs)" ;;
    esac
}

# stage_enrich <stage_dir> — the layers every source casket (a / b / b-operand)
# gets on top of its git/ trees, in dependency order. Neither collector ever
# fails the build; the index always runs.
stage_enrich() {
    local stage="$1" fail_mark
    fail_mark="$(dirname "$stage")/.enrich-failed"
    rm -f "$fail_mark"
    # A GitHub codeload archive writes every gitlink as an EMPTY DIR, so a tree
    # that uses submodules arrives as build glue with the code missing (the
    # 2026-08-19 scan: 1052 trees, all 2543 submodule dirs empty; ZTWIM's
    # release repo is nothing but Containerfiles + 5 empty submodules). Fill
    # them before collect-deps runs, so the filled-in trees get their own deps
    # collected too. Set CASKET_COLLECT_SUBMODULES=0 to skip.
    if [[ "${CASKET_COLLECT_SUBMODULES:-1}" == "1" ]]; then
        log "expanding git submodules"
        if ! python3 "$SCRIPT_DIR/collect-submodules.py" "$stage" \
            --jobs "${CASKET_SUBMODULE_JOBS:-8}"; then
            log "collect-submodules failed (continuing with empty submodule dirs)"
            printf 'submodules\n' >> "$fail_mark"
        fi
    fi
    # Language-level dependency sources: a collected tree carries its own code,
    # but its deps only if that language vendors in-tree (Go usually, Rust/
    # Node/Python never). Fetch the rest from the lockfiles so a dependency CVE
    # is traceable offline. Set CASKET_COLLECT_DEPS=0 to skip.
    if [[ "${CASKET_COLLECT_DEPS:-1}" == "1" ]]; then
        log "collecting language-level dependency sources"
        if ! python3 "$SCRIPT_DIR/collect-deps.py" "$stage" --jobs "${CASKET_DEP_JOBS:-12}"; then
            log "collect-deps failed (continuing without deps/)"
            printf 'deps\n' >> "$fail_mark"
        fi
    fi
    log "building source index (INDEX.tsv + by-component/ + by-repo/)"
    python3 "$SCRIPT_DIR/build-source-index.py" "$stage"
}

# stage_normalize <stage_dir> — `oc image extract` produces 0640 files, which
# mksquashfs preserves verbatim (`-all-root` normalizes owner, not mode).
# Without this the mounted casket is unreadable to non-root users.
stage_normalize() {
    log "chmod -R a+rX $1"
    chmod -R a+rX "$1"
}

# casket_finalize <stage_dir> <output_path> <artifact_out> [squashfs flags...]
# Normalize, build the image, refuse an empty result, and record its path for
# casket-build.sh (an empty <artifact_out> records nothing).
casket_finalize() {
    local stage="$1" out="$2" artifact_out="$3"
    shift 3
    stage_normalize "$stage"
    log "building casket image (${CASKET_FORMAT}) -> $out"
    casket_mkfs "$stage" "$out" "$@" || die "casket_mkfs failed: $out"
    [[ -s "$out" ]] || die "casket_mkfs produced no output: $out"
    record_artifact "$out" "$artifact_out"
    log "final: $out ($(numfmt --to=iec --suffix=B "$(stat -c%s "$out")"))"
    file "$out"
}

# --- verified archive downloads (issue #20) ---------------------------------
# The fetch stages used to treat "the .tar.gz exists" as "the .tar.gz is good".
# A transfer truncated or padded with trailing garbage then stayed on disk,
# every retry skipped it, and the build only failed hours later when packaging
# tried to extract it. Downloads now land in a temp file next to the target,
# are verified, and are renamed in only after passing; a pre-existing archive
# is verified before it is trusted.
#
# These run inside `xargs ... bash -c` workers, which see only exported
# functions and never source lib.sh -- hence the export -f below, and no
# log()/die() inside them: they report through their return code.

# archive_valid <file> -> 0 when <file> is a non-empty, intact .tar.gz.
# gzip -t catches truncation and trailing garbage (exit 2 "trailing garbage
# ignored" is a failure here, on purpose); tar -t then checks the tar stream.
archive_valid() {
    local f="$1"
    [[ -s "$f" ]] || return 1
    gzip -t -- "$f" >/dev/null 2>&1 || return 1
    tar -tzf "$f" >/dev/null 2>&1
}

# archive_present <file> -> 0 when <file> already exists and is valid (skip
# the download). An existing but corrupt file (or a dangling store symlink) is
# removed so the caller re-fetches it; returns 1 in that case and when absent.
archive_present() {
    local f="$1"
    [[ -e "$f" || -L "$f" ]] || return 1
    archive_valid "$f" && return 0
    rm -f -- "$f"
    return 1
}

# fetch_archive_verified <url> <dest> -> download <url> to a temp file in
# <dest>'s directory, verify it, and atomically rename it to <dest>. On any
# failure the temp file is removed, <dest> is left untouched, returns 1.
fetch_archive_verified() {
    local url="$1" dest="$2" tmp
    tmp="$(mktemp "${dest}.partial.XXXXXX")" || return 1
    if curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 \
            -o "$tmp" "$url" 2>/dev/null && archive_valid "$tmp"; then
        chmod 0644 "$tmp" 2>/dev/null || true
        mv -f -- "$tmp" "$dest" && return 0
    fi
    rm -f -- "$tmp"
    return 1
}

# git_store_path <repo-url> <commit> -> path of (repo, commit) in
# $CASKET_GIT_STORE, or nothing (return 1) when the store is unset or <commit>
# is not a full 40-hex sha. Only exact commits are immutable; a tag/branch
# archive must never be cached under a key that implies a fixed tree.
git_store_path() {
    local repo="$1" commit="${2,,}" path
    [[ -n "${CASKET_GIT_STORE:-}" ]] || return 1
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || return 1
    path="${repo#*://}"; path="${path%/}"; path="${path%.git}"
    [[ -n "$path" && "$path" != *..* ]] || return 1
    printf '%s/%s/%s.tar.gz\n' "${CASKET_GIT_STORE%/}" "$path" "$commit"
}

# archive_url_ref <github-archive-url> -> the ref an archive URL asks for:
# .../archive/<sha>.tar.gz -> <sha>, .../archive/refs/tags/v1.tar.gz ->
# refs/tags/v1. Callers pass it to fetch_git_archive as the store key, which
# git_store_path accepts only when it is a full sha.
archive_url_ref() {
    local r="${1##*/archive/}"
    printf '%s\n' "${r%.tar.gz}"
}

# link_from_store <store-file> <dest> -> hardlink <store-file> to <dest>; across
# filesystems (where a hardlink cannot exist) fall back to a symlink, so the
# per-minor dir never holds a second full copy. Atomic via a temp name.
link_from_store() {
    local src="$1" dest="$2" tmp
    tmp="${dest}.link.$$"
    rm -f -- "$tmp"
    ln -- "$src" "$tmp" 2>/dev/null || ln -s -- "$src" "$tmp" || return 1
    mv -f -- "$tmp" "$dest"
}

# fetch_git_archive <repo-url> <commit> <url> <dest> -> place a verified
# archive at <dest>. With $CASKET_GIT_STORE set and <commit> a full sha, the
# store is consulted first and filled on a miss, and <dest> is linked from it;
# otherwise this is fetch_archive_verified. Store entries are trusted on
# presence: the only way in is the verified rename above.
fetch_git_archive() {
    local repo="$1" commit="$2" url="$3" dest="$4" stored
    if stored="$(git_store_path "$repo" "$commit")"; then
        if [[ ! -s "$stored" ]]; then
            mkdir -p -- "$(dirname "$stored")" || return 1
            fetch_archive_verified "$url" "$stored" || return 1
        fi
        link_from_store "$stored" "$dest"
        return
    fi
    fetch_archive_verified "$url" "$dest"
}
export -f archive_valid archive_present fetch_archive_verified \
    archive_url_ref git_store_path link_from_store fetch_git_archive

version_dir() {
    local ver="$1"
    printf '%s/ocp%s' "$CASKET_WORK" "$ver"
}

# mount_path_for <phase> <unit>
# Production mount naming per phase, as used by the existing swap-*.sh scripts.
# Phase identifiers reflect what each phase actually is (see README.md
# "Operations" section): "a-rpm" and "b-operand" are sub-resolutions of A and B
# (same source artifact, one level deeper), not independent siblings.
# NB: these are just the case-label names -- the mount *paths* below are
# unchanged production paths, not renamed in this pass.
#   a:         /srv/sources-ocp<MINOR>          (per-minor casket, every collected
#                                                 patch under by-ocp/<patch>/ --
#                                                 #40; the per-patch
#                                                 /srv/sources-ocp<PATCH> mounts
#                                                 it replaces are legacy)
#   a-rpm:     /srv/sources-ocp-srpms           (single mount, unit is always "all")
#   b:         /srv/sources-ocp<MINOR>-operators
#   b-operand: /srv/sources-layered-ocp<MINOR>
# CASKET_SRV (default /srv) moves the root, for tests only.
mount_path_for() {
    local phase="$1" unit="$2" srv="${CASKET_SRV:-/srv}"
    case "$phase" in
        a) printf '%s/sources-ocp%s' "$srv" "$unit" ;;
        a-rpm) printf '%s/sources-ocp-srpms' "$srv" ;;
        b) printf '%s/sources-ocp%s-operators' "$srv" "$unit" ;;
        b-operand) printf '%s/sources-layered-ocp%s' "$srv" "$unit" ;;
        *) die "mount_path_for: unknown phase: $phase" ;;
    esac
}

# Operator-catalog selection for the phase-b pipeline. CATALOG env var picks
# the index (default: redhat = redhat-operator-index, the original Phase B
# target); certified/community reuse the identical pipeline against
# certified-operator-index / community-operator-index. Sets:
#   CATALOG          redhat|certified|community
#   CATALOG_SUFFIX   "" for redhat (backward-compatible paths/names),
#                    "-certified"/"-community" otherwise -- appended to the
#                    work dir (phase-b<suffix>/<minor>) and the casket name
#                    (casket-<date>-ocp<minor><suffix>-operators.sqfs.xz)
#   CATALOG_INDEX    registry.redhat.io/redhat/<catalog>-operator-index
catalog_setup() {
    : "${CATALOG:=redhat}"
    case "$CATALOG" in
        redhat) CATALOG_SUFFIX="" ;;
        certified|community) CATALOG_SUFFIX="-${CATALOG}" ;;
        *) die "bad CATALOG=$CATALOG (want redhat|certified|community)" ;;
    esac
    CATALOG_INDEX="registry.redhat.io/redhat/${CATALOG}-operator-index"
}

# Extract <path> (e.g. /configs/) of an operator index image into <dest>,
# keyed on the index's manifest digest, which is recorded next to it in
# <dest>.digest. A populated <dest> is reused only while that digest still
# matches the tag; otherwise it is wiped and re-extracted from the pinned
# digest. Sets INDEX_DIGEST.
#
# The old test was "is <dest> non-empty?", and nothing ever emptied it: every
# phase b / b-operand rebuild from 2026-07-23 to 2026-10 re-packaged that
# day's catalog while the registry recorded the fresh digest (RHOAI 3.5 GA'd
# in that window and never appeared in any casket).
#
# <seed> <seed_stamp> (optional): a dir another stage already extracted from
# the same index, and the digest stamp that extraction wrote. It is copied
# instead of pulling again when the stamp matches -- b-operand seeds each
# package from phase b's whole-/configs extraction (configs/<pkg>, stamped
# at configs.digest).
#
# Usage: index_extract <index> <path> <dest> <os/arch> [<seed> <seed_stamp>]
index_extract() {
    local index="$1" path="$2" dest="${3%/}" arch_filter="$4"
    local seed="${5:-}" seed_stamp="${6:-}"
    local stamp="$dest.digest" digest
    digest=$(oc image info --registry-config="$AUTHFILE" --filter-by-os="$arch_filter" \
        -o json "$index" 2>/dev/null | jq -r '.digest // empty')
    if [[ -z "$digest" ]]; then
        [[ -n "$(ls -A "$dest" 2>/dev/null)" ]] || die "could not resolve digest of $index"
        log "WARNING: could not resolve digest of $index; reusing existing $dest ($(cat "$stamp" 2>/dev/null || echo 'digest unknown'))"
        INDEX_DIGEST="$(cat "$stamp" 2>/dev/null || true)"
        return 0
    fi
    INDEX_DIGEST="$digest"
    if [[ -n "$(ls -A "$dest" 2>/dev/null)" && "$(cat "$stamp" 2>/dev/null)" == "$digest" ]]; then
        log "$dest is current ($digest), skipping extract"
        return 0
    fi
    rm -rf "$dest" "$stamp"
    mkdir -p "$dest"
    if [[ -n "$seed" && -n "$(ls -A "$seed" 2>/dev/null)" \
          && "$(cat "$seed_stamp" 2>/dev/null)" == "$digest" ]]; then
        log "copying $seed (same index digest $digest)"
        cp -a "$seed/." "$dest/"
    else
        log "extracting $path from $index@$digest"
        oc image extract --registry-config="$AUTHFILE" --filter-by-os="$arch_filter" \
            --path "$path:$dest/" "${index}@${digest}"
    fi
    printf '%s\n' "$digest" > "$stamp"
}

parse_args_version_arch() {
    VERSION=""
    ARCH="x86_64"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -v|--version) VERSION="$2"; shift 2 ;;
            -a|--arch)    ARCH="$2";    shift 2 ;;
            -h|--help)    print_usage; exit 0 ;;
            *) die "unknown arg: $1" ;;
        esac
    done
    [[ -n "$VERSION" ]] || die "version required (-v X.Y.Z)"
    case "$ARCH" in
        x86_64|aarch64|ppc64le|s390x|multi) ;;
        *) die "unsupported arch: $ARCH" ;;
    esac
}
