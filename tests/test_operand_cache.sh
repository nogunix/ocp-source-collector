#!/bin/bash
# Regression tests for scripts/lib-operand-cache.sh (issue #19) and its wiring
# into casket-build.sh --phase b-operand. Network-free: unit tests source the
# library directly; the integration test runs casket-build.sh from a copy of
# scripts/ whose phase-b-operand-* stages are stubs, with `oc` stubbed on PATH.
#
# Run: tests/test_operand_cache.sh   (exit 0 = pass)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

LOGGED=""
log() { LOGGED="$LOGGED$*"$'\n'; }
stage_enrich() { :; }

fail=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
check() { if eval "$2"; then pass "$1"; else bad "$1"; printf '%s' "$LOGGED" | sed 's/^/       /'; fi; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

SCRIPT_DIR="$REPO/scripts"
# shellcheck source=../scripts/lib-operand-cache.sh
source "$REPO/scripts/lib-operand-cache.sh"

export CASKET_WORK="$TMP/work"
PKG=demo-operator MINOR=4.20 ARCH=x86_64
HEAD_A="registry.redhat.io/demo/bundle@sha256:$(printf a%.0s {1..64})"
HEAD_B="registry.redhat.io/demo/bundle@sha256:$(printf b%.0s {1..64})"
DISC="$CASKET_WORK/phase-b-operand/$PKG/$MINOR/00-discover"
STAGE="$CASKET_WORK/phase-b-operand/$PKG/$MINOR/50-out/stage"

set_head() { mkdir -p "$DISC"; printf '%s\n' "$1" > "$DISC/bundle.image"; }
make_stage() {
    rm -rf "$STAGE"; mkdir -p "$STAGE/git/src-abc" "$STAGE/meta"
    printf '%s\n' "$1" > "$STAGE/git/src-abc/file.txt"
    printf 'manifest\n' > "$STAGE/meta/MANIFEST.json"
}
reset() { LOGGED=""; }

echo "# disabled cache is a no-op"
unset CASKET_OPERAND_CACHE
set_head "$HEAD_A"; make_stage v1
reset
check "restore misses when CASKET_OPERAND_CACHE is unset" '! operand_cache_restore $PKG $MINOR $ARCH'
check "store is a silent no-op when unset" 'operand_cache_store $PKG $MINOR $ARCH && [[ -z "$LOGGED" ]]'

export CASKET_OPERAND_CACHE="$TMP/cache"
KEY_A=$(operand_cache_key "$PKG" "$HEAD_A" "$ARCH" $MINOR)

echo "# miss, then store, then hit"
reset
check "empty cache misses" '! operand_cache_restore $PKG $MINOR $ARCH && grep -q "MISS $PKG" <<<"$LOGGED"'
reset
check "store succeeds" 'operand_cache_store $PKG $MINOR $ARCH'
check "entry is complete (ENTRY.tsv echoes the key)" 'grep -qx "key=$KEY_A" "$CASKET_OPERAND_CACHE/$PKG/$KEY_A/ENTRY.tsv"'
check "entry records the head image" 'grep -qx "head_image=$HEAD_A" "$CASKET_OPERAND_CACHE/$PKG/$KEY_A/ENTRY.tsv"'
check "no in-flight dir left behind" '[[ -z "$(find "$CASKET_OPERAND_CACHE/$PKG" -maxdepth 1 -name ".tmp-*")" ]]'
rm -rf "$STAGE"
reset
check "same head hits" 'operand_cache_restore $PKG $MINOR $ARCH && grep -q "HIT  $PKG" <<<"$LOGGED"'
check "hit restores the stage contents" '[[ "$(cat "$STAGE/git/src-abc/file.txt")" == v1 ]]'
check "hit replaces a stale stage" 'make_stage stale; operand_cache_restore $PKG $MINOR $ARCH && [[ "$(cat "$STAGE/git/src-abc/file.txt")" == v1 ]]'
check "no restore tmp dir left" '[[ -z "$(find "$(dirname "$STAGE")" -maxdepth 1 -name "stage.cache-restore.*")" ]]'
check "deleting the restored stage keeps the cache (reclaim)" 'rm -rf "$STAGE"; [[ -s "$CASKET_OPERAND_CACHE/$PKG/$KEY_A/stage/git/src-abc/file.txt" ]]'

echo "# interrupted entries are never reused"
rm -rf "$CASKET_OPERAND_CACHE"
mkdir -p "$CASKET_OPERAND_CACHE/$PKG/$KEY_A/stage/git/half"   # killed before ENTRY.tsv
reset
check "entry without ENTRY.tsv is a miss" '! operand_cache_restore $PKG $MINOR $ARCH && grep -q "incomplete entry" <<<"$LOGGED"'
printf 'key=somethingelse\n' > "$CASKET_OPERAND_CACHE/$PKG/$KEY_A/ENTRY.tsv"
reset
check "entry whose ENTRY.tsv names another key is a miss" '! operand_cache_restore $PKG $MINOR $ARCH'
mkdir -p "$CASKET_OPERAND_CACHE/$PKG/.tmp-$KEY_A.zzz/stage/git"
printf 'key=%s\n' "$KEY_A" > "$CASKET_OPERAND_CACHE/$PKG/.tmp-$KEY_A.zzz/ENTRY.tsv"
reset
check "in-flight .tmp dir is never read" '! operand_cache_restore $PKG $MINOR $ARCH'
make_stage v2
reset
check "store replaces the incomplete entry" 'operand_cache_store $PKG $MINOR $ARCH && [[ ! -d "$CASKET_OPERAND_CACHE/$PKG/$KEY_A/stage/git/half" ]]'
rm -rf "$STAGE"; reset
check "replaced entry then hits with new content" 'operand_cache_restore $PKG $MINOR $ARCH && [[ "$(cat "$STAGE/git/src-abc/file.txt")" == v2 ]]'

echo "# key changes"
reset
check "new head bundle digest misses" 'set_head "$HEAD_B"; ! operand_cache_restore $PKG $MINOR $ARCH'
set_head "$HEAD_A"
check "different arch gives a different key" '[[ "$(operand_cache_key $PKG "$HEAD_A" aarch64 $MINOR)" != "$KEY_A" ]]'
check "different package gives a different key" '[[ "$(operand_cache_key other "$HEAD_A" $ARCH $MINOR)" != "$KEY_A" ]]'
check "GitHub token presence changes the key" '[[ "$(GITHUB_TOKEN=x operand_cache_key $PKG "$HEAD_A" $ARCH $MINOR)" != "$(GITHUB_TOKEN= GH_TOKEN= operand_cache_key $PKG "$HEAD_A" $ARCH $MINOR)" ]]'
check "CASKET_COLLECT_DEPS=0 changes the key" '[[ "$(CASKET_COLLECT_DEPS=0 operand_cache_key $PKG "$HEAD_A" $ARCH $MINOR)" != "$KEY_A" ]]'
check "schema bump changes the key" '[[ "$(OPERAND_CACHE_SCHEMA=999 operand_cache_key $PKG "$HEAD_A" $ARCH $MINOR)" != "$KEY_A" ]]'
check "different minor gives a different key" '[[ "$(operand_cache_key $PKG "$HEAD_A" $ARCH 4.19)" != "$KEY_A" ]]'
check "missing minor is not cacheable" '! operand_cache_key $PKG "$HEAD_A" $ARCH'
check "entry records the minor among the key inputs" 'grep -qx "minor=$MINOR" "$CASKET_OPERAND_CACHE/$PKG/$KEY_A/ENTRY.tsv" && [[ $(grep -c "^minor=" "$CASKET_OPERAND_CACHE/$PKG/$KEY_A/ENTRY.tsv") -eq 1 ]]'
# Same head bundle in two minors' catalogs: the 4.19 stage says ocp_minor
# 4.19, so a 4.20 build must not reuse it.
D19="$CASKET_WORK/phase-b-operand/$PKG/4.19"
mkdir -p "$D19/00-discover" "$D19/50-out/stage/git/src-abc"
printf '%s\n' "$HEAD_A" > "$D19/00-discover/bundle.image"
printf 'from-4.19\n' > "$D19/50-out/stage/git/src-abc/file.txt"
rm -rf "${CASKET_OPERAND_CACHE:?}/$PKG/$KEY_A"
reset
check "store under 4.19 succeeds" 'operand_cache_store $PKG 4.19 $ARCH'
reset
check "same head under 4.20 misses the 4.19 entry" 'make_stage own; ! operand_cache_restore $PKG $MINOR $ARCH && grep -q "MISS $PKG" <<<"$LOGGED" && [[ "$(cat "$STAGE/git/src-abc/file.txt")" == own ]]'
reset
check "same head under 4.19 still hits" 'rm -rf "$D19/50-out"; operand_cache_restore $PKG 4.19 $ARCH && [[ "$(cat "$D19/50-out/stage/git/src-abc/file.txt")" == from-4.19 ]]'
# back to one 4.20 entry for the tests below
rm -rf "${CASKET_OPERAND_CACHE:?}/$PKG/$(operand_cache_key $PKG "$HEAD_A" $ARCH 4.19)" "$D19"
make_stage v2; operand_cache_store $PKG $MINOR $ARCH >/dev/null
# code hash: point the library at a copy of the scripts and edit one
mkdir -p "$TMP/code"
for f in "${OPERAND_CACHE_CODE_FILES[@]}"; do cp "$REPO/scripts/$f" "$TMP/code/$f"; done
K1=$(_OPC_CODE_HASH="" OPERAND_CACHE_SCRIPT_DIR="$TMP/code" operand_cache_key $PKG "$HEAD_A" $ARCH $MINOR)
echo "# edit" >> "$TMP/code/collect-deps.py"
K2=$(_OPC_CODE_HASH="" OPERAND_CACHE_SCRIPT_DIR="$TMP/code" operand_cache_key $PKG "$HEAD_A" $ARCH $MINOR)
check "editing a stage-producing script changes the key" '[[ -n "$K1" && "$K1" != "$K2" ]]'
K3=$(_OPC_CODE_HASH=""; stage_enrich() { echo changed; }; operand_cache_key $PKG "$HEAD_A" $ARCH $MINOR)
check "changing stage_enrich changes the key" '[[ "$K3" != "$KEY_A" ]]'
reset
check "tag-only head is not cacheable" 'set_head "registry.redhat.io/demo/bundle:v1.0"; ! operand_cache_restore $PKG $MINOR $ARCH && grep -q "not digest-pinned" <<<"$LOGGED"'
check "tag-only head is not stored" 'make_stage v3; operand_cache_store $PKG $MINOR $ARCH; [[ $(find "$CASKET_OPERAND_CACHE/$PKG" -mindepth 1 -maxdepth 1 -not -name ".*" | wc -l) -eq 1 ]]'
set_head "$HEAD_A"

echo "# refresh"
reset
check "CASKET_OPERAND_CACHE_REFRESH=1 skips a present entry" 'CASKET_OPERAND_CACHE_REFRESH=1 operand_cache_restore $PKG $MINOR $ARCH; [[ $? -ne 0 ]] && grep -q "refresh requested" <<<"$LOGGED"'

echo "# prune"
mkdir -p "$CASKET_OPERAND_CACHE/old-pkg/deadbeef/stage" "$CASKET_OPERAND_CACHE/old-pkg/.tmp-stale.1"
touch -t 202001010000 "$CASKET_OPERAND_CACHE/old-pkg/deadbeef/.last-used" "$CASKET_OPERAND_CACHE/old-pkg/.tmp-stale.1"
mkdir -p "$CASKET_OPERAND_CACHE/old-pkg/.tmp-fresh.1"
reset; operand_cache_prune
check "entry unused past max age is pruned" '[[ ! -e "$CASKET_OPERAND_CACHE/old-pkg/deadbeef" ]]'
check "stale in-flight dir is pruned" '[[ ! -e "$CASKET_OPERAND_CACHE/old-pkg/.tmp-stale.1" ]]'
check "fresh in-flight dir is kept (may be a running store)" '[[ -d "$CASKET_OPERAND_CACHE/old-pkg/.tmp-fresh.1" ]]'
check "recently used entry is kept" '[[ -f "$CASKET_OPERAND_CACHE/$PKG/$KEY_A/ENTRY.tsv" ]]'

# --- integration: casket-build.sh --phase b-operand -------------------------
echo "# casket-build.sh integration (stubbed stages)"
IW="$TMP/repo"
mkdir -p "$IW/config" "$IW/bin" "$IW/out"
cp -R "$REPO/scripts" "$IW/scripts"
printf 'demo-operator\tdemo\n' > "$IW/config/phase-b-operand-products.tsv"
CALLS="$TMP/calls"; : > "$CALLS"
# `oc image info` -> catalog digest; nothing else may hit the network.
cat > "$IW/bin/oc" <<'EOF'
#!/bin/bash
echo '{"digest":"sha256:catalog"}'
EOF
cat > "$IW/scripts/phase-b-operand-discover.sh" <<'EOF'
#!/bin/bash
source "$(dirname "$0")/lib.sh"
d="$CASKET_WORK/phase-b-operand/$2/$4/00-discover"; mkdir -p "$d"
printf '%s\n' "$TEST_HEAD" > "$d/bundle.image"
echo "discover $2" >> "$TEST_CALLS"
[[ "$2" != "${TEST_FAIL_DISCOVER:-}" ]]
EOF
cat > "$IW/scripts/phase-b-operand-fetch-source.sh" <<'EOF'
#!/bin/bash
echo "fetch $2" >> "$TEST_CALLS"
[[ "$2" != "${TEST_FAIL_FETCH:-}" ]]
EOF
cat > "$IW/scripts/phase-b-operand-package.sh" <<'EOF'
#!/bin/bash
source "$(dirname "$0")/lib.sh"
s="$CASKET_WORK/phase-b-operand/$2/$4/50-out/stage"; rm -rf "$s"; mkdir -p "$s/git/src"
printf '%s\n' "$TEST_HEAD" > "$s/git/src/built-from"
echo "package $2" >> "$TEST_CALLS"
EOF
cat > "$IW/scripts/phase-b-operand-combine.sh" <<'EOF'
#!/bin/bash
source "$(dirname "$0")/lib.sh"
while (( $# )); do case "$1" in -v) V="$2"; shift 2;; --artifact-out) A="$2"; shift 2;; *) shift;; esac; done
s="$CASKET_WORK/phase-b-operand/demo-operator/$V/50-out/stage"
[[ -d "$s/git" ]] && echo "combine $(cat "$s/git/src/built-from")" >> "$TEST_CALLS"
for d in "$CASKET_WORK"/phase-b-operand/*/"$V"/50-out/stage; do
    [[ -d "$d/git" ]] || continue
    p="${d%/"$V"/50-out/stage}"; echo "combined ${p##*/}" >> "$TEST_CALLS"
done
out="$CASKET_WORK/out/casket-layered-ocp$V.sqfs.xz"; echo x > "$out"; printf '%s\n' "$out" > "$A"
EOF
chmod +x "$IW/bin/oc" "$IW"/scripts/phase-b-operand-*.sh

build() { build_mode --apply "$@"; }
build_dry() { build_mode "" "$@"; }
build_mode() {
    local mode="$1"; shift
    PATH="$IW/bin:$PATH" CASKET_WORK="$IW" CASKET_BUILD_ENV=/dev/null \
    CASKET_DEP_STORE="$TMP" CASKET_SUBMODULE_STORE="$TMP" GITHUB_TOKEN=dummy \
    CASKET_AUTO_UPDATE_LOCKED=1 CASKET_KEEP_STAGE=1 CASKET_OPERAND_CACHE="$TMP/icache" \
    TEST_CALLS="$CALLS" TEST_HEAD="$1" \
        bash "$IW/scripts/casket-build.sh" --phase b-operand --unit 4.20 --outdir "$IW/out" ${mode:+"$mode"} "${@:2}" 2>&1
}
LOGGED=""
OUT=$(build "$HEAD_A"); LOGGED="$OUT"
check "first build misses and runs fetch+package" 'grep -q "MISS demo-operator" <<<"$OUT" && grep -qx "fetch demo-operator" "$CALLS" && grep -qx "package demo-operator" "$CALLS"'
check "first build stores the product" 'grep -q "stored demo-operator" <<<"$OUT"'
: > "$CALLS"; rm -rf "$IW/phase-b-operand/demo-operator/4.20/50-out"
OUT=$(build "$HEAD_A"); LOGGED="$OUT"
check "unchanged head: hit, fetch/package skipped" 'grep -q "HIT  demo-operator" <<<"$OUT" && ! grep -q "^fetch\|^package" "$CALLS"'
check "unchanged head: combine sees the cached stage" 'grep -qx "combine $HEAD_A" "$CALLS"'
check "unchanged head: build still registers" 'grep -q "registered entry_id=" <<<"$OUT"'
: > "$CALLS"
OUT=$(build "$HEAD_B"); LOGGED="$OUT"
check "new head: miss, rebuilds, combine sees new stage" 'grep -q "MISS demo-operator" <<<"$OUT" && grep -qx "fetch demo-operator" "$CALLS" && grep -qx "combine $HEAD_B" "$CALLS"'
: > "$CALLS"
OUT=$(build "$HEAD_B" --refresh-operand-cache); LOGGED="$OUT"
check "--refresh-operand-cache rebuilds and re-stores" 'grep -qx "fetch demo-operator" "$CALLS" && grep -q "stored demo-operator" <<<"$OUT"'

echo "# skipped products never ship a stale stage (combine == built this run)"
printf 'demo-operator\tdemo\ngone-operator\tgone\nbroken-operator\tbroken\n' > "$IW/config/phase-b-operand-products.tsv"
stale() { mkdir -p "$IW/phase-b-operand/$1/4.20/50-out/stage/git/old"; }
stale gone-operator; stale broken-operator
: > "$CALLS"
OUT=$(TEST_FAIL_DISCOVER=gone-operator TEST_FAIL_FETCH=broken-operator build_dry "$HEAD_B"); LOGGED="$OUT"
check "dry-run deletes no stale stage" '[[ -d "$IW/phase-b-operand/gone-operator/4.20/50-out/stage/git" && -d "$IW/phase-b-operand/broken-operator/4.20/50-out/stage/git" ]]'
: > "$CALLS"
OUT=$(TEST_FAIL_DISCOVER=gone-operator TEST_FAIL_FETCH=broken-operator build "$HEAD_B" --refresh-operand-cache); LOGGED="$OUT"
check "discover failure: product skipped and its stale stage removed" 'grep -q "skipping gone-operator for 4.20 (discover failed" <<<"$OUT" && [[ ! -e "$IW/phase-b-operand/gone-operator/4.20/50-out" ]]'
check "fetch failure: product skipped and its stale stage removed" 'grep -q "skipping broken-operator for 4.20 (fetch-source failed" <<<"$OUT" && [[ ! -e "$IW/phase-b-operand/broken-operator/4.20/50-out" ]]'
check "combine sees only the product built this run" 'grep -qx "combined demo-operator" "$CALLS" && ! grep -q "combined gone-operator\|combined broken-operator" "$CALLS"'

if (( fail )); then
    printf '\n%d test(s) failed\n' "$fail"; exit 1
fi
echo "all tests passed"
