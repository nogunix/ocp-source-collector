#!/usr/bin/env bash
#
# stage-sources.sh — build a clean symlink tree for OpenGrok out of the
# casket-ocp squashfs mounts under /srv/sources-*.
#
# OpenGrok turns each first-level directory under its source root into a
# "project". The raw casket layout (/srv/sources-ocp<ver>/git/<name>-<sha>/)
# is noisy: the intermediate `git/` and the trailing commit hash make ugly
# project/file paths. This script produces:
#
#   /srv/opengrok-src/
#   ├── ocp-<minor>/<clean-name>    -> /srv/sources-ocp<ver>/git/<name>-<sha>      (Phase A, per-patch)
#   │                                  or /srv/sources-ocp<minor>/git/<name>-<sha>    (Phase A, per-minor by-ocp/<ver>/)
#   ├── operators-<minor>/<clean>   -> /srv/sources-ocp<minor>-operators/git/...   (Phase B)
#   ├── layered-<minor>/<product>/  -> Phase B-operand per-product git trees
#   └── srpms-<minor>[-variant]/<pkg> -> /srv/sources-ocp-srpms/srpms/<NEVR>      (Phase A-rpm, one project per OCP version)
#
# Patch-scoped projects (ocp-*, srpms-*) are named after the minor for the
# newest kept patch and after the patch only for older ones kept by
# keep-patches > 1 (lib-stage.sh project_name); <proj>/_version.txt records
# which patch a minor-named project currently holds.
#
# Only `git/` (the components' own source) is staged. Each casket also carries
# `deps/` -- the ~700k language-level dependency sources collected 2026-07-26 --
# and that is DELIBERATELY left out of the index: it dwarfs the sources it
# belongs to, and the index already takes ~10h to rebuild without it (decision
# 2026-07-29). Search dependency source with ripgrep over the mount, or via
# casket-mcp, e.g.
#     rg -n "fn read_tls" /srv/sources-layered-ocp4.22/trustee/deps/crates/rustls-0.23.40/
# `meta/DEPS.tsv` in each casket maps component -> ecosystem/name/version/dir.
#
# A component whose casket carries no source at all gets a single
# SOURCE-NOT-COLLECTED.txt instead of an empty directory: that is routine for
# Phase B-operand (97 of 146 layered-4.18 products as of 2026-07-29) and an
# empty project reads to a user as a broken index, since /xref/<proj>/<name>/
# 404s. The note names the reason per component and, where the payload happens
# to carry the same repo, the ocp-<minor> project that has the exact commit.
#
# Only minors listed in config/opengrok-minors.txt are staged. Unlisted
# minors remain searchable via ripgrep through casket-mcp.
#
# Within an allowed minor, only the newest `keep-patches:` z-stream releases
# are staged (default 1). Phase A's swap is deliberately additive -- a patch
# bump is a new mountpoint and the old patch stays live forever, because
# browsing an exact past patch offline is the point of the caskets
# (casket-swap.sh "Mount naming"). Nothing retires those, so without a cap the
# project list grows without bound, and an ocp-<patch> project costs ~33G of
# SSD (19G index + 14G xref, measured 2026-07-29) against ~2.6G of HDD for the
# casket itself. The cap bounds the *index* only: every patch stays mounted
# under /srv/sources-ocp<patch> and stays reachable via ripgrep/casket-mcp.
# Applies to the patch-scoped phases (A: ocp-*, A-rpm: srpms-*);
# B/B-operand are minor-scoped and unaffected.
#
# Dropping a patch out of the cap leaves its index/xref behind under
# /srv/opengrok-data. Those orphans are only reported unless pruning is asked
# for, and pruning is bound to a reviewed plan manifest (#23, same format as
# casket-swap.sh / casket-cleanup.sh; lib-stage.sh documents it):
#
#   stage-sources.sh --dry-run --plan-out /tmp/prune.json   # or a real run + --plan-out
#   stage-sources.sh --apply-plan /tmp/prune.json           # delete exactly that
#
# The plan pins the exact index/xref paths AND the staged project set they
# were judged against. --apply-plan does not re-stage: it recomputes the
# orphans against the currently published tree and deletes nothing unless the
# result is identical to the plan, so a re-stage or mount change between
# review and apply is caught. A plain --prune-index (delete whatever is orphaned
# after this run's staging) is refused unless --unpinned says so explicitly.
#
# The symlink targets are absolute /srv paths, so the OpenGrok container must
# see this staging tree, the generation dirs AND the underlying /srv/sources-*
# mounts at their real paths, and be told `--canonicalRoot /srv/` so it follows
# the links. run-opengrok.sh does that automatically (one ro,rslave bind of the
# parent /srv by default).
#
# Generations, not in-place rebuilds (2026-12): each run builds a complete new
# tree under $STAGE_GEN_ROOT (default $STAGE_DIR.gen), then publishes it by
# atomically re-pointing per-project symlinks $STAGE_DIR/<proj> -> <gen>/<proj>
# (lib-stage.sh: publish_generation). $STAGE_DIR stays a real directory with a
# stable inode. The running container never sees a partial tree, and a run that
# dies mid-build leaves the previous generation published. The newest
# $STAGE_KEEP_PREVIOUS older generations (default 1) are kept, the rest deleted.
# The first run on a host still carrying the old in-place layout moves those
# real project dirs into $STAGE_GEN_ROOT/legacy-<stamp>/ (pruned like any
# other generation on a later run).
#
# --dry-run builds the would-be tree in a throwaway temp dir, prints the
# project diff against the published tree (stage-diff.py: + added, - removed,
# ~ changed) and the orphan report, and changes nothing on the host. It needs
# no root.
#
# Idempotent: rebuilds the whole tree from scratch each run. Needs root to
# write under /srv (re-execs itself via sudo unless the targets are writable).
#
set -euo pipefail

ORIG_ARGS=("$@")
PRUNE_INDEX=0
DRY_RUN=0
UNPINNED=0
PLAN_OUT=""
APPLY_PLAN=""
USAGE="stage-sources.sh [--dry-run] [--plan-out FILE] | --apply-plan FILE | --prune-index --unpinned"
usage_die() { echo "stage-sources.sh: $*" >&2; echo "usage: $USAGE" >&2; exit 2; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --prune-index) PRUNE_INDEX=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --unpinned) UNPINNED=1; shift ;;
    --plan-out|--apply-plan)
      [ "$#" -ge 2 ] && [ -n "$2" ] || usage_die "$1 requires a file argument"
      if [ "$1" = --plan-out ]; then PLAN_OUT="$2"; else APPLY_PLAN="$2"; fi
      shift 2 ;;
    --expected-orphans)
      usage_die "--expected-orphans was replaced by plan manifests: run with --plan-out FILE (e.g. --dry-run --plan-out FILE), review it, then --apply-plan FILE" ;;
    -h|--help) echo "usage: $USAGE"; exit 0 ;;
    *) usage_die "unknown argument: $1" ;;
  esac
done
if [ -n "$APPLY_PLAN" ]; then
  # --apply-plan only deletes the planned orphans; it never (re)stages.
  [ "$DRY_RUN" -eq 0 ] && [ -z "$PLAN_OUT" ] && [ "$UNPINNED" -eq 0 ] \
    || usage_die "--apply-plan cannot be combined with --dry-run, --plan-out or --unpinned"
  PRUNE_INDEX=1
fi
[ -n "$PLAN_OUT" ] && [ "$UNPINNED" -eq 1 ] && usage_die "--plan-out writes a plan and deletes nothing; it cannot be combined with --unpinned"
if [ "$PRUNE_INDEX" -eq 1 ] && [ -z "$APPLY_PLAN" ] && [ "$DRY_RUN" -eq 0 ] && [ -z "$PLAN_OUT" ] && [ "$UNPINNED" -eq 0 ]; then
  usage_die "--prune-index needs a reviewed plan: run with --plan-out FILE, then --apply-plan FILE (or pass --unpinned to delete whatever is orphaned after this run)"
fi
# What this invocation will actually delete: an applied plan, or an explicit
# --unpinned prune after a real staging run. A dry-run or --plan-out never does.
DELETES=0
if [ -n "$APPLY_PLAN" ] || { [ "$PRUNE_INDEX" -eq 1 ] && [ "$UNPINNED" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; }; then
  DELETES=1
fi

STAGE_DIR="${STAGE_DIR:-/srv/opengrok-src}"
STAGE_GEN_ROOT="${STAGE_GEN_ROOT:-${STAGE_DIR}.gen}"
STAGE_KEEP_PREVIOUS="${STAGE_KEEP_PREVIOUS:-1}"
SRV_ROOT="${SRV_ROOT:-/srv}"
DATA_DIR="${DATA_DIR:-/srv/opengrok-data}"

case "$STAGE_KEEP_PREVIOUS" in
  ''|*[!0-9]*) echo "STAGE_KEEP_PREVIOUS must be a non-negative integer, got '$STAGE_KEEP_PREVIOUS'" >&2; exit 2 ;;
esac

# Writing under /srv requires root; re-exec via sudo if needed. A dry-run only
# reads, and a staging root the caller can already write (tests, a non-/srv
# STAGE_DIR) needs no escalation -- unless index data is to be deleted
# (--apply-plan / --prune-index --unpinned), which the rootless container's
# subuid owns.
writable_target() {
  local d
  for d in "$STAGE_DIR" "$STAGE_GEN_ROOT"; do
    if [ -e "$d" ]; then [ -w "$d" ] || return 1
    else [ -w "$(dirname "$d")" ] || return 1
    fi
  done
}
# Index data the caller owns outright (tests); production data belongs to the
# container's subuid, so this is false there and deletion goes through sudo.
owned_data() {
  local d
  [ -O "$DATA_DIR" ] || return 1
  for d in "$DATA_DIR/index" "$DATA_DIR/xref"; do
    [ ! -e "$d" ] || { [ -O "$d" ] && [ -w "$d" ]; } || return 1
  done
}
if [ "$(id -u)" -ne 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  if { [ "$DELETES" -eq 1 ] && ! owned_data; } || { [ -z "$APPLY_PLAN" ] && ! writable_target; }; then
    exec sudo "$0" "${ORIG_ARGS[@]}"
  fi
fi
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${CONFIG_DIR:-$SCRIPT_DIR/../../config}"
# shellcheck source=lib-stage.sh
source "$SCRIPT_DIR/lib-stage.sh"   # cap_patches, is_kept, payload_only, link_git_phase, plans

log() { printf '[stage-sources] %s\n' "$*" >&2; }

if [ -n "$APPLY_PLAN" ] || [ -n "$PLAN_OUT" ]; then
  command -v jq >/dev/null 2>&1 || { log "ERROR: jq is required for plan manifests"; exit 1; }
fi

# prune_listed <newline-separated paths> — delete them, logging sizes.
prune_listed() {
  local d
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    log "pruning $d ($(du -sh "$d" 2>/dev/null | cut -f1))"
    rm -rf -- "$d"
  done <<EOF
$1
EOF
}

# --- --apply-plan: delete exactly the reviewed orphans, nothing else -------
if [ -n "$APPLY_PLAN" ]; then
  PLANNED="$(stage_plan_load "$APPLY_PLAN")" || exit 1
  planned_dir="$(jq -r .data_dir <<<"$PLANNED")"
  if [ "$planned_dir" != "$DATA_DIR" ]; then
    log "ERROR: plan is for data_dir $planned_dir, this run uses $DATA_DIR (set DATA_DIR to match, or re-plan)"
    exit 1
  fi
  CURRENT="$(prune_plan_json "$DATA_DIR" "$STAGE_DIR")"
  if ! stage_plan_matches "$PLANNED" "$CURRENT"; then
    log "ERROR: refusing to apply a stale plan (nothing deleted); re-run with --plan-out and re-approve"
    exit 1
  fi
  n="$(jq '.orphans | length' <<<"$PLANNED")"
  if [ "$n" -eq 0 ]; then
    log "plan $APPLY_PLAN has no orphans; nothing to do"
    exit 0
  fi
  log "plan $APPLY_PLAN matches current state (plan_id $(jq -r .plan_id <<<"$PLANNED")); pruning $n orphan dir(s)"
  prune_listed "$(jq -r '.orphans[].path' <<<"$PLANNED")"
  log "orphaned index/xref pruned"
  exit 0
fi

# Load the OpenGrok minor whitelist. Fall back to all minors if the
# opengrok-specific file doesn't exist.
OPENGROK_MINORS_FILE="$CONFIG_DIR/opengrok-minors.txt"
if [ ! -f "$OPENGROK_MINORS_FILE" ]; then
  OPENGROK_MINORS_FILE="$CONFIG_DIR/minors.txt"
  log "WARNING: config/opengrok-minors.txt not found, falling back to minors.txt (all minors)"
fi
# Read into an associative array for O(1) lookup. A `keep-patches: N` line
# sets the per-minor z-stream cap; anything else is a minor.
declare -A ALLOWED_MINORS
KEEP_PATCHES_CFG=1
while IFS= read -r line; do
  line="${line%%#*}"         # strip comments
  line="${line// /}"         # strip whitespace
  [ -z "$line" ] && continue
  case "$line" in
    keep-patches:*) KEEP_PATCHES_CFG="${line#keep-patches:}"; continue ;;
  esac
  ALLOWED_MINORS["$line"]=1
done < "$OPENGROK_MINORS_FILE"
# Env wins over the config file (for one-off full re-stages).
KEEP_PATCHES="${KEEP_PATCHES:-$KEEP_PATCHES_CFG}"
case "$KEEP_PATCHES" in
  ''|*[!0-9]*) log "ERROR: keep-patches must be a non-negative integer, got '$KEEP_PATCHES'"; exit 2 ;;
esac
log "OpenGrok minors: ${!ALLOWED_MINORS[*]}"
if [ "$KEEP_PATCHES" -eq 0 ]; then
  log "keep-patches: 0 (unlimited — every mounted patch is staged)"
else
  log "keep-patches: $KEEP_PATCHES newest z-stream per minor (older patches stay mounted, ripgrep-only)"
fi

# Check whether a minor (e.g. "4.20") or patch version (e.g. "4.20.27")
# is in the whitelist.
is_allowed() {
  local ver="$1"
  # exact match (minor)
  [ "${ALLOWED_MINORS[$ver]+_}" ] && return 0
  # patch version -> strip last dot segment to get minor
  local minor="${ver%.*}"
  [ "${ALLOWED_MINORS[$minor]+_}" ] && return 0
  return 1
}

# strip_sha / link_git_phase live in lib-stage.sh (tests/test_stage.sh).
#
# link_git_phase returns 1 when the casket carried no source for that component.
# Rather than leave the path 404ing (which reads as an indexing bug -- it was
# reported as one on 2026-07-30 for layered-4.18/service-registry-operator), the
# project gets a single explanatory text file naming, per component, why there
# is no tree and where the source can be found instead. That costs ~1KB of index
# against ~20G/minor for the alternative of symlinking the Phase A copies in
# (1.6G of shared infra source x ~13 index+xref multiplier, measured 4.18).
EMPTY=""
PHASE_A_MAP="$(mktemp)"        # minor TAB repo TAB <ocp project>/<dir>

# Where this run builds. A real run builds next to the published tree (same
# filesystem, so the final rename of the build dir is atomic and the published
# links can point at their final path); a dry-run builds in a temp dir and
# deletes it. BUILD_DIR is removed on any failure before it is published.
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$$"
if [ "$DRY_RUN" -eq 1 ]; then
  BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/stage-sources-dryrun.XXXXXX")"
  GEN_DIR=""
else
  mkdir -p "$STAGE_GEN_ROOT"
  GEN_DIR="$STAGE_GEN_ROOT/$STAMP"
  BUILD_DIR="$STAGE_GEN_ROOT/.building-$STAMP"
  # Leftovers from a run that died before publishing.
  find "$STAGE_GEN_ROOT" -mindepth 1 -maxdepth 1 -name '.building-*' -exec rm -rf -- {} +
  mkdir -p "$BUILD_DIR"
fi
RETAIN_GEN=0
PUBLISHED=0
cleanup() {
  rm -f "$PHASE_A_MAP"
  if [ "$RETAIN_GEN" -eq 0 ] && [ "$PUBLISHED" -eq 0 ] && [ -n "${BUILD_DIR:-}" ]; then rm -rf -- "$BUILD_DIR"; fi
}
trap cleanup EXIT

# stage_or_note_empty <gitdir> <projdir> [minor]
stage_or_note_empty() {
  local gitdir="$1" proj="$2" minor="${3:-}"
  if ! link_git_phase "$gitdir" "$proj"; then
    EMPTY="$EMPTY${proj#"$BUILD_DIR"/}
"
    write_source_note "$(dirname "$gitdir")" "$proj/SOURCE-NOT-COLLECTED.txt" \
      "$minor" "$(basename "$proj")"
  fi
}

# write_source_note <casket-component-dir> <note-file> <minor> <name>
# <casket-component-dir> is the dir holding git/ and meta/ on the mount.
write_source_note() {
  local casket="$1" note="$2" minor="${3:-}" name="$4"
  mkdir -p "$(dirname "$note")"
  {
    printf 'No source was collected for %s.\n\n' "$name"
    printf 'This is a collection gap, not an indexing gap: the casket at\n'
    printf '  %s\n' "$casket"
    printf 'has an empty git/, so OpenGrok has nothing to index here. Per-component\n'
    printf 'reasons below, from that casket'"'"'s meta/git.tsv.\n\n'
    if [ -r "$casket/meta/git.tsv" ]; then
      awk -F'\t' -v mapf="$PHASE_A_MAP" -v minor="$minor" '
        BEGIN {
          while ((getline line < mapf) > 0) {
            split(line, f, "\t")
            if (minor != "" && f[1] == minor) where[f[2]] = f[3]
          }
        }
        {
          comp = $1; src = $2; ref = $3; ver = $5; method = $6
          if (src == "") {
            printf "  %-46s no source label on the image (method %s)\n", comp, method
            next
          }
          printf "  %-46s %s\n", comp, src
          printf "  %-46s   labelled ref %s (version %s) is not on public github\n", "", (ref == "" ? "-" : ref), (ver == "" ? "-" : ver)
          if (src in where)
            printf "  %-46s   the payload build of this repo IS indexed: %s\n", "", where[src]
        }' "$casket/meta/git.tsv"
    else
      printf '  (no meta/git.tsv in the casket)\n'
    fi
    printf '\nWhere to look instead:\n'
    printf '  - a "payload build IS indexed" line above points at the exact commit\n'
    printf '    OpenGrok already has, in the Phase A project for this release.\n'
    printf '  - dependency source is never indexed; ripgrep the mount directly, e.g.\n'
    printf '      rg -n "<pattern>" %s/deps/\n' "$casket"
    printf '  - meta/git.tsv and meta/labels.tsv on the mount are the raw record.\n'
  } > "$note"
}

# write_sidecar_readme <layered-mount> <readme> <minor> <newline-separated products>
write_sidecar_readme() {
  local mount="$1" readme="$2" minor="$3" prods="$4" prod
  {
    printf 'Products whose collected source is ONLY sidecar images (kube-rbac-proxy,\n'
    printf 'oauth-proxy, oc, CSI sidecars, ...) that the %s payload also ships.\n\n' "$minor"
    printf 'The product'"'"'s own operator/operand resolved to no source, so these trees\n'
    printf 'are not the product -- they are grouped here instead of at the top of\n'
    printf 'layered-%s/. They are still the exact builds each product ships, which\n' "$minor"
    printf 'differ from the payload commit, so they stay indexed.\n\n'
    printf 'Per product: repo, the commit it ships, and the payload build of that repo.\n\n'
    while IFS= read -r prod; do
      [ -n "$prod" ] || continue
      printf '%s\n' "$prod"
      awk -F'\t' -v mapf="$PHASE_A_MAP" -v minor="$minor" '
        BEGIN {
          while ((getline line < mapf) > 0) {
            split(line, f, "\t")
            if (f[1] == minor) where[f[2]] = f[3]
          }
        }
        FNR > 1 && $1 != "" {
          printf "  %-46s %.12s  (payload: %s)\n", $2, $3, where[$2]
        }' "$mount/$prod/git/INDEX.tsv"
      printf '\n'
    done <<< "$prods"
  } > "$readme"
}

if [ "$DRY_RUN" -eq 1 ]; then
  log "DRY RUN: building the would-be staging tree in $BUILD_DIR (nothing under $STAGE_DIR is touched)"
else
  log "building staging generation $STAMP (published to $STAGE_DIR when complete)"
fi
# $STAGE_DIR itself is never removed or recreated: it is bind-mounted into the
# running OpenGrok container, and a bind mount resolves to an inode, so
# `rm -rf $STAGE_DIR && mkdir` would leave the container looking at the deleted
# one (/opengrok/src empty, every /xref/ 404 -- 2026-07-30). The build happens
# off to the side and only the per-project symlinks inside it change.

# Phase A comes in two layouts (issue #40):
#   per-patch  /srv/sources-ocp<ver>/           (ver like 4.20.22 -- three dotted
#              parts; the *.*.* glob excludes "<minor>-operators" and srpms)
#   per-minor  /srv/sources-ocp<minor>/by-ocp/<ver>/  one view per collected
#              patch, laid out like a per-patch root; git/<dir> link into the
#              minor's pooled git/
# Either way a patch is one project: ocp-<minor> for the newest kept patch of
# the minor, ocp-<ver> for older ones kept by keep-patches > 1 (project_name,
# issue #53). A patch present in both (mid-migration) is staged from the
# per-minor view, the casket that replaces it.
# write_version <projdir> <patch> <source>: the project name no longer carries
# the patch (project_name), so record which release the tree is. Skipped when
# the project was not created (no source tree at all).
write_version() {
  [ -d "$1" ] || return 0
  printf '%s\n# staged from %s\n' "$2" "$3" > "$1/_version.txt"
}

declare -A A_UNIT=()
for m in "$SRV_ROOT"/sources-ocp[0-9]*.[0-9]*.[0-9]*; do
  [ -d "$m/git" ] || continue
  case "$m" in *-operators) continue ;; esac
  A_UNIT["$(basename "$m" | sed -E 's/^sources-ocp//')"]="$m"
done
for m in "$SRV_ROOT"/sources-ocp[0-9]*.[0-9]*/by-ocp/[0-9]*.[0-9]*.[0-9]*; do
  [ -f "$m/git/INDEX.tsv" ] || continue
  # As casket-mcp: the parent is exactly sources-ocp<x.y> and the view is
  # one of its <x.y>.<z> patches -- a stray name must not shadow a real mount.
  v="$(basename "$m")"; parent="$(basename "$(dirname "$(dirname "$m")")")"
  minor="${parent#sources-ocp}"
  case "$minor" in *[!0-9.]*|*.*.*|'') continue ;; esac
  case "$v" in "$minor".*) ;; *) continue ;; esac
  case "${v#"$minor".}" in *[!0-9]*|'') continue ;; esac
  A_UNIT["$v"]="$m"
done
a_all=""
for ver in "${!A_UNIT[@]}"; do
  is_allowed "$ver" || { log "Phase A: ocp-$ver (skipped — minor not in whitelist)"; continue; }
  a_all="$a_all$ver
"
done
a_keep="$(printf '%s' "$a_all" | cap_patches "$KEEP_PATCHES")"
for ver in $(printf '%s' "$a_all" | sort -V); do
  if ! is_kept "$ver" "$a_keep"; then
    log "Phase A: ocp-$ver (skipped — not among the newest $KEEP_PATCHES patches of $(track_of "$ver"); still mounted at ${A_UNIT[$ver]})"
    continue
  fi
  proj="$(project_name ocp "$ver" "$a_keep")"
  log "Phase A: $proj ($ver)"
  stage_or_note_empty "${A_UNIT[$ver]}/git" "$BUILD_DIR/$proj" "${ver%.*}"
  write_version "$BUILD_DIR/$proj" "$ver" "${A_UNIT[$ver]}"
  # repo -> staged project path, so a layered product that could not fetch a
  # repo can at least point at the payload build of it. Only 17 of the 82
  # unfetchable layered-4.18 repos are in the payload (measured 2026-07-30) --
  # metallb, sriov-*, velero, ViaQ/*, migtools/* are layered-only and are NOT
  # covered by Phase A, so this is a partial pointer, never a substitute.
  # Keyed by minor: a layered-4.18 product must be pointed at ocp-4.18, never
  # at another minor's payload.
  idx="${A_UNIT[$ver]}/git/INDEX.tsv"
  [ -r "$idx" ] && awk -F'\t' -v p="$proj" -v m="${ver%.*}" 'FNR>1 && $2!="" {
      d=$1; sub(/-[0-9a-f]{7,40}$/, "", d); print m"\t"$2"\t"p"/"d
  }' "$idx" >> "$PHASE_A_MAP"
done
sort -u -o "$PHASE_A_MAP" "$PHASE_A_MAP"

# Phase B: /srv/sources-ocp<minor>-operators/  (minor like 4.20).
# The certified/community catalog mounts also match this glob. They are no
# longer indexed (issue #53: third-party catalogs, rebuilt on demand, never
# registry-tracked, and already lagging a minor behind), so skip them
# explicitly -- falling through would stage them as "operators-4.20-certified".
for m in "$SRV_ROOT"/sources-ocp[0-9]*-operators; do
  [ -d "$m/git" ] || continue
  base="$(basename "$m" | sed -E 's/^sources-ocp//; s/-operators$//')"
  case "$base" in
    *-certified|*-community)
      log "Phase B: $(basename "$m") (skipped — certified/community are not indexed)"
      continue ;;
  esac
  minor="$base"; proj="operators-$minor"
  is_allowed "$minor" || { log "Phase B: $proj (skipped)"; continue; }
  log "Phase B: $proj"
  stage_or_note_empty "$m/git" "$BUILD_DIR/$proj" "$minor"
done

# Phase B-operand: /srv/sources-layered-ocp<minor>/<product>/git/  (cnv/acs/mce/...)
#   -> layered-<minor>/<product>/<clean-name>  (one project per minor, product subdirs)
#
# Only products with source of their own sit at the top of layered-<minor>/.
# Two kinds are grouped out of the way, because at the top they made the
# listing unreadable (4.20: 29 stubs of ~16 lines and 25 sidecar-only products
# among 149, reported 2026-09-25):
#   _not-collected/<product>.txt  no tree at all (the SOURCE-NOT-COLLECTED note)
#   _sidecar-only/<product>/      only payload-repo sidecar builds (payload_only);
#                                 still symlinked and indexed, since none is the
#                                 payload commit
PROMOTE_LIST="$CONFIG_DIR/opengrok-promote-submodules.txt"
for m in "$SRV_ROOT"/sources-layered-ocp[0-9]*; do
  [ -d "$m" ] || continue
  minor="$(basename "$m" | sed -E 's/^sources-layered-ocp//')"
  is_allowed "$minor" || { log "Phase B-operand: layered-$minor (skipped)"; continue; }
  lay="$BUILD_DIR/layered-$minor"
  sidecar=""
  for p in "$m"/*/; do
    [ -d "$p/git" ] || continue
    prod="$(basename "$p")"
    if payload_only "$p/git/INDEX.tsv" "$PHASE_A_MAP" "$minor"; then
      log "Phase B-operand: layered-$minor/_sidecar-only/$prod (payload-repo sidecars only)"
      link_git_phase "$p/git" "$lay/_sidecar-only/$prod" || true
      sidecar="$sidecar$prod
"
    else
      log "Phase B-operand: layered-$minor/$prod"
      if link_git_phase "$p/git" "$lay/$prod"; then
        # Wrapper repos (config/opengrok-promote-submodules.txt): show their
        # submodules -- ZTWIM's operator -- at the product level.
        python3 "$SCRIPT_DIR/promote-submodules.py" "${p%/}" "$lay/$prod" "$PROMOTE_LIST" \
          || log "  WARNING: promote-submodules failed for $prod (wrapper left as-is)"
      else
        EMPTY="${EMPTY}layered-$minor/_not-collected/$prod
"
        write_source_note "${p%/}" "$lay/_not-collected/$prod.txt" "$minor" "$prod"
      fi
    fi
  done
  if [ -n "$sidecar" ]; then
    write_sidecar_readme "$m" "$lay/_sidecar-only/README.txt" "$minor" "$sidecar"
  fi
done

# Phase A-rpm: stage SRPMs as ONE PROJECT PER OCP VERSION (srpms-<minor>[-variant]
# for the newest kept patch, srpms-<ver> for older ones -- project_name), to
# mirror the Phase A/B git layout (ocp-<minor>, operators-<minor>). Each project
# is exactly that release's SRPM set, taken from by-ocp/<ver>/<name> ->
# srpms/<NEVR>. Unlike git sources, SRPMs are heavily shared across minors, so
# a shared NEVR gets indexed once per version project it appears in (~1.55x the
# unique count for the 3 whitelisted minors) — the cost of the per-version view.
#
# Within a single version the by-ocp entry names are already clean and unique
# (bare "kernel"/"samba", with an NEVR suffix only on the rare (V,R)-collision
# second package), so we use them verbatim — no cross-version dedup, hence none
# of the "first minor wins, later versions dropped" bug the old single-project
# staging had (bare "samba" pinned to 4.18's 4.19.4, hiding 4.20/4.22's 4.23.5).
srpms_dir="$SRV_ROOT/sources-ocp-srpms"
if [ -d "$srpms_dir/by-ocp" ]; then
  s_all=""
  for ocp_ver in "$srpms_dir"/by-ocp/*/; do
    [ -d "$ocp_ver" ] || continue
    ver="$(basename "$ocp_ver")"
    is_allowed "$ver" || continue
    s_all="$s_all$ver
"
  done
  s_keep="$(printf '%s' "$s_all" | cap_patches "$KEEP_PATCHES")"
  for ver in $(printf '%s' "$s_all" | sort -V); do
    if ! is_kept "$ver" "$s_keep"; then
      log "Phase A-rpm: srpms-$ver (skipped — not among the newest $KEEP_PATCHES patches of $(track_of "$ver"))"
      continue
    fi
    ocp_ver="$srpms_dir/by-ocp/$ver/"
    pname="$(project_name srpms "$ver" "$s_keep")"
    proj="$BUILD_DIR/$pname"
    mkdir -p "$proj"
    n=0
    for pkg in "$ocp_ver"*/; do
      [ -L "$pkg" ] || [ -d "$pkg" ] || continue
      real="$(readlink -f "$pkg")"
      [ -d "$real" ] || continue
      name="$(basename "$pkg")"   # by-ocp clean per-release name (kernel/samba/...)
      ln -sfn "$real" "$proj/$name"
      n=$((n + 1))
    done
    write_version "$proj" "$ver" "$srpms_dir/by-ocp/$ver"
    log "Phase A-rpm: $pname ($ver, $n SRPMs)"
  done
else
  log "Phase A-rpm: srpms (skipped — by-ocp/ not found)"
fi

log "built. projects:"
ls -1 "$BUILD_DIR" >&2

# --- symlink cycles ------------------------------------------------------
# A cycle anywhere under the staged tree makes OpenGrok's post-index cleanup
# (PendingFileCompleter.findFilelessChildren) recurse without bound: no cycle
# check, no depth limit, no log line -- one core at 100% forever, which reads
# as "still indexing". srpms-4.22.4 burned 2h50m of CPU that way on
# 2026-08-08 before it was killed by hand; the culprit was fwupd-2.0.19's mock
# sysfs fixture. Cheap to detect here, expensive to diagnose later.
#
# Reported, not fatal: the fix is to add the subtree to
# config/opengrok-ignore.txt (which run-opengrok.sh feeds to the indexer as
# -i), and that is a judgement call about which source stops being browsable.
# A cycle already covered by the ignore list still shows up here, because this
# scan does not parse the patterns -- so cross-check before acting.
if [ "${SKIP_CYCLE_CHECK:-0}" = "1" ]; then
  log "symlink cycle check skipped (SKIP_CYCLE_CHECK=1)"
elif ! command -v python3 >/dev/null 2>&1; then
  log "WARNING: python3 not found — symlink cycle check skipped"
else
  log "scanning the staged tree for symlink cycles (walks every indexed file; minutes)"
  cycles="$("$SCRIPT_DIR/find-symlink-cycles.py" -q "$BUILD_DIR" || true)"
  if [ -n "$cycles" ]; then
    log "SYMLINK CYCLES FOUND ($(printf '%s\n' "$cycles" | grep -c .)) — the indexer will"
    log "  spin forever on these unless the subtree is in config/opengrok-ignore.txt:"
    printf '%s\n' "$cycles" | sed 's/^/[stage-sources]   /' >&2
  else
    log "no symlink cycles under $BUILD_DIR"
  fi
fi

if [ -n "$EMPTY" ]; then
  log "no source collected — SOURCE-NOT-COLLECTED.txt written instead ($(printf '%s' "$EMPTY" | grep -c . ) entries):"
  printf '%s' "$EMPTY" | sed 's/^/[stage-sources]   /' >&2
fi

# --- diff / publish ------------------------------------------------------
# Both paths print the project diff against what is published now. A dry-run
# stops there; a real run renames the build to its final generation name
# (atomic, same directory) and re-points the per-project links at it.
log "project changes against the published tree ($STAGE_DIR):"
python3 "$SCRIPT_DIR/stage-diff.py" "$STAGE_DIR" "$BUILD_DIR" | sed 's/^/[stage-sources]   /' >&2 \
  || log "WARNING: stage-diff.py failed — diff not shown"

if [ "$DRY_RUN" -eq 1 ]; then
  TREE_REF="$BUILD_DIR"   # orphans are judged against the would-be tree
else
  mv -- "$BUILD_DIR" "$GEN_DIR"
  BUILD_DIR="$GEN_DIR"
  if [ -e "$STAGE_DIR" ] && [ -L "$STAGE_DIR" ]; then
    # A symlinked root would be resolved once by podman and by OpenGrok's
    # source-root canonicalisation; refuse rather than half-work.
    log "ERROR: $STAGE_DIR is a symlink; it must be a real directory (see lib-stage.sh: generation swap)"
    exit 1
  fi
  # Retain $GEN_DIR once link switching starts so a partial failure never
  # leaves live project links dangling.
  RETAIN_GEN=1
  publish_generation "$GEN_DIR" "$STAGE_DIR" "$STAGE_GEN_ROOT/legacy-$STAMP"
  PUBLISHED=1
  log "published generation $STAMP to $STAGE_DIR"
  prune_generations "$STAGE_GEN_ROOT" "$GEN_DIR" "$STAGE_KEEP_PREVIOUS"
  TREE_REF="$STAGE_DIR"
fi

# --- orphaned index/xref -------------------------------------------------
# A project that dropped out of the whitelist or the keep-patches cap leaves
# its index and xref behind under $DATA_DIR (~33G for an ocp-<patch>). The
# webapp forgets the project once it is gone from the source root, so these
# are dead weight, but deleting index data is not this script's job by
# default -- report them, write a reviewable plan with --plan-out, and delete
# only via --apply-plan (or an explicit --prune-index --unpinned).
orphans="$(orphan_paths "$DATA_DIR" "$TREE_REF")"

if [ -z "$orphans" ]; then
  log "no orphaned index/xref under $DATA_DIR"
elif [ "$DELETES" -eq 1 ]; then
  log "pruning orphaned index/xref WITHOUT a reviewed plan (--unpinned)"
  prune_listed "$orphans"
  log "orphaned index/xref pruned"
else
  if [ "$DRY_RUN" -eq 1 ]; then
    log "DRY RUN: orphaned index/xref once this tree is published (nothing deleted):"
  else
    log "orphaned index/xref (no longer staged; nothing deleted):"
  fi
  log "orphan projects: $(printf '%s\n' "$orphans" | while IFS= read -r d; do basename "$d"; done | sort -u | paste -sd, -)"
  printf '%s\n' "$orphans" | while IFS= read -r d; do
    log "  $d ($(du -sh "$d" 2>/dev/null | cut -f1))"
  done
fi

if [ -n "$PLAN_OUT" ]; then
  PLAN="$(prune_plan_json "$DATA_DIR" "$TREE_REF")"
  plan_id="$(stage_plan_write "$PLAN_OUT" "$PLAN")" || { log "ERROR: failed to write plan $PLAN_OUT"; exit 1; }
  log "prune plan written to $PLAN_OUT (plan_id $plan_id, $(jq '.orphans | length' <<<"$PLAN") orphan dir(s); nothing deleted)"
  if [ "$DRY_RUN" -eq 1 ]; then
    log "  judged against the would-be tree: --apply-plan only matches once a real run has published it"
  fi
  log "  review it, then: $0 --apply-plan $PLAN_OUT"
elif [ -n "$orphans" ] && [ "$DELETES" -eq 0 ]; then
  log "to delete them: re-run with --plan-out FILE, review it, then --apply-plan FILE"
fi

if [ "$DRY_RUN" -eq 1 ]; then
  log "DRY RUN complete: nothing under $STAGE_DIR, $STAGE_GEN_ROOT or $DATA_DIR was changed"
fi
