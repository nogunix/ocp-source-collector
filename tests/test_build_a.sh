#!/bin/bash
# Tests for casket-build.sh --phase a input selection (issue #40): what the
# per-minor build merges, and when it must refuse rather than drop a patch.
# Dry-run only (no --apply): nothing is fetched, built or registered; curl is
# stubbed so the "current patch" is fixed.
#
# Run: tests/test_build_a.sh   (exit 0 = pass)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="$HERE/../scripts/casket-build.sh"
REGISTRY_PY="$HERE/../scripts/registry.py"

fail=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/state" "$TMP/bin" "$TMP/srv"
# The update graph answers $TMP/graph.json (absent = unreachable); the mirror
# answers "4.20.51". The newest patch in every graph below is 4.20.51 too.
cat > "$TMP/bin/curl" <<EOF
#!/bin/bash
case "\${*: -1}" in
    *upgrades_info*) [[ -s "$TMP/graph.json" ]] && cat "$TMP/graph.json" || exit 22 ;;
    *) echo "  Version: 4.20.51" ;;
esac
EOF
graph() {   # graph <patch>...: the stable-4.20 channel lists these
    local p nodes=()
    for p in "$@"; do nodes+=("{\"version\":\"$p\"}"); done
    local IFS=,
    printf '{"nodes":[%s]}\n' "${nodes[*]}" > "$TMP/graph.json"
}
graph 4.20.40 4.20.46 4.20.49 4.20.51
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/oc"
chmod +x "$TMP/bin/curl" "$TMP/bin/oc"

# entry <entry_id> <status> <fingerprint> <mount>
entry() {
    printf '{"entry_id":%s,"id":"a-4.20","phase":"a","unit":"4.20","status":"%s","built_at":"2026-12-01T00:00:00Z","artifact_path":"/x/%s","mount_path":"%s","fingerprint":"%s","retired_at":null}' \
        "$1" "$2" "$1" "$4" "$3"
}
registry() { local IFS=,; printf '{"artifacts":[%s]}\n' "$*" > "$TMP/state/registry.json"; }
build() {
    OUT=$(PATH="$TMP/bin:$PATH" CASKET_SRV="$TMP/srv" CASKET_WORK="$TMP" CASKET_BUILD_ENV=/dev/null \
          REGISTRY_PY="${REG:-$REGISTRY_PY}" bash "$BUILD" --phase a --unit 4.20 2>&1); RC=$?
}
has() { grep -qF -- "$1" <<<"$OUT"; }
unit() {   # unit <dir>: a readable per-patch casket root
    mkdir -p "$1/git" "$1/meta"; printf 'dir\n' > "$1/git/INDEX.tsv"; echo '{}' > "$1/meta/MANIFEST.json"
}

echo "# first per-minor build absorbs the live per-patch caskets"
unit "$TMP/srv/sources-ocp4.20.46"; unit "$TMP/srv/sources-ocp4.20.49"
registry "$(entry 1 live 4.20.46 "$TMP/srv/sources-ocp4.20.46")" \
         "$(entry 2 live 4.20.49 "$TMP/srv/sources-ocp4.20.49")"
build
{ (( RC == 0 )) && has "--add 4.20.46=$TMP/srv/sources-ocp4.20.46 --add 4.20.49=$TMP/srv/sources-ocp4.20.49 --add 4.20.51=" \
  && has "package.sh -v 4.20.51 --stage-only"; } \
    && pass "every live per-patch casket and the new stage are merged" \
    || { bad "every live per-patch casket and the new stage are merged"; echo "$OUT" | sed 's/^/       /'; }

echo "# later builds merge into the live per-minor casket"
mkdir -p "$TMP/srv/sources-ocp4.20/by-ocp/4.20.49"
registry "$(entry 3 live 4.20.49 "$TMP/srv/sources-ocp4.20")"
build
{ (( RC == 0 )) && has "package-minor.sh -m 4.20 --base $TMP/srv/sources-ocp4.20 --add 4.20.51="; } \
    && pass "base is the live per-minor casket" || { bad "base is the live per-minor casket"; echo "$OUT" | sed 's/^/       /'; }

echo "# z-streams pre-fetched by casket-fetch-zstreams.sh are absorbed (#46)"
graph 4.20.46 4.20.48 4.20.50 4.20.51
for p in 4.20.48 4.20.50 4.20.505 4.20.52 4.21.3; do
    mkdir -p "$TMP/ocp$p/40-manifest"; echo '{}' > "$TMP/ocp$p/40-manifest/MANIFEST.json"
done
mkdir -p "$TMP/ocp4.20.47/40-manifest"   # fetch never finished: no MANIFEST.json
registry "$(entry 3 live 4.20.46 "$TMP/srv/sources-ocp4.20")"
build
{ (( RC == 0 )) \
  && has "--base $TMP/srv/sources-ocp4.20 --add 4.20.48=$TMP/ocp4.20.48/50-out/stage --add 4.20.50=$TMP/ocp4.20.50/50-out/stage --add 4.20.51=$TMP/ocp4.20.51/50-out/stage -o" \
  && has "package.sh -v 4.20.48 --stage-only" && has "fetch-git.sh -v 4.20.50" \
  && has "absorbing 2 intermediate z-stream(s): 4.20.48 4.20.50"; } \
    && pass "fetched patches between live and current go into one package-minor run" \
    || { bad "fetched patches between live and current go into one package-minor run"; echo "$OUT" | sed 's/^/       /'; }
{ ! has "4.20.47" && ! has "4.20.52" && ! has "4.20.505" && ! has "4.21.3"; } \
    && pass "unfinished, newer-than-current and other-minor fetches are left out" \
    || { bad "unfinished, newer-than-current and other-minor fetches are left out"; echo "$OUT" | sed 's/^/       /'; }

registry "$(entry 3 live 4.20.49 "$TMP/srv/sources-ocp4.20")"
build
{ (( RC == 0 )) && has "--add 4.20.50=" && ! has "4.20.48"; } \
    && pass "a patch at or below the newest live one is never re-added" \
    || { bad "a patch at or below the newest live one is never re-added"; echo "$OUT" | sed 's/^/       /'; }
rm -rf "$TMP"/ocp4.2*

echo "# channel patches the weekly fetch missed are fetched by the build (#46)"
graph 4.20.45 4.20.46 4.20.47 4.20.48 4.20.49 4.20.50 4.20.51 4.21.2
mkdir -p "$TMP/ocp4.20.48/40-manifest"; echo '{}' > "$TMP/ocp4.20.48/40-manifest/MANIFEST.json"
mkdir -p "$TMP/ocp4.20.44/40-manifest"; echo '{}' > "$TMP/ocp4.20.44/40-manifest/MANIFEST.json"
registry "$(entry 3 live 4.20.46 "$TMP/srv/sources-ocp4.20")"
build
{ (( RC == 0 )) \
  && has "absorbing 4 intermediate z-stream(s): 4.20.47 4.20.48 4.20.49 4.20.50" \
  && has "discover.sh -v 4.20.47" && has "discover.sh -v 4.20.49" \
  && has "--add 4.20.47=$TMP/ocp4.20.47/50-out/stage --add 4.20.48=$TMP/ocp4.20.48/50-out/stage --add 4.20.49=$TMP/ocp4.20.49/50-out/stage --add 4.20.50=$TMP/ocp4.20.50/50-out/stage --add 4.20.51=" \
  && ! has "4.20.45" && ! has "4.20.44" && ! has "4.21.2"; } \
    && pass "every channel patch between live and current goes in, fetched or not" \
    || { bad "every channel patch between live and current goes in, fetched or not"; echo "$OUT" | sed 's/^/       /'; }

echo '{"nodes":[{"version":"4.20.51"}]}' > "$TMP/graph.json"
build
{ (( RC == 0 )) && has "--add 4.20.48=" && ! has "4.20.47" && ! has "4.20.49"; } \
    && pass "a collected patch since pulled from the channel is still absorbed" \
    || { bad "a collected patch since pulled from the channel is still absorbed"; echo "$OUT" | sed 's/^/       /'; }

rm -f "$TMP/graph.json"
build
{ (( RC != 0 )) && has "could not list 4.20 patches from the update graph" && ! has "discover.sh"; } \
    && pass "an unreadable graph stops the build before any fetch" \
    || { bad "an unreadable graph stops the build before any fetch"; echo "$OUT" | sed 's/^/       /'; }

registry
build
{ (( RC == 0 )) && has "--add 4.20.51=" && ! has "absorbing"; } \
    && pass "with nothing live the graph is not needed (newest patch only)" \
    || { bad "with nothing live the graph is not needed (newest patch only)"; echo "$OUT" | sed 's/^/       /'; }
graph 4.20.40 4.20.46 4.20.49 4.20.51
rm -rf "$TMP"/ocp4.2*

echo "# refusals that keep a patch from being dropped"
registry "$(entry 3 live 4.20.49 "$TMP/srv/sources-ocp4.20")" \
         "$(entry 4 staged 4.20.50 "$TMP/srv/sources-ocp4.20")"
build
{ (( RC != 0 )) && has "unswapped staged build (entry 4 = 4.20.50)" && ! has "discover.sh"; } \
    && pass "an unswapped staged build stops the next build before any fetch" \
    || { bad "an unswapped staged build stops the next build before any fetch"; echo "$OUT" | sed 's/^/       /'; }

registry "$(entry 1 live 4.20.46 "$TMP/srv/sources-ocp4.20.99")"
build
{ (( RC != 0 )) && has "not readable" && ! has "discover.sh"; } \
    && pass "an unmounted live casket stops the build" || { bad "an unmounted live casket stops the build"; echo "$OUT" | sed 's/^/       /'; }

registry "$(entry 1 live 4.20.46 "")"
build
{ (( RC != 0 )) && has "has no mount_path"; } \
    && pass "a live entry without mount_path stops the build" || { bad "a live entry without mount_path stops the build"; echo "$OUT" | sed 's/^/       /'; }

registry "$(entry 3 live 4.20.49 "$TMP/srv/sources-ocp4.20")"
cat > "$TMP/fakereg.py" <<PY
import sys
sys.exit("boom")
PY
REG="$TMP/fakereg.py" build
{ (( RC != 0 )) && has "could not read the registry" && ! has "discover.sh"; } \
    && pass "an unreadable registry stops the build (not 'nothing live')" \
    || { bad "an unreadable registry stops the build (not 'nothing live')"; echo "$OUT" | sed 's/^/       /'; }

echo "# same-day rebuild is caught before the fetch"
mkdir -p "$TMP/out"
touch "$TMP/out/casket-$(date -u +%Y%m%d)-ocp4.20.sqfs.xz"
registry "$(entry 3 live 4.20.49 "$TMP/srv/sources-ocp4.20")"
OUT=$(PATH="$TMP/bin:$PATH" CASKET_SRV="$TMP/srv" CASKET_WORK="$TMP" CASKET_BUILD_ENV=/dev/null \
      CASKET_OUT="$TMP/out" REGISTRY_PY="$REGISTRY_PY" bash "$BUILD" --phase a --unit 4.20 2>&1); RC=$?
{ (( RC == 0 )) && has "already exists; --apply would refuse to build"; } \
    && pass "dry-run warns that today's output already exists" \
    || { bad "dry-run warns that today's output already exists"; echo "$OUT" | sed 's/^/       /'; }

if (( fail )); then
    printf '\n%d test(s) failed\n' "$fail"; exit 1
fi
printf '\nall tests passed\n'
