#!/bin/bash
# A second b / b-operand / a-rpm build on the same UTC day gets the same
# casket-<date>-... name as the first one, most likely the live casket.
# casket_mkfs would unlink and rewrite it in place, leaving the live and the
# new registry entry on one artifact_path. Each packager must refuse an
# existing output path before doing any work (package-minor.sh does the same
# for phase a; see test_package_minor.sh).
#
# Run: bash tests/test_package_same_day.sh   (exit 0 = pass)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
S="$HERE/../scripts"

fail=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/out" "$TMP/bin"
# rpm tooling is only required, never run, before the guard.
for c in rpm rpm2cpio cpio; do printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/$c"; chmod +x "$TMP/bin/$c"; done
DATE=$(date -u +%Y%m%d)

run() { OUT=$(PATH="$TMP/bin:$PATH" CASKET_WORK="$TMP" CASKET_FORMAT=sqfs bash "$@" 2>&1); RC=$?; }
check() {   # check NAME OUTFILE MARKER_DIR
    { (( RC != 0 )) && grep -qF "already exists" <<<"$OUT" && [[ "$(cat "$2")" == live ]] && [[ ! -e "$3" ]]; } \
        && pass "$1" || { bad "$1"; echo "$OUT" | sed 's/^/       /'; }
}

echo "# same-day rebuild must not overwrite today's (live) casket"

mkdir -p "$TMP/phase-b/4.20/00-discover/configs" "$TMP/phase-b/4.20/10-bundles" "$TMP/phase-b/4.20/20-git"
F="$TMP/out/casket-${DATE}-ocp4.20-operators.sqfs.xz"; echo live > "$F"
run "$S/phase-b-package.sh" -v 4.20 -o "$TMP/out"
check "phase-b-package.sh refuses before staging" "$F" "$TMP/phase-b/4.20/50-out/stage"

F="$TMP/out/casket-${DATE}-layered-ocp4.20.sqfs.xz"; echo live > "$F"
mkdir -p "$TMP/phase-b-operand/_layered/4.20/keep"
run "$S/phase-b-operand-combine.sh" -v 4.20 -o "$TMP/out"
check "phase-b-operand-combine.sh refuses before assembling" "$F" "$TMP/phase-b-operand/_layered/4.20/stage"
[[ -d "$TMP/phase-b-operand/_layered/4.20/keep" ]] \
    && pass "phase-b-operand-combine.sh leaves the previous stage alone" \
    || bad "phase-b-operand-combine.sh leaves the previous stage alone"

mkdir -p "$TMP/srpms" "$TMP/phase-a-rpm/rpmdb"
F="$TMP/out/casket-${DATE}-ocp-srpms.sqfs.xz"; echo live > "$F"
CASKET_SRPM_DIR="$TMP/srpms" run "$S/phase-a-rpm-package.sh" -o "$TMP/out"
check "phase-a-rpm-package.sh refuses before staging" "$F" "$TMP/phase-a-rpm/50-out/stage"

echo "# casket_mkfs never leaves a partial image under the final name"
cat > "$TMP/bin/mksquashfs" <<'SH'
#!/bin/bash
echo half > "$2"; [[ "${MKSQ_FAIL:-0}" == 1 ]] && exit 1; echo image > "$2"
SH
chmod +x "$TMP/bin/mksquashfs"
mkdir -p "$TMP/stage"
F="$TMP/out/mkfs-test.sqfs.xz"
( export PATH="$TMP/bin:$PATH" CASKET_WORK="$TMP" CASKET_FORMAT=sqfs MKSQ_FAIL=1
  # shellcheck source=../scripts/lib.sh
  source "$S/lib.sh"; set +e; casket_mkfs "$TMP/stage" "$F"; exit $? )
RC=$?
{ (( RC != 0 )) && [[ ! -e "$F" && ! -e "$F.partial" ]]; } \
    && pass "a failed mksquashfs leaves neither the output nor a .partial" \
    || bad "a failed mksquashfs leaves neither the output nor a .partial (rc=$RC)"
( export PATH="$TMP/bin:$PATH" CASKET_WORK="$TMP" CASKET_FORMAT=sqfs
  # shellcheck source=../scripts/lib.sh
  source "$S/lib.sh"; casket_mkfs "$TMP/stage" "$F" )
RC=$?
{ (( RC == 0 )) && [[ "$(cat "$F" 2>/dev/null)" == image && ! -e "$F.partial" ]]; } \
    && pass "a successful mksquashfs is renamed into place" \
    || bad "a successful mksquashfs is renamed into place (rc=$RC)"

if (( fail )); then
    printf '\n%d test(s) failed\n' "$fail"; exit 1
fi
echo "all tests passed"
