#!/bin/bash
# Regression tests for the OpenGrok staging generation swap and --dry-run
# (opengrok/scripts/lib-stage.sh publish_generation/prune_generations,
# stage-diff.py, and stage-sources.sh end to end against a fake /srv).
# Network-free, no root, no podman.
#
# Run: bash tests/test_stage_swap.sh   (exit 0 = pass)
# shellcheck disable=SC2034  # variables are read inside check's eval strings
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OG="$HERE/../opengrok/scripts"
# shellcheck source=../opengrok/scripts/lib-stage.sh
source "$OG/lib-stage.sh"
log() { :; }

fail=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
check() { if eval "$2"; then pass "$1"; else bad "$1"; fi; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

echo "# atomic_symlink"
mkdir -p "$T/a/x" "$T/a/y"
atomic_symlink "$T/a/x" "$T/a/link"
check "creates a symlink" '[ "$(readlink "$T/a/link")" = "$T/a/x" ]'
atomic_symlink "$T/a/y" "$T/a/link"
check "replaces a symlink-to-dir in place (no mv-into-dir)" \
      '[ "$(readlink "$T/a/link")" = "$T/a/y" ] && [ ! -e "$T/a/y/link" ]'
check "leaves no temp link behind" '[ -z "$(find "$T/a" -name ".link.new.*")" ]'

echo "# publish_generation: first-run migration from a real staging dir"
S="$T/m/stage"; G="$T/m/gen"
mkdir -p "$S/ocp-4.20.1" "$S/gone" "$G/g1/ocp-4.20.1" "$G/g1/new-proj"
ino_before="$(ls -di "$S" | awk '{print $1}')"
touch "$S/ocp-4.20.1/old-file" "$G/g1/ocp-4.20.1/new-file"
publish_generation "$G/g1" "$S" "$G/legacy-x"
check "project became a symlink into the generation" \
      '[ -L "$S/ocp-4.20.1" ] && [ "$(readlink "$S/ocp-4.20.1")" = "$G/g1/ocp-4.20.1" ]'
check "new project published" '[ -L "$S/new-proj" ]'
check "project absent from the new generation is gone" '[ ! -e "$S/gone" ]'
check "old real dirs moved to the legacy dir, not deleted" \
      '[ -f "$G/legacy-x/ocp-4.20.1/old-file" ] && [ -d "$G/legacy-x/gone" ]'
check "staging root keeps its inode (container bind stays valid)" \
      '[ "$(ls -di "$S" | awk "{print \$1}")" = "$ino_before" ]'

echo "# publish_generation: generation to generation"
mkdir -p "$G/g2/ocp-4.20.2"
publish_generation "$G/g2" "$S" "$G/legacy-y"
check "switched to the new generation" '[ "$(readlink "$S/ocp-4.20.2")" = "$G/g2/ocp-4.20.2" ]'
check "stale symlinks removed" '[ ! -e "$S/ocp-4.20.1" ] && [ ! -L "$S/new-proj" ]'
check "no legacy dir when nothing real was displaced" '[ ! -e "$G/legacy-y" ]'

echo "# prune_generations"
P="$T/p"
g1=20260101T000000Z-1; g2=20260102T000000Z-2; g3=20260103T000000Z-3
mkdir -p "$P/$g1" "$P/$g2" "$P/$g3" "$P/legacy-$g2"
touch "$P/$g1"   # mtime must not matter: the stamp in the name decides
prune_generations "$P" "$P/$g3" 1
check "keeps current + newest previous, deletes older" \
      '[ -d "$P/$g3" ] && [ -d "$P/$g2" ] && [ ! -e "$P/$g1" ]'
check "a legacy dir never takes the keep-previous slot" '[ ! -e "$P/legacy-$g2" ]'
prune_generations "$P" "$P/$g3" 0
check "keep=0 keeps only current" '[ -d "$P/$g3" ] && [ ! -e "$P/$g2" ]'

echo "# stage-diff.py"
mkdir -p "$T/d/old/a" "$T/d/old/b" "$T/d/old/c" "$T/d/new/a" "$T/d/new/c" "$T/d/new/n"
ln -s /srv/sources-x/git/foo-1234567 "$T/d/old/a/foo"
ln -s /srv/sources-x/git/foo-1234567 "$T/d/new/a/foo"
ln -s /srv/sources-x/git/bar-1111111 "$T/d/old/c/bar"
ln -s /srv/sources-x/git/bar-2222222 "$T/d/new/c/bar"
out="$(python3 "$OG/stage-diff.py" "$T/d/old" "$T/d/new" 2>/dev/null)"
check "unchanged project not listed" '! printf "%s\n" "$out" | grep -q " a$\| a "'
check "removed project" 'printf "%s\n" "$out" | grep -qx -- "- b"'
check "added project" 'printf "%s\n" "$out" | grep -qx -- "+ n"'
check "retargeted link = changed project" 'printf "%s\n" "$out" | grep -q -- "^~ c  (+0 -0 ~1 entries)"'

echo "# stage-sources.sh end to end (fake /srv, no root)"
SRV="$T/srv"; CFG="$T/cfg"
mkdir -p "$SRV/sources-ocp4.20.1/git/etcd-0123456789ab" "$SRV/sources-ocp4.20.2/git/etcd-ba9876543210" \
         "$SRV/opengrok-data/index/ocp-4.19.9" "$CFG"
printf '4.20\nkeep-patches: 1\n' > "$CFG/opengrok-minors.txt"
run_stage() {
    STAGE_DIR="$SRV/opengrok-src" STAGE_GEN_ROOT="$SRV/opengrok-src.gen" STAGE_KEEP_PREVIOUS=1 \
    SRV_ROOT="$SRV" DATA_DIR="$SRV/opengrok-data" \
    CONFIG_DIR="$CFG" SKIP_CYCLE_CHECK=1 TMPDIR="$T" bash "$OG/stage-sources.sh" "$@" 2>"$T/stage.log"
}
# Pre-generation layout: a real dir, as left by the old in-place rebuild.
mkdir -p "$SRV/opengrok-src/ocp-4.20.0/etcd"

run_stage --dry-run; rc=$?
check "dry-run exits 0" '[ "$rc" -eq 0 ]'
check "dry-run leaves the old real dir untouched" '[ -d "$SRV/opengrok-src/ocp-4.20.0" ] && [ ! -L "$SRV/opengrok-src/ocp-4.20.0" ]'
check "dry-run does not publish anything" '[ ! -e "$SRV/opengrok-src/ocp-4.20" ] && [ ! -e "$SRV/opengrok-src.gen" ]'
check "dry-run reports the diff" 'grep -q -- "+ ocp-4.20$" "$T/stage.log" && grep -q -- "- ocp-4.20.0" "$T/stage.log"'
check "dry-run reports orphans without deleting" \
      'grep -q "orphan projects: ocp-4.19.9" "$T/stage.log" && [ -d "$SRV/opengrok-data/index/ocp-4.19.9" ]'
check "dry-run removes its temp build" '[ -z "$(find "$T" -maxdepth 1 -name "stage-sources-dryrun.*")" ]'

run_stage --dry-run --prune-index; rc=$?
check "dry-run --prune-index deletes nothing" '[ "$rc" -eq 0 ] && [ -d "$SRV/opengrok-data/index/ocp-4.19.9" ]'

run_stage; rc=$?
check "real run exits 0" '[ "$rc" -eq 0 ]'
check "staging root is still a real directory" '[ -d "$SRV/opengrok-src" ] && [ ! -L "$SRV/opengrok-src" ]'
check "project is a symlink into a generation" \
      'case "$(readlink "$SRV/opengrok-src/ocp-4.20")" in "$SRV/opengrok-src.gen/"*) true;; *) false;; esac'
check "component resolves through the generation to the casket" \
      '[ "$(readlink "$SRV/opengrok-src/ocp-4.20/etcd")" = "$SRV/sources-ocp4.20.2/git/etcd-ba9876543210" ]'
check "newest patch is named after the minor, not the patch (#53)" '[ ! -e "$SRV/opengrok-src/ocp-4.20.2" ]'
check "_version.txt records the patch" '[ "$(head -n1 "$SRV/opengrok-src/ocp-4.20/_version.txt")" = "4.20.2" ]'
check "capped-out patch not published" '[ ! -e "$SRV/opengrok-src/ocp-4.20.1" ]'
check "first-run migration moved the old real dir to legacy-*" \
      '[ ! -e "$SRV/opengrok-src/ocp-4.20.0" ] && ls -d "$SRV"/opengrok-src.gen/legacy-*/ocp-4.20.0 >/dev/null 2>&1'
check "no .building-* left behind" '[ -z "$(find "$SRV/opengrok-src.gen" -maxdepth 1 -name ".building-*")" ]'
gen1="$(readlink "$SRV/opengrok-src/ocp-4.20")"; gen1="${gen1%/*}"

# A new patch arrives; restage twice so the first generation ages out.
mkdir -p "$SRV/sources-ocp4.20.3/git/etcd-cccccccccccc"
sleep 1; run_stage
gen2="$(readlink "$SRV/opengrok-src/ocp-4.20")"; gen2="${gen2%/*}"
check "second run switches to a new generation" '[ -n "$gen2" ] && [ "$gen2" != "$gen1" ]'
check "a z-stream bump re-points the same project at the new patch" \
      '[ "$(readlink "$SRV/opengrok-src/ocp-4.20/etcd")" = "$SRV/sources-ocp4.20.3/git/etcd-cccccccccccc" ] && [ ! -e "$SRV/opengrok-src/ocp-4.20.3" ]'
check "previous generation kept (STAGE_KEEP_PREVIOUS=1)" '[ -d "$gen1" ]'
sleep 1; run_stage
check "generation two runs back is pruned" '[ ! -e "$gen1" ] && [ -d "$gen2" ]'

# A run that died mid-build leaves only a .building-* dir: the published tree
# never pointed at it, and the next run sweeps it.
mkdir -p "$SRV/opengrok-src.gen/.building-crashed/ocp-4.20"
check "a crashed build is not visible in the published tree" \
      'case "$(readlink "$SRV/opengrok-src/ocp-4.20")" in *.building-*) false;; *) true;; esac'
sleep 1; run_stage
check "the next run removes the crashed build" '[ ! -e "$SRV/opengrok-src.gen/.building-crashed" ]'

echo "# --prune-index bound to a plan manifest (#23)"
D="$SRV/opengrok-data"
mkdir -p "$D/xref/ocp-4.19.9" "$D/xref/ocp-4.20"   # ocp-4.20 is staged: never an orphan
run_stage --prune-index; rc=$?
check "bare --prune-index is refused (exit 2) and deletes nothing" \
      '[ "$rc" -eq 2 ] && [ -d "$D/index/ocp-4.19.9" ] && grep -q -- "--plan-out" "$T/stage.log"'
run_stage --expected-orphans ocp-4.19.9; rc=$?
check "--expected-orphans is gone, pointing at the plan workflow" \
      '[ "$rc" -eq 2 ] && grep -q "replaced by plan manifests" "$T/stage.log"'
run_stage --apply-plan "$T/x.json" --dry-run; rc=$?
check "--apply-plan does not combine with --dry-run" '[ "$rc" -eq 2 ]'
run_stage --plan-out "$T/x.json" --prune-index --unpinned; rc=$?
check "--plan-out does not combine with --unpinned" '[ "$rc" -eq 2 ] && [ -d "$D/index/ocp-4.19.9" ]'

PLAN="$T/prune.json"
run_stage --dry-run --plan-out "$PLAN"; rc=$?
check "--dry-run --plan-out writes a plan and deletes nothing" \
      '[ "$rc" -eq 0 ] && [ -s "$PLAN" ] && [ -d "$D/index/ocp-4.19.9" ] && [ -d "$D/xref/ocp-4.19.9" ]'
check "plan kind/version" '[ "$(jq -c "[.kind, .version]" "$PLAN")" = "[\"opengrok-prune\",1]" ]'
check "plan lists exactly the orphan paths" \
      '[ "$(jq -c "[.orphans[] | [.project, .path]]" "$PLAN")" = "[[\"ocp-4.19.9\",\"$D/index/ocp-4.19.9\"],[\"ocp-4.19.9\",\"$D/xref/ocp-4.19.9\"]]" ]'
check "plan pins the staged project set and data_dir" \
      '[ "$(jq -c .staged_projects "$PLAN")" = "[\"ocp-4.20\"]" ] && [ "$(jq -r .data_dir "$PLAN")" = "$D" ]'
want_id="$(jq -S -c "del(.created_at, .plan_id)" "$PLAN" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)"
check "plan_id = sha256(body without created_at/plan_id)[:16]" '[ "$(jq -r .plan_id "$PLAN")" = "$want_id" ]'
check "keys are sorted (jq -S)" '[ "$(jq -S . "$PLAN")" = "$(cat "$PLAN")" ]'

jq '.orphans[0].path = "/etc"' "$PLAN" > "$T/tampered.json"
run_stage --apply-plan "$T/tampered.json"; rc=$?
check "hand-edited plan is refused" \
      '[ "$rc" -ne 0 ] && grep -q "modified after it was written" "$T/stage.log" && [ -d "$D/index/ocp-4.19.9" ]'
jq '.kind = "casket-cleanup"' "$PLAN" > "$T/kind.json"
run_stage --apply-plan "$T/kind.json"; rc=$?
check "plan of another kind is refused" '[ "$rc" -ne 0 ] && grep -q "expected .opengrok-prune." "$T/stage.log"'

mkdir -p "$D/index/ocp-4.18.1"   # a new orphan appears after the review
run_stage --apply-plan "$PLAN"; rc=$?
check "changed orphan set -> stale plan refused, nothing deleted" \
      '[ "$rc" -ne 0 ] && grep -q "stale plan" "$T/stage.log" && [ -d "$D/index/ocp-4.19.9" ] && [ -d "$D/index/ocp-4.18.1" ]'
rmdir "$D/index/ocp-4.18.1"
# A patch bump alone no longer changes the project set (ocp-4.20 stays), so
# change it through the cap: keep-patches 2 adds ocp-4.20.3 next to ocp-4.20.
mkdir -p "$SRV/sources-ocp4.20.4/git/etcd-dddddddddddd"
printf '4.20\nkeep-patches: 2\n' > "$CFG/opengrok-minors.txt"; sleep 1; run_stage
check "keep-patches 2: newest is ocp-<minor>, the older kept one ocp-<patch>" \
      '[ "$(head -n1 "$SRV/opengrok-src/ocp-4.20/_version.txt")" = "4.20.4" ] && [ -L "$SRV/opengrok-src/ocp-4.20.3" ]'
run_stage --apply-plan "$PLAN"; rc=$?
check "re-staged project set -> stale plan refused" '[ "$rc" -ne 0 ] && [ -d "$D/index/ocp-4.19.9" ]'
printf '4.20\nkeep-patches: 1\n' > "$CFG/opengrok-minors.txt"
mkdir -p "$D/xref/ocp-4.20.3"   # data left behind once ocp-4.20.3 drops out again

run_stage --plan-out "$PLAN"; rc=$?
check "real run + --plan-out writes a plan, deletes nothing" '[ "$rc" -eq 0 ] && [ -d "$D/index/ocp-4.19.9" ]'
check "orphan judged against the new published tree" 'jq -e "any(.orphans[]; .project == \"ocp-4.20.3\")" "$PLAN" >/dev/null'
run_stage --apply-plan "$PLAN"; rc=$?
check "matching plan applies" '[ "$rc" -eq 0 ]'
check "exactly the planned paths are deleted" \
      '[ ! -e "$D/index/ocp-4.19.9" ] && [ ! -e "$D/xref/ocp-4.19.9" ] && [ ! -e "$D/xref/ocp-4.20.3" ]'
check "staged project data and the staging tree are untouched" \
      '[ -L "$SRV/opengrok-src/ocp-4.20" ] && [ -d "$D/xref/ocp-4.20" ] && [ -d "$D/index" ]'

mkdir -p "$D/index/ocp-4.17.1"
run_stage --prune-index --unpinned; rc=$?
check "--prune-index --unpinned still prunes (explicit opt-out)" '[ "$rc" -eq 0 ] && [ ! -e "$D/index/ocp-4.17.1" ]'

echo "# stage-sources.sh: per-minor Phase A casket (issue #40)"
SRV="$T/srv2"; CFG="$T/cfg2"
M="$SRV/sources-ocp4.21"
mkdir -p "$M/git/etcd-111111111111" "$M/git/etcd-222222222222" "$M/meta" "$CFG" \
         "$SRV/sources-ocp4.21.2/git/etcd-999999999999"
for p in 4.21.1:etcd-111111111111 4.21.2:etcd-222222222222; do
    v="${p%%:*}"; d="${p#*:}"
    mkdir -p "$M/by-ocp/$v/git"
    printf 'dir\trepo\tref\tversion\tcomponents\n%s\thttps://github.com/etcd-io/etcd\tsha\t\tetcd\n' "$d" > "$M/by-ocp/$v/git/INDEX.tsv"
    ln -s "../../../git/$d" "$M/by-ocp/$v/git/$d"
done
mkdir -p "$M/by-ocp/4.21.9-rc.0/git"; printf 'dir\n' > "$M/by-ocp/4.21.9-rc.0/git/INDEX.tsv"
# a stray view of another minor must not shadow that minor's real mount
mkdir -p "$M/by-ocp/4.22.1/git/etcd-333333333333" "$SRV/sources-ocp4.22.1/git/etcd-444444444444"
printf 'dir\n' > "$M/by-ocp/4.22.1/git/INDEX.tsv"
printf '4.21\n4.22\nkeep-patches: 1\n' > "$CFG/opengrok-minors.txt"
run_stage; rc=$?
check "per-minor: a view under the wrong minor's casket is ignored" \
      '[ "$(readlink "$SRV/opengrok-src/ocp-4.22/etcd")" = "$SRV/sources-ocp4.22.1/git/etcd-444444444444" ]'
check "per-minor: a non x.y.z view name is not a patch" '[ ! -e "$SRV/opengrok-src/ocp-4.21.9-rc.0" ]'
check "per-minor: real run exits 0" '[ "$rc" -eq 0 ]'
check "per-minor: newest view staged as ocp-<minor>" \
      '[ -L "$SRV/opengrok-src/ocp-4.21" ] && [ "$(head -n1 "$SRV/opengrok-src/ocp-4.21/_version.txt")" = "4.21.2" ]'
check "per-minor: a view wins over the legacy mount of the same patch" \
      '[ "$(readlink "$SRV/opengrok-src/ocp-4.21/etcd")" = "$M/git/etcd-222222222222" ]'
check "per-minor: component links the pool tree directly, not the view link" \
      '[ ! -L "$(readlink "$SRV/opengrok-src/ocp-4.21/etcd")" ]'
# /srv reached through an alias: the link must stay under SRV_ROOT, the only
# path the OpenGrok container has (readlink -f would canonicalize it away).
ln -s "$SRV" "$T/srv-alias"
SRV_REAL="$SRV"; SRV="$T/srv-alias"; sleep 1; run_stage; rc=$?; SRV="$SRV_REAL"
check "per-minor: only the view hop is resolved, not the SRV_ROOT alias" \
      '[ "$rc" -eq 0 ] && [ "$(readlink "$T/srv-alias/opengrok-src/ocp-4.21/etcd")" = "$T/srv-alias/sources-ocp4.21/git/etcd-222222222222" ]'
check "per-minor: keep-patches still caps the views" '[ ! -e "$SRV/opengrok-src/ocp-4.21.1" ]'
check "per-minor: the minor casket root is not staged as its own project" \
      '[ ! -e "$SRV/opengrok-src/ocp-4.21/by-ocp" ] && [ ! -e "$SRV/opengrok-src/ocp-4.21/meta" ]'
printf '4.21\nkeep-patches: 0\n' > "$CFG/opengrok-minors.txt"
sleep 1; run_stage
check "per-minor: keep-patches 0 stages every view" \
      '[ "$(readlink "$SRV/opengrok-src/ocp-4.21.1/etcd")" = "$M/git/etcd-111111111111" ] && [ "$(readlink "$SRV/opengrok-src/ocp-4.21/etcd")" = "$M/git/etcd-222222222222" ]'

echo "# stage-sources.sh: certified/community catalogs are not indexed (issue #53)"
mkdir -p "$SRV/sources-ocp4.21-operators/git/op-aaaaaaa" \
         "$SRV/sources-ocp4.21-certified-operators/git/cop-bbbbbbb" \
         "$SRV/sources-ocp4.21-community-operators/git/mop-ccccccc"
sleep 1; run_stage; rc=$?
check "catalogs: run exits 0" '[ "$rc" -eq 0 ]'
check "catalogs: redhat operators still staged" '[ -L "$SRV/opengrok-src/operators-4.21/op" ]'
check "catalogs: no certified/community project" \
      '[ ! -e "$SRV/opengrok-src/certified-4.21" ] && [ ! -e "$SRV/opengrok-src/community-4.21" ]'
check "catalogs: not misfiled as operators-<minor>-<catalog>" \
      '[ -z "$(find "$SRV/opengrok-src" -maxdepth 1 -name "operators-*-c*")" ]'
check "catalogs: skip is logged" 'grep -q "sources-ocp4.21-certified-operators (skipped" "$T/stage.log"'

if (( fail )); then
    printf '\n%d test(s) FAILED\n' "$fail"; exit 1
fi
printf '\nall stage-swap tests passed\n'
