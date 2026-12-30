#!/bin/bash
# Build a per-minor Phase A casket (issue #40): every collected z-stream patch
# of one OCP minor in one image, trees and deps pooled, one by-ocp/<patch>/
# view per patch. Layout and merge rules: scripts/lib-minor.sh.
#
# Usage: package-minor.sh -m 4.20 [--base DIR] --add PATCH=DIR [--add ...] [-o OUTDIR] [--artifact-out FILE]
#
#   --base DIR      an existing per-minor casket root (normally the live mount
#                   /srv/sources-ocp<minor>); all its patches are kept
#   --add PATCH=DIR a per-patch casket root to add as by-ocp/<PATCH>/: a
#                   package.sh --stage-only stage, or a mounted legacy
#                   /srv/sources-ocp<PATCH>. Repeatable. A patch already in
#                   --base is replaced by the added one.
#
# Produces <outdir>/casket-<YYYYMMDD>-ocp<minor>.<ext>.
#
# Needs fuse-overlayfs (no root): the pool is a merged view over the inputs,
# never a copy. CASKET_MINOR_ASSEMBLE=copy copies instead (tests, tiny inputs).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
# shellcheck source=lib-minor.sh
source "$SCRIPT_DIR/lib-minor.sh"

print_usage() { sed -n '6,15p' "$0" | sed 's/^# \{0,1\}//'; }

MINOR=""; BASE=""; OUTROOT="${CASKET_OUT}"; ARTIFACT_OUT=""
ADD_PATCH=(); ADD_DIR=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        -m|--minor) MINOR="$2"; shift 2 ;;
        --base)     BASE="$(realpath -e -- "$2")" || die "--base: no such dir: $2"; shift 2 ;;
        --add)      [[ "$2" == *=* ]] || die "--add wants PATCH=DIR, got: $2"
                    # Absolute: it is a fuse-overlayfs lowerdir and is recorded
                    # as provenance in PATCHES.tsv.
                    d="$(realpath -e -- "${2#*=}")" || die "--add ${2%%=*}: no such dir: ${2#*=}"
                    ADD_PATCH+=("${2%%=*}"); ADD_DIR+=("$d"); shift 2 ;;
        -o|--outdir) OUTROOT="$2"; shift 2 ;;
        --artifact-out) ARTIFACT_OUT="$2"; shift 2 ;;
        -h|--help)  print_usage; exit 0 ;;
        *) die "unknown arg: $1" ;;
    esac
done
[[ "$MINOR" =~ ^[0-9]+\.[0-9]+$ ]] || die "minor required (-m X.Y), got: '$MINOR'"
(( ${#ADD_PATCH[@]} )) || [[ -n "$BASE" ]] || die "nothing to package: give --base and/or --add"
[[ "${CASKET_MINOR_ASSEMBLE:-fuse}" == "copy" ]] || require_cmd fuse-overlayfs

if [[ -n "$BASE" ]]; then
    [[ -d "$BASE/by-ocp" ]] || die "--base is not a per-minor casket (no by-ocp/): $BASE"
    [[ ! -e "$BASE/git/INDEX.tsv" ]] || die "--base has a root git/INDEX.tsv -- a per-patch casket, not a per-minor one: $BASE"
fi
declare -A seen=()
for i in "${!ADD_PATCH[@]}"; do
    p="${ADD_PATCH[$i]}"
    minor_patch_ok "$MINOR" "$p" || die "--add $p is not a $MINOR.z patch"
    [[ -z "${seen[$p]+_}" ]] || die "--add $p given twice"
    seen[$p]=1
    minor_check_unit "${ADD_DIR[$i]}"
done

# A second build of the minor on the same UTC day gets the same name -- most
# likely the live casket, which is also --base. Overwriting it would leave the
# live and the new entry on one artifact_path, and casket-cleanup would later
# delete the live casket as the retired one's file. Checked before any work.
OUT="$OUTROOT/casket-$(date -u +%Y%m%d)-ocp${MINOR}.$(casket_ext)"
[[ ! -e "$OUT" ]] || die "$OUT already exists (today's build of $MINOR, possibly the live casket); move it aside or pass -o DIR"

# Added units in overlay priority order: newest patch first.
mapfile -t ORDER < <(for i in "${!ADD_PATCH[@]}"; do printf '%s\t%s\n' "${ADD_PATCH[$i]}" "$i"; done \
    | sort -t$'\t' -k1,1Vr | cut -f2)

TMPBASE="${CASKET_REPACK_TMP:-$CASKET_WORK/.repack-tmp}"
mkdir -p "$TMPBASE"
WORK=$(mktemp -d -p "$TMPBASE" minor.XXXXXX)
cleanup() { minor_cleanup; rm -rf "$WORK"; }
trap cleanup EXIT
ROOT="$WORK/root"; VIEWS="$WORK/views"
mkdir -p "$ROOT/meta" "$VIEWS"   # VIEWS becomes ROOT/by-ocp

log "building ${#ADD_PATCH[@]} by-ocp view(s)"
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
: > "$WORK/added.tsv"
for i in "${ORDER[@]}"; do
    minor_make_view "${ADD_DIR[$i]}" "$VIEWS/${ADD_PATCH[$i]}"
    printf '%s\t%s\t%s\n' "${ADD_PATCH[$i]}" "$now" "${ADD_DIR[$i]}" >> "$WORK/added.tsv"
done
minor_patches_tsv "${BASE:+$BASE/meta/PATCHES.tsv}" "$WORK/added.tsv" > "$ROOT/meta/PATCHES.tsv"

# by-ocp/ is real, not an overlay: a view is symlinks plus a small meta/, and
# a re-added patch must REPLACE its old view -- an overlay would union the two
# and keep the old build's links beside the new ones.
if [[ -n "$BASE" ]]; then
    for d in "$BASE"/by-ocp/*/; do
        [[ -d "$d" ]] || continue
        p="$(basename "$d")"
        [[ -n "${seen[$p]+_}" ]] && continue
        cp -a "${d%/}" "$VIEWS/$p"
    done
fi

# Every view the image will carry must have a PATCHES.tsv row and vice versa;
# a base without PATCHES.tsv (hand-built) still gets its views listed.
if [[ -n "$BASE" ]]; then
    for d in "$BASE"/by-ocp/*/; do
        [[ -d "$d" ]] || continue
        p="$(basename "$d")"
        grep -q "^${p//./\\.}"$'\t' "$ROOT/meta/PATCHES.tsv" \
            || printf '%s\t\t%s\n' "$p" "$BASE" >> "$ROOT/meta/PATCHES.tsv"
    done
fi
mapfile -t PATCHES < <(awk -F'\t' '!/^#/ && NF {print $1}' "$ROOT/meta/PATCHES.tsv" | sort -V)
(( ${#PATCHES[@]} )) || die "nothing to package: no --add and --base has no patches"
LATEST="${PATCHES[${#PATCHES[@]}-1]}"

cat > "$ROOT/meta/README.txt" <<EOF
casket-ocp ${MINOR} (per-minor)
Generated: ${now}
Phase: A (upstream git tarballs), all collected ${MINOR}.z patches
Patches: ${PATCHES[*]}
Latest:  ${LATEST}

Layout:
  by-ocp/<patch>/   one release, laid out like a single-patch casket:
                      git/INDEX.tsv, git/<dir> (-> the pool), by-component/,
                      by-repo/, deps (-> the pool), meta/ (MANIFEST.json,
                      images.tsv, commits.tsv, release.json, DEPS.tsv,
                      SUBMODULES.tsv, sbom.cdx.json, README.txt ...).
                    Start here: by-ocp/${LATEST}/by-component/<name>
  git/<dir>/        source trees of every patch, one per (repo, commit);
                    which patch ships a tree is in by-ocp/<patch>/git/INDEX.tsv
  deps/             dependency sources of every patch (by-ocp/<patch>/meta/DEPS.tsv
                    says which ones a patch uses)
  meta/PATCHES.tsv  patch | added_at | source
EOF
chmod -R a+rX "$ROOT" "$VIEWS"

lowers_of() {   # lowers_of <subdir> -- added units (newest first), then base
    local i
    for i in "${ORDER[@]}"; do printf '%s\n' "${ADD_DIR[$i]}/$1"; done
    [[ -n "$BASE" ]] && printf '%s\n' "$BASE/$1"
    return 0
}
log "assembling pool (${CASKET_MINOR_ASSEMBLE:-fuse})"
mapfile -t L < <(lowers_of git);  minor_assemble_one "$ROOT/git"  "$WORK/ov-git"  "${L[@]}"
mapfile -t L < <(lowers_of deps); minor_assemble_one "$ROOT/deps" "$WORK/ov-deps" "${L[@]}"
mv "$VIEWS" "$ROOT/by-ocp"
# The per-patch indexes live in the views; see lib-minor.sh for why the pool
# root must not carry one.
rm -f "$ROOT/git/INDEX.tsv"

# Every view resolves into the pool.
broken=0
for p in "${PATCHES[@]}"; do
    [[ -f "$ROOT/by-ocp/$p/git/INDEX.tsv" ]] || { log "missing view: by-ocp/$p"; broken=$((broken+1)); continue; }
    while IFS= read -r l; do
        [[ -e "$l" ]] || { log "dangling: ${l#"$ROOT"/}"; broken=$((broken+1)); }
    done < <(find "$ROOT/by-ocp/$p/git" -maxdepth 1 -type l)
done
(( broken == 0 )) || die "$broken broken view entr(y/ies); refusing to package"

mkdir -p "$OUTROOT"
log "building casket image (${CASKET_FORMAT}) -> $OUT  [${#PATCHES[@]} patches, latest $LATEST]"
# Not casket_finalize: its chmod -R would copy every pooled file up into the
# overlay. Every input is already a+rX (casket mounts, or package.sh stages).
casket_mkfs "$ROOT" "$OUT" -Xdict-size 100% || die "casket_mkfs failed: $OUT"
[[ -s "$OUT" ]] || die "casket_mkfs produced no output: $OUT"
record_artifact "$OUT" "$ARTIFACT_OUT"
log "final: $OUT ($(numfmt --to=iec --suffix=B "$(stat -c%s "$OUT")"))"
