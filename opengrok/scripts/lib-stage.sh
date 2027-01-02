#!/bin/bash
# lib-stage.sh — pure selection logic for stage-sources.sh, split out so it can
# be unit-tested without touching /srv (stage-sources.sh rm -rf's its staging
# tree on load, so it is not sourceable). Same pattern as scripts/lib-resolve.sh.
#
# Tests: tests/test_stage.sh

# stage-sources.sh defines its own log() right after sourcing this file; the
# fallback only exists so the lib is sourceable standalone from the tests.
command -v log >/dev/null 2>&1 || log() { printf '[lib-stage] %s\n' "$*" >&2; }

# cap_patches <keep>
#
# Read patch versions (one per line) on stdin, print the ones that survive the
# per-minor cap, version-sorted ascending. <keep> = how many z-streams of each
# minor to keep (newest first); 0 = keep everything.
#
# Sorting is `sort -V`, not lexical: 4.22.10 must outrank 4.22.5.
#
# A version may carry a "-<variant>" suffix (a-rpm publishes the node-OS
# extensions layer as by-ocp/<patch>-extensions/, deliberately a separate tree
# from the default-install set). Each variant is its own track: "4.20.32" and
# "4.20.32-extensions" describe the same release from two different images, not
# two z-streams of one thing. Capping them together is what the bare-minor key
# used to do, and with the production keep=1 it dropped the base project
# entirely -- sort -V ranks "4.20.32-extensions" above "4.20.32", so the newest
# "z-stream" of 4.20 became the 162-package extensions tree and the 568-package
# base tree fell off the end.
cap_patches() {
    local keep="${1:-0}"
    # Walk the version-sorted list newest-first, so "newest N of each track"
    # falls out of a single counter per track with no pre-grouping.
    sort -V -u | awk -v keep="$keep" '
        {
            rows[++n] = $0
            core = $0; tag = ""
            if (match(core, /-/)) {
                tag  = substr(core, RSTART)
                core = substr(core, 1, RSTART - 1)
            }
            sub(/\.[^.]*$/, "", core)   # patch -> minor
            tracks[n] = core tag
        }
        END {
            for (i = n; i >= 1; i--)
                if (keep == 0 || ++seen[tracks[i]] <= keep) kept[i] = 1
            for (i = 1; i <= n; i++)
                if (i in kept) print rows[i]
        }'
}

# is_kept <version> <newline-separated-kept-list>
is_kept() { printf '%s\n' "$2" | grep -qxF -- "$1"; }

# track_of <version> — the cap key cap_patches groups by, for log messages.
# "4.20.32" -> "4.20", "4.20.32-extensions" -> "4.20-extensions".
track_of() {
    local core="${1%%-*}" tag=""
    [ "$core" != "$1" ] && tag="-${1#*-}"
    printf '%s%s' "${core%.*}" "$tag"
}

# project_name <prefix> <version> <newline-separated-kept-list>
#
# OpenGrok project name for one kept patch. The newest kept patch of each track
# is named after the track ("ocp-4.22", "srpms-4.22-el10"), everything older
# keeps its patch ("ocp-4.22.25"). With the production keep-patches: 1 every
# project is track-named, so a z-stream bump re-points the same project instead
# of creating a new one -- OpenGrok then re-indexes only what changed rather than
# building a fresh ~33G index and orphaning the old one (issue #53). The patch
# itself is recorded in the project's _version.txt.
project_name() {
    local prefix="$1" ver="$2" kept="$3" track newest
    track="$(track_of "$ver")"
    newest="$(printf '%s\n' "$kept" | while IFS= read -r v; do
        [ -n "$v" ] && [ "$(track_of "$v")" = "$track" ] && printf '%s\n' "$v"
    done | sort -V | tail -n 1)"
    if [ "$ver" = "$newest" ]; then
        printf '%s-%s' "$prefix" "$track"
    else
        printf '%s-%s' "$prefix" "$ver"
    fi
}

# Strip a trailing "-<hex>" commit suffix (7-40 hex chars) from a dir name.
strip_sha() { sed -E 's/-[0-9a-f]{7,40}$//'; }

# payload_only <INDEX.tsv> <phase-a-map> <minor>
#
# Return 0 when a layered product's casket holds at least one tree and EVERY
# tree is a repo the <minor> payload also ships (per <phase-a-map>, lines
# "minor TAB repo TAB ocp-<ver>/<dir>"). That is the "sidecar only" shape:
# the product's own operator resolved to no source, and all that was fetched
# is its kube-rbac-proxy / oauth-proxy / oc / CSI sidecar builds. Staged at the
# top of layered-<minor>/ these read as the product's source, which they are
# not (cephcsi-operator/ose-kube-rbac-proxy, 25 such products in 4.20).
#
# Repo match only, deliberately not commit: none of those trees is the payload
# commit (0/25 in 4.20, measured 2026-09-25) -- each is the build that product
# actually ships -- so they are regrouped, never dropped.
payload_only() {
    local idx="$1" map="$2" minor="$3"
    [ -r "$idx" ] || return 1
    awk -F'\t' -v map="$map" -v minor="$minor" '
        BEGIN {
            while ((getline line < map) > 0) {
                split(line, f, "\t")
                if (f[1] == minor) payload[f[2]] = 1
            }
        }
        FNR > 1 && $1 != "" { n++; if (!($2 != "" && $2 in payload)) other++ }
        END { exit !(n > 0 && other == 0) }' "$idx"
}

# link_git_phase <gitdir> <projdir>
#
# Link every <name>-<sha> subdir of <gitdir> into <projdir> under a clean name.
# On a clean-name collision, fall back to the full (hashed) name so nothing is
# lost.
#
# Returns 1 without creating <projdir> when <gitdir> holds no source tree at
# all. That is not a staging failure -- it means the collection resolved no
# public upstream for that component, which is routine for Phase B-operand:
# 97/146 layered-4.18 products were empty as of 2026-07-29 (39 with no source
# label at all, 49 whose labelled commit is an internal konflux SHA that 404s
# on public github but whose source is in the ocp-<patch> project anyway).
# Creating the dir anyway used to publish an empty OpenGrok project, whose
# /xref/<proj>/<name>/ URL 404s and reads as an indexing bug.
link_git_phase() {
    local gitdir="$1" proj="$2"
    local d name clean target src hop n=0
    for d in "$gitdir"/*/; do
        [ -d "$d" ] || continue
        name="$(basename "$d")"
        clean="$(printf '%s' "$name" | strip_sha)"
        # Create the project dir only once there is something to put in it.
        [ "$n" -eq 0 ] && mkdir -p "$proj"
        target="$proj/$clean"
        [ -e "$target" ] && target="$proj/$name"   # collision -> keep hash
        # A per-minor Phase A view's git/<dir> is itself a link into the
        # minor's pool: link the pool tree directly, not a chain of links.
        # Resolve that one hop only, lexically (realpath -s): readlink -f
        # would also canonicalize $SRV_ROOT or a mount alias into a host path
        # the OpenGrok container does not have.
        src="$gitdir/$name"
        if [ -L "$src" ]; then
            hop="$(readlink "$src")"
            case "$hop" in /*) ;; *) hop="$gitdir/$hop" ;; esac
            src="$(realpath -sm "$hop")"
        fi
        ln -sfn "$src" "$target"
        n=$((n + 1))
    done
    if [ "$n" -eq 0 ]; then
        log "  $(basename "$proj"): no source collected — not staged"
        return 1
    fi
    log "  $(basename "$proj"): $n components"
    return 0
}

# --- generation swap -------------------------------------------------------
#
# stage-sources.sh builds every run into a fresh generation dir under
# $STAGE_GEN_ROOT and then publishes it. $STAGE_DIR itself stays a REAL
# directory with a stable inode -- it is bind-mounted into the container at
# /opengrok/src, and a bind resolves to an inode (the 2026-07-30 outage, see
# docs/operational-pitfalls.md). What changes is its entries: each project is
# a symlink $STAGE_DIR/<proj> -> $STAGE_GEN_ROOT/<gen>/<proj>, swapped with
# rename(2). A reader therefore sees every project either entirely in the old
# generation or entirely in the new one, never a half-built tree -- an
# interrupted run leaves the previous generation published and untouched.
#
# Why not make $STAGE_DIR itself the symlink and swap that: OpenGrok
# canonicalises its source root at startup (and podman resolves a symlinked
# bind source once, at create time), so a root symlink would pin whatever
# generation was current when the container started and dangle once that
# generation is deleted. Symlinks directly under the source root are the one
# kind OpenGrok follows by default, so per-project links need no extra flags.

# atomic_symlink <target> <linkpath>
# Create or replace <linkpath> as a symlink to <target> in one rename(2).
# `ln -sfn` is unlink+symlink (a window with no entry), and `mv` onto an
# existing symlink-to-dir moves INTO the dir unless GNU -T / BSD -h, which
# differ; python's os.replace is rename(2) on both.
atomic_symlink() {
    local target="$1" link="$2" tmp
    tmp="$(dirname -- "$link")/.$(basename -- "$link").new.$$"
    rm -f -- "$tmp"
    ln -s -- "$target" "$tmp" || return 1
    if ! python3 -c 'import os, sys; os.replace(sys.argv[1], sys.argv[2])' "$tmp" "$link"; then
        rm -f -- "$tmp"
        return 1
    fi
}

# publish_generation <gen-dir> <stage-dir> <legacy-dir>
#
# Point every entry of <stage-dir> at <gen-dir>: add/replace one symlink per
# top-level entry of <gen-dir>, then drop entries the new generation no longer
# has. A real (non-symlink) entry in <stage-dir> -- the pre-generation layout,
# i.e. the first run after this change -- is moved into <legacy-dir> first,
# since rename(2) cannot replace a non-empty directory with a symlink. That
# move is the only moment a project is briefly absent, and it happens once.
publish_generation() {
    local gen="$1" stage="$2" legacy="$3" e name cur
    mkdir -p -- "$stage" || return 1
    for e in "$gen"/*; do
        [ -e "$e" ] || [ -L "$e" ] || continue
        name="$(basename -- "$e")"
        cur="$stage/$name"
        if [ -e "$cur" ] && [ ! -L "$cur" ]; then
            { mkdir -p -- "$legacy" && mv -- "$cur" "$legacy/$name"; } || return 1
        fi
        atomic_symlink "$gen/$name" "$cur" || return 1
    done
    while IFS= read -r cur; do
        name="$(basename -- "$cur")"
        if [ -e "$gen/$name" ] || [ -L "$gen/$name" ]; then continue; fi
        if [ -L "$cur" ]; then
            rm -f -- "$cur" || return 1
        else
            { mkdir -p -- "$legacy" && mv -- "$cur" "$legacy/$name"; } || return 1
        fi
    done < <(find "$stage" -mindepth 1 -maxdepth 1)
}

# prune_generations <gen-root> <current-gen-dir> <keep-previous>
#
# Delete every generation under <gen-root> except <current-gen-dir> and the
# <keep-previous> newest others. Keeping one previous generation by default
# means an indexer walk that started before the swap finishes against a tree
# that still exists, and leaves a manual rollback
# (publish_generation <previous-gen> <stage-dir> <legacy-dir>).
#
# Generations are named by their UTC build stamp (YYYYmmddTHHMMSSZ-<pid>), so
# name order is age order. legacy-<stamp> dirs (the displaced pre-generation
# layout) rank below every real generation: they are never a tree the
# container was pointed at through a link, so they must not use up the
# keep-previous slot that protects the generation just swapped out.
prune_generations() {
    local root="$1" current keep="${3:-1}" d n=0
    current="$(basename -- "$2")"
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        [ "$(basename -- "$d")" = "$current" ] && continue
        n=$((n + 1))
        [ "$n" -le "$keep" ] && continue
        log "removing old staging generation $d"
        rm -rf -- "$d"
    done < <(
        find "$root" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' | sort -r
        find "$root" -mindepth 1 -maxdepth 1 -type d -name 'legacy-*' | sort -r
    )
}

# --- orphaned index/xref + prune plan manifests (#23) ----------------------
#
# --prune-index deletes index/xref data. The reviewed deletion set is written
# to a plan file (--plan-out) and applied with --apply-plan, which recomputes
# it against the current published tree and deletes nothing unless it is
# identical. Same file format as scripts/lib-plan.sh (casket-swap.sh /
# casket-cleanup.sh), so one workflow covers every mutating op -- duplicated
# here because opengrok/scripts is deployed standalone (air-gap bundle) and
# does not source scripts/lib.sh.
#
# Plan JSON, keys sorted (jq -S):
#   kind             "opengrok-prune"
#   version          STAGE_PLAN_VERSION
#   created_at       ISO-8601 UTC (informational, excluded from the hash)
#   plan_id          first 16 hex of sha256 over the body without created_at /
#                    plan_id -- a hand-edited plan no longer matches its id
#   data_dir         $DATA_DIR the orphans were found under
#   staged_projects  sorted top-level project names the orphans were judged
#                    against: a re-stage or mount change in between that
#                    changes the project set makes the plan stale
#   orphans          [{project, path}] sorted by path -- exactly what is deleted

STAGE_PLAN_VERSION=1

_sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; }

# orphan_paths <data-dir> <tree> — index/xref dirs whose project is not in <tree>.
orphan_paths() {
    local data="$1" tree="$2" sub d p
    for sub in index xref; do
        [ -d "$data/$sub" ] || continue
        for d in "$data/$sub"/*/; do
            [ -d "$d" ] || continue
            p="$(basename "$d")"
            [ -e "$tree/$p" ] && continue
            printf '%s\n' "$data/$sub/$p"
        done
    done
}

# prune_plan_json <data-dir> <tree> — the canonical plan body (no id/stamp).
prune_plan_json() {
    local data="$1" tree="$2" raw staged
    [ -d "$tree" ] || { echo "ERROR: staging tree missing: $tree" >&2; return 1; }
    raw="$(find "$tree" -mindepth 1 -maxdepth 1 ! -name '.*' -exec basename {} \;)" || return 1
    staged="$(printf '%s\n' "$raw" | sort | jq -R -s -c 'split("\n") | map(select(length > 0))')" || return 1
    orphan_paths "$data" "$tree" | jq -R -s -S -c \
        --arg data_dir "$data" --argjson staged "$staged" --argjson version "$STAGE_PLAN_VERSION" '
        split("\n") | map(select(length > 0))
        | {kind: "opengrok-prune", version: $version, data_dir: $data_dir,
           staged_projects: $staged,
           orphans: (map({project: (split("/") | last), path: .}) | sort_by(.path))}'
}

stage_plan_body() { jq -S -c 'del(.created_at, .plan_id)' <<<"$1"; }
stage_plan_id()   { stage_plan_body "$1" | _sha256 | cut -c1-16; }

# stage_plan_write <file> <body-json> — stamp plan_id + created_at, write
# atomically, print the plan_id.
stage_plan_write() {
    local file="$1" body="$2" id tmp
    id="$(stage_plan_id "$body")"
    tmp="$(mktemp "$(dirname -- "$file")/.plan.XXXXXX")" || return 1
    if ! jq -S --arg id "$id" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            '. + {plan_id: $id, created_at: $ts}' <<<"$body" > "$tmp"; then
        rm -f "$tmp"; return 1
    fi
    chmod 0644 "$tmp"
    mv -f "$tmp" "$file"
    printf '%s\n' "$id"
}

# stage_plan_load <file> — print the plan JSON after checking kind, version
# and that plan_id still matches the body. Returns 1 (with a message) if not.
stage_plan_load() {
    local file="$1" json kind ver want got
    [ -r "$file" ] || { log "ERROR: plan file not readable: $file"; return 1; }
    json="$(jq -S -c . "$file" 2>/dev/null)" || { log "ERROR: plan file is not valid JSON: $file"; return 1; }
    kind="$(jq -r '.kind // empty' <<<"$json")"
    ver="$(jq -r '.version // empty' <<<"$json")"
    [ "$kind" = "opengrok-prune" ] || { log "ERROR: plan $file is kind '${kind:-?}', expected 'opengrok-prune'"; return 1; }
    [ "$ver" = "$STAGE_PLAN_VERSION" ] || { log "ERROR: plan $file is version '${ver:-?}', this script reads version $STAGE_PLAN_VERSION"; return 1; }
    want="$(jq -r '.plan_id // empty' <<<"$json")"
    got="$(stage_plan_id "$json")"
    if [ -z "$want" ] || [ "$want" != "$got" ]; then
        log "ERROR: plan $file was modified after it was written (plan_id ${want:-<none>} != body hash $got); re-run with --plan-out"
        return 1
    fi
    printf '%s\n' "$json"
}

# stage_plan_matches <planned-json> <current-json> — 0 when the bodies are
# identical; otherwise log a planned/current diff and return 1.
stage_plan_matches() {
    local planned current
    planned="$(stage_plan_body "$1" | jq -S .)"
    current="$(stage_plan_body "$2" | jq -S .)"
    [ "$planned" = "$current" ] && return 0
    log "state changed since the plan was reviewed:"
    diff <(printf '%s\n' "$planned") <(printf '%s\n' "$current") \
        | sed 's/^</  planned:/; s/^>/  current:/' >&2
    return 1
}
