#!/bin/bash
# Tests for scripts/casket-fetch-zstreams.sh (#46): which z-streams the weekly
# fetch collects, and how it reports. Network-free: curl answers a fixed update
# graph, and discover/fetch-git/manifest are stubs that log their calls and
# write a MANIFEST.json.
#
# Run: bash tests/test_fetch_zstreams.sh   (exit 0 = pass)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/../scripts"

fail=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
check() { if eval "$2"; then pass "$1"; else bad "$1"; printf '%s\n' "$OUT" | sed 's/^/       /'; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/scripts" "$TMP/bin" "$TMP/state" "$TMP/config"
# A private copy of the script next to stub pipeline stages: it calls them
# through $SCRIPT_DIR.
cp "$SRC"/casket-fetch-zstreams.sh "$SRC"/lib.sh "$SRC"/lib-fingerprint.sh \
   "$SRC"/lib-minor.sh "$SRC"/registry.py "$TMP/scripts/"
for s in discover fetch-git manifest; do
    cat > "$TMP/scripts/$s.sh" <<EOF
#!/bin/bash
v="\$2"
echo "$s \$v" >> "$TMP/calls.log"
[[ " \${STUB_FAIL:-} " == *" $s:\$v "* ]] && exit 1
if [[ "$s" == manifest ]]; then
    mkdir -p "$TMP/ocp\$v/40-manifest"
    printf '{"totals":{"tarballs_fail":%s}}\n' "\${STUB_TARFAIL:-0}" > "$TMP/ocp\$v/40-manifest/MANIFEST.json"
fi
exit 0
EOF
    chmod +x "$TMP/scripts/$s.sh"
done
cat > "$TMP/bin/curl" <<'EOF'
#!/bin/bash
[[ -n "${GRAPH_FAIL:-}" ]] && exit 22
case "${*: -1}" in
    *stable-4.20*) echo '{"nodes":[{"version":"4.19.40"},{"version":"4.20.46"},{"version":"4.20.47"},{"version":"4.20.48"},{"version":"4.20.9"}]}' ;;
    *stable-4.21*) echo '{"nodes":[{"version":"4.21.5"}]}' ;;
    *) exit 22 ;;
esac
EOF
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/flock"
chmod +x "$TMP/bin/curl" "$TMP/bin/flock"
printf '4.20\n4.21\n4.22\n' > "$TMP/config/minors.txt"

entry() {   # entry <id> <unit> <status> <fingerprint>
    printf '{"entry_id":%s,"id":"a-%s","phase":"a","unit":"%s","status":"%s","built_at":"2026-12-01T00:00:00Z","artifact_path":"/x/%s","mount_path":"/srv/sources-ocp%s","fingerprint":"%s","retired_at":null}' \
        "$1" "$2" "$2" "$3" "$1" "$2" "$4"
}
registry() { local IFS=,; printf '{"artifacts":[%s]}\n' "$*" > "$TMP/state/registry.json"; }
run() {
    : > "$TMP/calls.log"
    OUT=$(PATH="$TMP/bin:$PATH" CASKET_WORK="$TMP" CASKET_BUILD_ENV=/dev/null CASKET_GIT_STORE="$TMP/store" \
          bash "$TMP/scripts/casket-fetch-zstreams.sh" "$@" 2>&1); RC=$?
    CALLS=$(cat "$TMP/calls.log")
}
status() { cat "$TMP/state/zstream-fetch.status"; }

# 4.20 live at 4.20.46, 4.21 live at 4.21.5, 4.22 nothing live.
registry "$(entry 1 4.20 live 4.20.46)" "$(entry 2 4.21 live 4.21.5)" "$(entry 3 4.20 retired 4.20.40)"

echo "# dry-run"
run
check "dry-run exits 0"                       '(( RC == 0 ))'
check "dry-run lists the patches newer than live" 'grep -q "4.20 *would-fetch *live=4.20.46 fetch=4.20.47 4.20.48" <<<"$(status)"'
check "dry-run runs no pipeline stage"        '[[ -z "$CALLS" ]]'
check "minor already at the channel head is up to date" 'grep -q "4.21 *up-to-date *live=4.21.5" <<<"$(status)"'
check "minor with nothing live is skipped"    'grep -q "4.22 *no-live" <<<"$(status)"'

echo "# apply"
run --apply
check "apply exits 0"                         '(( RC == 0 ))'
check "each new patch goes discover -> fetch-git -> manifest" \
    '[[ "$CALLS" == $'"'"'discover 4.20.47\nfetch-git 4.20.47\nmanifest 4.20.47\ndiscover 4.20.48\nfetch-git 4.20.48\nmanifest 4.20.48'"'"' ]]'
check "older, live and other-minor patches are not fetched" '! grep -qE "4\.20\.(9|46)|4\.19|4\.21" <<<"$CALLS"'
check "status reports what was fetched"       'grep -q "4.20 *fetched *live=4.20.46 fetched=4.20.47 4.20.48" <<<"$(status)"'

run --apply
check "a fetched patch is not fetched again"  '[[ -z "$CALLS" ]] && grep -q "4.20 *up-to-date .*fetched=4.20.47 4.20.48" <<<"$(status)"'

echo "# failures"
rm -rf "$TMP"/ocp4.20.4*
STUB_FAIL="fetch-git:4.20.47" run --apply --minor 4.20
check "a failed stage makes the run fail"     '(( RC != 0 ))'
check "the failure is named; later patches still run" \
    'grep -q "4.20 *FETCH-FAILED .*fetched=4.20.48 failed=4.20.47" <<<"$(status)"'
run --apply --minor 4.20
check "the next run retries the failed patch only" \
    '(( RC == 0 )) && grep -q "discover 4.20.47" <<<"$CALLS" && ! grep -q "4.20.48" <<<"$CALLS"'

rm -rf "$TMP"/ocp4.20.4*
STUB_TARFAIL=2 run --apply --minor 4.20
check "failed tarballs are reported but do not fail the run" \
    '(( RC == 0 )) && grep -q "tarball-fails=4.20.47:2 4.20.48:2 (retried by the build)" <<<"$(status)"'

GRAPH_FAIL=1 run --apply --minor 4.20
check "unreachable graph fails the run"       '(( RC != 0 )) && grep -q "4.20 *UNREACHABLE" <<<"$(status)"'

echo '{"artifacts": [' > "$TMP/state/registry.json"
run --minor 4.20
check "unreadable registry fails the run"     '(( RC != 0 )) && grep -q "4.20 *REGISTRY-ERR" <<<"$(status)"'

run --minor 4.2x
check "a malformed --minor is rejected"       '(( RC != 0 )) && grep -q "bad minor" <<<"$OUT"'

registry "$(entry 1 4.20 live 4.20.46)"
rm -f "$TMP/state/zstream-fetch.status"; mkdir "$TMP/state/zstream-fetch.status"   # unwritable
run --minor 4.20
check "an unwritable status file fails the run" \
    '(( RC != 0 )) && grep -q "could not write" <<<"$OUT" && ! grep -q "summary written" <<<"$OUT"'
rmdir "$TMP/state/zstream-fetch.status"

for opt in --minor --arch --jobs; do
    OUT=$(timeout 10 bash "$TMP/scripts/casket-fetch-zstreams.sh" "$opt" 2>&1); RC=$?
    check "a trailing $opt without a value is rejected (no endless loop)" \
        '(( RC != 0 && RC != 124 )) && grep -qF -- "$opt needs a value" <<<"$OUT"'
done

if (( fail )); then
    printf '\n%d test(s) failed\n' "$fail"; exit 1
fi
printf '\nall tests passed\n'
