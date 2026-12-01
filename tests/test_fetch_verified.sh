#!/bin/bash
# Tests for the verified-download helpers in scripts/lib.sh (issue #20):
# archive_valid, archive_present, fetch_archive_verified, git_store_path,
# archive_url_ref, fetch_git_archive. Network-free: curl is a PATH stub that
# copies a fixture chosen by the requested URL.
#
# Run: bash tests/test_fetch_verified.sh   (exit 0 = pass)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../scripts/lib.sh
source "$HERE/../scripts/lib.sh"
set +e +o pipefail

fail=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
# same <a> <b>: byte-identical (cmp is in diffutils, absent from the CI image)
same() { [[ -e "$1" && -e "$2" && "$(cksum < "$1")" == "$(cksum < "$2")" ]]; }
check() { if eval "$2"; then pass "$1"; else bad "$1"; fi; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

# ---- fixtures ---------------------------------------------------------------
mkdir -p "$T/src/repo-abc"
echo hello > "$T/src/repo-abc/README"
tar -czf "$T/good.tar.gz" -C "$T/src" repo-abc
sz=$(wc -c < "$T/good.tar.gz")
head -c $((sz / 2)) "$T/good.tar.gz" > "$T/truncated.tar.gz"
{ cat "$T/good.tar.gz"; printf 'GARBAGE-AFTER-EOF'; } > "$T/trailing.tar.gz"
printf 'not a gzip file' > "$T/plain.tar.gz"
head -c 4096 /dev/zero | tr '\0' x | gzip -c > "$T/notar.tar.gz"   # valid gzip, not a tar

# ---- curl stub --------------------------------------------------------------
# Serves $T/<FIXTURE_FOR_<last url path segment>> ; logs each URL to calls.log.
mkdir -p "$T/bin"
cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
out="" url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        --retry|--retry-delay|--connect-timeout) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
echo "$url" >> "$STUB_DIR/calls.log"
fixture="$(awk -v u="$url" -F'\t' '$1==u {print $2}' "$STUB_DIR/routes.tsv")"
[[ -n "$fixture" ]] || exit 22          # like curl -f on a 404
cp "$STUB_DIR/$fixture" "$out"
EOF
chmod +x "$T/bin/curl"
export PATH="$T/bin:$PATH" STUB_DIR="$T"
route() { printf '%s\t%s\n' "$1" "$2" >> "$T/routes.tsv"; }
calls() { wc -l < "$T/calls.log" 2>/dev/null | tr -d ' ' || echo 0; }
: > "$T/routes.tsv"; : > "$T/calls.log"

# ---- archive_valid ----------------------------------------------------------
check "archive_valid: good archive"            'archive_valid "$T/good.tar.gz"'
check "archive_valid: truncated rejected"      '! archive_valid "$T/truncated.tar.gz"'
check "archive_valid: trailing garbage rejected" '! archive_valid "$T/trailing.tar.gz"'
check "archive_valid: non-gzip rejected"       '! archive_valid "$T/plain.tar.gz"'
check "archive_valid: gzip-but-not-tar rejected" '! archive_valid "$T/notar.tar.gz"'
check "archive_valid: missing file rejected"   '! archive_valid "$T/nope.tar.gz"'
: > "$T/empty.tar.gz"
check "archive_valid: empty file rejected"     '! archive_valid "$T/empty.tar.gz"'

# ---- fetch_archive_verified -------------------------------------------------
mkdir -p "$T/out"
route "https://example/good.tar.gz" good.tar.gz
route "https://example/trunc.tar.gz" truncated.tar.gz
route "https://example/trail.tar.gz" trailing.tar.gz

check "fetch: valid download renamed into place" \
    'fetch_archive_verified https://example/good.tar.gz "$T/out/a.tar.gz" && same "$T/good.tar.gz" "$T/out/a.tar.gz"'
check "fetch: no temp file left after success" \
    '[[ -z "$(ls "$T/out" | grep partial)" ]]'

check "fetch: truncated download rejected" \
    '! fetch_archive_verified https://example/trunc.tar.gz "$T/out/b.tar.gz"'
check "fetch: truncated download never reaches dest" '[[ ! -e "$T/out/b.tar.gz" ]]'
check "fetch: trailing-garbage download rejected" \
    '! fetch_archive_verified https://example/trail.tar.gz "$T/out/b.tar.gz" && [[ ! -e "$T/out/b.tar.gz" ]]'
check "fetch: HTTP failure rejected" \
    '! fetch_archive_verified https://example/404.tar.gz "$T/out/b.tar.gz" && [[ ! -e "$T/out/b.tar.gz" ]]'
check "fetch: no temp files left after failures" \
    '[[ -z "$(ls "$T/out" | grep partial)" ]]'

# a failed re-download must not clobber a good existing dest
cp "$T/good.tar.gz" "$T/out/keep.tar.gz"
fetch_archive_verified https://example/trunc.tar.gz "$T/out/keep.tar.gz"
check "fetch: failure leaves existing dest untouched" 'same "$T/good.tar.gz" "$T/out/keep.tar.gz"'

# ---- archive_present --------------------------------------------------------
cp "$T/good.tar.gz" "$T/out/ok.tar.gz"
check "present: valid existing file is kept (skip)" 'archive_present "$T/out/ok.tar.gz" && [[ -s "$T/out/ok.tar.gz" ]]'
cp "$T/truncated.tar.gz" "$T/out/corrupt.tar.gz"
check "present: corrupt existing file reported absent" '! archive_present "$T/out/corrupt.tar.gz"'
check "present: corrupt existing file removed" '[[ ! -e "$T/out/corrupt.tar.gz" ]]'
ln -s "$T/does-not-exist.tar.gz" "$T/out/dangling.tar.gz"
check "present: dangling symlink removed" '! archive_present "$T/out/dangling.tar.gz" && [[ ! -L "$T/out/dangling.tar.gz" ]]'
check "present: absent file -> 1" '! archive_present "$T/out/absent.tar.gz"'

# corrupt existing file -> re-fetched (the fetch-stage skip/fetch pattern)
cp "$T/truncated.tar.gz" "$T/out/refetch.tar.gz"
archive_present "$T/out/refetch.tar.gz" || fetch_archive_verified https://example/good.tar.gz "$T/out/refetch.tar.gz"
check "present+fetch: corrupt existing file re-fetched" 'same "$T/good.tar.gz" "$T/out/refetch.tar.gz"'

# ---- archive_url_ref / git_store_path ---------------------------------------
SHA=0123456789abcdef0123456789abcdef01234567
check "url_ref: sha archive" '[[ "$(archive_url_ref https://github.com/o/r/archive/$SHA.tar.gz)" == "$SHA" ]]'
check "url_ref: tag archive" '[[ "$(archive_url_ref https://github.com/o/r/archive/refs/tags/v1.2.tar.gz)" == refs/tags/v1.2 ]]'

unset CASKET_GIT_STORE
check "store_path: unset store -> none" '! git_store_path https://github.com/o/r $SHA'
export CASKET_GIT_STORE="$T/store"
check "store_path: keyed by host/owner/repo/commit" \
    '[[ "$(git_store_path https://github.com/o/r.git $SHA)" == "$T/store/github.com/o/r/$SHA.tar.gz" ]]'
check "store_path: uppercase sha normalized" \
    '[[ "$(git_store_path https://github.com/o/r ${SHA^^})" == "$T/store/github.com/o/r/$SHA.tar.gz" ]]'
check "store_path: short sha not stored"  '! git_store_path https://github.com/o/r 0123456789ab'
check "store_path: tag ref not stored"    '! git_store_path https://github.com/o/r refs/tags/v1'
check "store_path: .. in repo rejected"   '! git_store_path https://github.com/o/../../etc $SHA'

# ---- fetch_git_archive ------------------------------------------------------
U="https://github.com/o/r/archive/$SHA.tar.gz"
route "$U" good.tar.gz
: > "$T/calls.log"
mkdir -p "$T/minor1" "$T/minor2"
check "git_archive: miss downloads into the store" \
    'fetch_git_archive https://github.com/o/r $SHA "$U" "$T/minor1/r.tar.gz" && [[ -s "$T/store/github.com/o/r/$SHA.tar.gz" ]]'
check "git_archive: dest is a valid archive" 'archive_valid "$T/minor1/r.tar.gz"'
check "git_archive: dest hardlinked to the store (same fs)" \
    '[[ "$(ls -i "$T/minor1/r.tar.gz" | awk "{print \$1}")" == "$(ls -i "$T/store/github.com/o/r/$SHA.tar.gz" | awk "{print \$1}")" ]]'
check "git_archive: second minor hits the store (no download)" \
    'fetch_git_archive https://github.com/o/r $SHA "$U" "$T/minor2/r.tar.gz" && [[ "$(calls)" == 1 ]] && archive_valid "$T/minor2/r.tar.gz"'

# a corrupt download never enters the store
BADSHA=fedcba9876543210fedcba9876543210fedcba98
route "https://github.com/o/r/archive/$BADSHA.tar.gz" truncated.tar.gz
check "git_archive: corrupt download rejected" \
    '! fetch_git_archive https://github.com/o/r $BADSHA "https://github.com/o/r/archive/$BADSHA.tar.gz" "$T/minor1/bad.tar.gz"'
check "git_archive: corrupt download not stored" '[[ ! -e "$T/store/github.com/o/r/$BADSHA.tar.gz" && ! -e "$T/minor1/bad.tar.gz" ]]'

# non-sha refs bypass the store
route "https://github.com/o/r/archive/refs/tags/v1.tar.gz" good.tar.gz
check "git_archive: tag ref fetched directly, not stored" \
    'fetch_git_archive https://github.com/o/r refs/tags/v1 https://github.com/o/r/archive/refs/tags/v1.tar.gz "$T/minor1/tag.tar.gz" && [[ -f "$T/minor1/tag.tar.gz" && ! -L "$T/minor1/tag.tar.gz" ]] && [[ -z "$(find "$T/store" -name "*v1*")" ]]'

# unset store -> plain verified fetch
unset CASKET_GIT_STORE
check "git_archive: no store -> plain verified fetch" \
    'fetch_git_archive https://github.com/o/r $SHA "$U" "$T/minor1/plain.tar.gz" && same "$T/good.tar.gz" "$T/minor1/plain.tar.gz"'

# link_from_store falls back to a symlink when a hardlink is impossible
export CASKET_GIT_STORE="$T/store"
mkdir -p "$T/bin2"
cat > "$T/bin2/ln" <<'EOF'
#!/bin/bash
# fake cross-fs: refuse hardlinks, allow symlinks
[[ " $* " == *" -s "* ]] && exec /bin/ln "$@"
echo "ln: Invalid cross-device link" >&2; exit 1
EOF
chmod +x "$T/bin2/ln"
PATH="$T/bin2:$PATH" link_from_store "$T/store/github.com/o/r/$SHA.tar.gz" "$T/minor2/sym.tar.gz"
check "link_from_store: cross-fs falls back to symlink" '[[ -L "$T/minor2/sym.tar.gz" ]] && archive_valid "$T/minor2/sym.tar.gz"'

# ---- fetch-git.sh end to end (xargs workers see the exported helpers) -------
# Needs GNU stat/numfmt, which fetch-git.sh itself uses; skipped elsewhere.
if stat -c%s / >/dev/null 2>&1 && command -v numfmt >/dev/null; then
    W="$T/work"; mkdir -p "$W/ocp9.9.9/00-discover" "$W/ocp9.9.9/10-git"
    SHA2=1111111111111111111111111111111111111111
    printf 'comp-a\thttps://github.com/o/r\t%s\ncomp-b\thttps://github.com/o/bad\t%s\n' "$SHA" "$SHA2" \
        > "$W/ocp9.9.9/00-discover/commits.tsv"
    route "https://github.com/o/bad/archive/$SHA2.tar.gz" truncated.tar.gz
    # a corrupt leftover from an earlier run must be re-fetched, not skipped
    cp "$T/truncated.tar.gz" "$W/ocp9.9.9/10-git/comp-a-${SHA:0:12}.tar.gz"
    CASKET_WORK="$W" CASKET_GIT_STORE="$T/store2" bash "$HERE/../scripts/fetch-git.sh" -v 9.9.9 --jobs 2 2>/dev/null
    L="$W/ocp9.9.9/10-git/fetch.log"
    check "fetch-git: corrupt leftover re-fetched (OK, not SKIP)" 'grep -q "^OK	comp-a" "$L"'
    check "fetch-git: re-fetched archive valid" 'archive_valid "$W/ocp9.9.9/10-git/comp-a-${SHA:0:12}.tar.gz"'
    check "fetch-git: truncated download is FAIL" 'grep -q "^FAIL	comp-b" "$L"'
    check "fetch-git: truncated download leaves no file" '[[ ! -e "$W/ocp9.9.9/10-git/comp-b-${SHA2:0:12}.tar.gz" ]]'
    check "fetch-git: archive placed in CASKET_GIT_STORE" '[[ -s "$T/store2/github.com/o/r/$SHA.tar.gz" ]]'
    CASKET_WORK="$W" CASKET_GIT_STORE="$T/store2" bash "$HERE/../scripts/fetch-git.sh" -v 9.9.9 --jobs 2 2>/dev/null
    check "fetch-git: valid archive skipped on rerun" 'grep -q "^SKIP	comp-a" "$L"'
else
    echo "  skip fetch-git.sh end-to-end (needs GNU stat/numfmt)"
fi

echo
if (( fail )); then echo "FAILED: $fail"; exit 1; fi
echo "all passed"
