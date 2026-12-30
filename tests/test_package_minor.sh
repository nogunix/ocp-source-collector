#!/bin/bash
# Tests for scripts/package-minor.sh + scripts/lib-minor.sh (issue #40): the
# per-minor Phase A casket. Network-, root- and FUSE-free: the pool is
# assembled with CASKET_MINOR_ASSEMBLE=copy (same precedence as the overlay),
# and a stub mksquashfs copies the tree it is handed so the image's layout can
# be inspected.
#
# Run: tests/test_package_minor.sh   (exit 0 = pass)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../scripts/lib.sh
source "$HERE/../scripts/lib.sh"
# shellcheck source=../scripts/lib-minor.sh
source "$HERE/../scripts/lib-minor.sh"
set +e +o pipefail

fail=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
eq() {
    if [[ "$2" == "$3" ]]; then pass "$1"; else
        bad "$1"; printf '         expected: %s\n         actual:   %s\n' "$2" "$3"
    fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# mkunit <dir> <tree>... -- a per-patch casket root holding the given trees,
# each with a file naming the tree, indexed, with by-component links and a dep.
mkunit() {
    local u="$1" t; shift
    mkdir -p "$u/git" "$u/by-component" "$u/by-repo" "$u/meta" "$u/deps/go/mod@v1"
    printf 'dir\trepo\tref\tversion\tcomponents\n' > "$u/git/INDEX.tsv"
    for t in "$@"; do
        mkdir -p "$u/git/$t"
        printf '%s\n' "$t" > "$u/git/$t/WHO"
        printf '%s\thttps://github.com/o/%s\tsha\t\t%s\n' "$t" "${t%-*}" "${t%-*}" >> "$u/git/INDEX.tsv"
        ln -s "../git/$t" "$u/by-component/${t%-*}"
        ln -s "../git/$t" "$u/by-repo/${t%-*}"
    done
    echo '{"images":[]}' > "$u/meta/MANIFEST.json"
    printf '%s\n' "$u" > "$u/meta/release.json"
    echo dep > "$u/deps/go/mod@v1/go.mod"
}

# Stub mksquashfs: copy the source tree to $SNAP, write a non-empty image.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/mksquashfs" <<'EOF'
#!/bin/bash
rm -rf "$SNAP"; cp -a "$1" "$SNAP"; echo img > "$2"
EOF
chmod +x "$TMP/bin/mksquashfs"
run_pm() {   # each run starts from an empty out dir unless KEEP_OUT=1
    [[ "${KEEP_OUT:-0}" == 1 ]] || rm -rf "$TMP/out"
    SNAP="$TMP/snap" PATH="$TMP/bin:$PATH" CASKET_MINOR_ASSEMBLE=copy CASKET_FORMAT=sqfs \
        CASKET_WORK="$TMP/work" bash "$HERE/../scripts/package-minor.sh" -o "$TMP/out" "$@"
}

echo "# minor_patch_ok"
minor_patch_ok 4.20 4.20.46; eq "a z-stream of the minor" 0 $?
minor_patch_ok 4.20 4.21.1;  eq "another minor is refused" 1 $?
minor_patch_ok 4.2 4.20.1;   eq "prefix match is not enough" 1 $?
minor_patch_ok 4.20 4.20;    eq "a bare minor is refused" 1 $?

echo "# minor_patches_tsv"
printf '4.20.9\tt1\ta\n4.20.10\tt1\tb\n' > "$TMP/base.tsv"
printf '4.20.10\tt2\tc\n4.20.2\tt2\td\n' > "$TMP/added.tsv"
eq "added replaces base, version-sorted" \
    "#patch	added_at	source|4.20.2	t2	d|4.20.9	t1	a|4.20.10	t2	c" \
    "$(minor_patches_tsv "$TMP/base.tsv" "$TMP/added.tsv" | paste -sd'|')"
eq "no base" "#patch	added_at	source|4.20.2	t2	d|4.20.10	t2	c" \
    "$(minor_patches_tsv "" "$TMP/added.tsv" | paste -sd'|')"

echo "# minor_make_view"
mkunit "$TMP/u1" etcd-aaa1111 cvo-bbb2222
minor_make_view "$TMP/u1" "$TMP/v1"
eq "tree links point at the pool" "../../../git/etcd-aaa1111" "$(readlink "$TMP/v1/git/etcd-aaa1111")"
eq "INDEX.tsv is a copy, not a link" "file" "$( [[ -f "$TMP/v1/git/INDEX.tsv" && ! -L "$TMP/v1/git/INDEX.tsv" ]] && echo file)"
eq "by-component kept verbatim" "../git/etcd-aaa1111" "$(readlink "$TMP/v1/by-component/etcd")"
eq "deps links to the pool" "../../deps" "$(readlink "$TMP/v1/deps")"
eq "meta copied" "$TMP/u1" "$(cat "$TMP/v1/meta/release.json")"
out=$( (minor_make_view "$TMP/nope" "$TMP/v2") 2>&1 ); rc=$?
{ (( rc != 0 )) && [[ "$out" == *"not a Phase A unit"* ]]; } && pass "a non-unit dies" || bad "a non-unit dies"

echo "# package-minor.sh: first build from two legacy patches"
mkunit "$TMP/p27" etcd-aaa1111 cvo-bbb2222
mkunit "$TMP/p46" etcd-ccc3333 cvo-bbb2222
mkdir -p "$TMP/p46/git/cvo-bbb2222/sub"; echo filled > "$TMP/p46/git/cvo-bbb2222/sub/x"
run_pm -m 4.20 --add 4.20.27="$TMP/p27" --add 4.20.46="$TMP/p46" --artifact-out "$TMP/art" >"$TMP/log" 2>&1
eq "exit 0" 0 $?
S="$TMP/snap"
eq "artifact recorded" "$TMP/out/casket-$(date -u +%Y%m%d)-ocp4.20.sqfs.xz" "$(cat "$TMP/art")"
eq "pool is the union of trees" "cvo-bbb2222 etcd-aaa1111 etcd-ccc3333" "$(cd "$S/git" && ls | paste -sd' ')"
eq "no root git/INDEX.tsv" "absent" "$( [[ -e "$S/git/INDEX.tsv" ]] || echo absent)"
eq "shared tree unions files (submodule fill kept)" "filled" "$(cat "$S/git/cvo-bbb2222/sub/x" 2>/dev/null)"
eq "deps pooled" "dep" "$(cat "$S/deps/go/mod@v1/go.mod")"
eq "views per patch" "4.20.27 4.20.46" "$(cd "$S/by-ocp" && ls | paste -sd' ')"
eq "by-component resolves through the view into the pool" "etcd-aaa1111" "$(cat "$S/by-ocp/4.20.27/by-component/etcd/WHO")"
eq "each view sees its own tree" "etcd-ccc3333" "$(cat "$S/by-ocp/4.20.46/by-component/etcd/WHO")"
eq "view lists only its patch's trees" "INDEX.tsv cvo-bbb2222 etcd-aaa1111" "$(cd "$S/by-ocp/4.20.27/git" && ls | paste -sd' ')"
eq "view deps resolve" "dep" "$(cat "$S/by-ocp/4.20.46/deps/go/mod@v1/go.mod")"
eq "PATCHES.tsv lists both" "4.20.27 4.20.46" "$(awk -F'\t' '!/^#/{print $1}' "$S/meta/PATCHES.tsv" | paste -sd' ')"
grep -q "^Latest:  4.20.46$" "$S/meta/README.txt" && pass "README names the latest patch" || bad "README names the latest patch"

echo "# package-minor.sh: incremental on top of the previous image"
cp -a "$S" "$TMP/base"
mkunit "$TMP/p50" etcd-ddd4444 cvo-bbb2222
run_pm -m 4.20 --base "$TMP/base" --add 4.20.50="$TMP/p50" >"$TMP/log" 2>&1
eq "exit 0" 0 $?
eq "old patches kept, new added" "4.20.27 4.20.46 4.20.50" "$(cd "$S/by-ocp" && ls | paste -sd' ')"
eq "old trees kept in the pool" "cvo-bbb2222 etcd-aaa1111 etcd-ccc3333 etcd-ddd4444" "$(cd "$S/git" && ls | paste -sd' ')"
eq "an old view still resolves" "etcd-aaa1111" "$(cat "$S/by-ocp/4.20.27/by-component/etcd/WHO")"
eq "PATCHES.tsv keeps base rows" "4.20.27 4.20.46 4.20.50" "$(awk -F'\t' '!/^#/{print $1}' "$S/meta/PATCHES.tsv" | paste -sd' ')"

echo "# package-minor.sh: re-adding a patch replaces its view"
mkunit "$TMP/p46b" etcd-eee5555
cp -a "$S" "$TMP/base2"
run_pm -m 4.20 --base "$TMP/base2" --add 4.20.46="$TMP/p46b" >"$TMP/log" 2>&1
eq "exit 0" 0 $?
eq "old build's links gone from the view" "INDEX.tsv etcd-eee5555" "$(cd "$S/by-ocp/4.20.46/git" && ls | paste -sd' ')"
eq "one PATCHES.tsv row for the patch" "1" "$(grep -c '^4\.20\.46	' "$S/meta/PATCHES.tsv")"

echo "# package-minor.sh: refusals"
out=$(run_pm -m 4.20 --add 4.21.1="$TMP/p27" 2>&1); rc=$?
{ (( rc != 0 )) && [[ "$out" == *"not a 4.20.z patch"* ]]; } && pass "patch of another minor" || bad "patch of another minor"
out=$(run_pm -m 4.20 --add 4.20.27="$TMP/p27" --add 4.20.27="$TMP/p46" 2>&1); rc=$?
{ (( rc != 0 )) && [[ "$out" == *"given twice"* ]]; } && pass "same patch twice" || bad "same patch twice"
out=$(run_pm -m 4.20 --base "$TMP/p27" 2>&1); rc=$?
{ (( rc != 0 )) && [[ "$out" == *"not a per-minor casket"* ]]; } && pass "a per-patch casket as --base" || bad "a per-patch casket as --base"
cp -a "$TMP/base" "$TMP/bad"; ln -s ../../../git/gone-fff6666 "$TMP/bad/by-ocp/4.20.27/git/gone-fff6666"
out=$(run_pm -m 4.20 --base "$TMP/bad" --add 4.20.50="$TMP/p50" 2>&1); rc=$?
{ (( rc != 0 )) && [[ "$out" == *"dangling: by-ocp/4.20.27/git/gone-fff6666"* ]]; } \
    && pass "a view link into nothing refuses to package" || bad "a view link into nothing refuses to package"

echo "# review fixes"
mkdir -p "$TMP/emptybase/by-ocp" "$TMP/emptybase/meta"
out=$(run_pm -m 4.20 --base "$TMP/emptybase" 2>&1); rc=$?
{ (( rc != 0 )) && [[ "$out" == *"--base has no patches"* ]]; } \
    && pass "a base with no views says so (no bogus '*' patch)" || bad "a base with no views says so (no bogus '*' patch)"
run_pm -m 4.20 --base "$TMP/emptybase" --add 4.20.27="$TMP/p27" >"$TMP/log" 2>&1
eq "empty base + one add builds" "0 4.20.27" "$? $(awk -F'\t' '!/^#/{print $1}' "$TMP/snap/meta/PATCHES.tsv" | paste -sd' ')"
( cd "$TMP" && run_pm -m 4.20 --add 4.20.27=p27 >"$TMP/log" 2>&1 ); rc=$?
eq "a relative --add is resolved" "0 $TMP/p27" "$rc $(awk -F'\t' '!/^#/{print $3}' "$TMP/snap/meta/PATCHES.tsv")"
out=$(run_pm -m 4.20 --add 4.20.27="$TMP/missing" 2>&1); rc=$?
{ (( rc != 0 )) && [[ "$out" == *"no such dir"* ]]; } && pass "a missing --add dir" || bad "a missing --add dir"

echo "# same-day rebuild must not overwrite today's (live) casket"
run_pm -m 4.20 --add 4.20.27="$TMP/p27" >"$TMP/log" 2>&1
out=$(KEEP_OUT=1 run_pm -m 4.20 --add 4.20.27="$TMP/p27" 2>&1); rc=$?
{ (( rc != 0 )) && [[ "$out" == *"already exists"* && "$out" != *"building"*"view"* ]]; } \
    && pass "existing output refused before any work" || { bad "existing output refused before any work"; echo "$out"; }

echo "# minor_build_inputs (what casket-build.sh merges)"
bi() { (minor_build_inputs 4.20 "$1" "$TMP/srv/ocp4.20" "$2") 2>&1; }
L1="$TMP/srv/ocp4.20.27"; L2="$TMP/srv/ocp4.20.46"; PM="$TMP/srv/ocp4.20"
mkunit "$L1" etcd-aaa1111; mkunit "$L2" etcd-ccc3333
eq "first build absorbs every live per-patch casket" \
    "add	4.20.27	$L1|add	4.20.46	$L2" \
    "$(bi 4.20.50 "[{\"mount_path\":\"$L1\",\"fingerprint\":\"4.20.27\"},{\"mount_path\":\"$L2\",\"fingerprint\":\"4.20.46\"}]" | paste -sd'|')"
eq "the new patch's own legacy copy is left to the fresh stage" \
    "add	4.20.27	$L1" \
    "$(bi 4.20.46 "[{\"mount_path\":\"$L1\",\"fingerprint\":\"4.20.27\"},{\"mount_path\":\"$L2\",\"fingerprint\":\"4.20.46\"}]" | paste -sd'|')"
mkdir -p "$PM/by-ocp/4.20.27"
eq "later builds merge into the live per-minor casket" "base	$PM" \
    "$(bi 4.20.50 "[{\"mount_path\":\"$PM\",\"fingerprint\":\"4.20.46\"}]")"
eq "a per-patch casket already in the base is not re-added" "base	$PM|add	4.20.46	$L2" \
    "$(bi 4.20.50 "[{\"mount_path\":\"$PM\",\"fingerprint\":\"4.20.46\"},{\"mount_path\":\"$L1\",\"fingerprint\":\"4.20.27\"},{\"mount_path\":\"$L2\",\"fingerprint\":\"4.20.46\"}]" | paste -sd'|')"
eq "nothing live -> nothing to merge" "" "$(bi 4.20.50 '[]')"
out=$(bi 4.20.50 '[{"mount_path":null,"fingerprint":"4.20.46"}]')
[[ "$out" == *"has no mount_path"* ]] && pass "a live entry without mount_path is an error" || bad "a live entry without mount_path is an error"
out=$(bi 4.20.50 "[{\"mount_path\":\"$TMP/srv/ocp4.20.9\",\"fingerprint\":\"4.20.9\"}]"); rc=$?
[[ "$out" == *"not readable"* ]] && pass "an unmounted live per-patch casket is an error, not skipped" \
    || bad "an unmounted live per-patch casket is an error, not skipped"
out=$(bi 4.20.50 "[{\"mount_path\":\"$L1\",\"fingerprint\":\"4.21.1\"}]")
[[ "$out" == *"fingerprint '4.21.1', not a 4.20.z patch"* ]] && pass "a live entry of another minor is an error" \
    || bad "a live entry of another minor is an error"
rm -rf "$PM/by-ocp"
out=$(bi 4.20.50 "[{\"mount_path\":\"$PM\",\"fingerprint\":\"4.20.46\"}]")
[[ "$out" == *"live per-minor casket"*"not readable"* ]] && pass "an unmounted live per-minor casket is an error" \
    || bad "an unmounted live per-minor casket is an error"

(( fail == 0 )) && echo "all passed" || { echo "$fail failure(s)"; exit 1; }
