#!/bin/bash
# Tests for read_units(), latest_patch_in_graph(), fetch_patch() and
# phase_a_rpm_fingerprint() in scripts/lib-fingerprint.sh (network-free: curl is stubbed).
#
# Run: bash tests/test_fingerprint.sh   (exit 0 = pass)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=../scripts/lib.sh
source "$HERE/../scripts/lib.sh"
# shellcheck source=../scripts/lib-fingerprint.sh
source "$HERE/../scripts/lib-fingerprint.sh"
set +e +o pipefail

fail=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }

eq() {
    if [[ "$2" == "$3" ]]; then pass "$1"; else
        bad "$1"; printf '         expected: %s\n         actual:   %s\n' "$2" "$3"
    fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --- read_units: basic config file -------------------------------------------
cat > "$TMP/minors.txt" << 'EOF'
# comment line
4.14
4.15

4.16
  # indented comment
4.17
EOF

got=$(read_units "$TMP/minors.txt" | tr '\n' ',')
eq "read_units skips comments and blanks" "4.14,4.15,4.16,4.17," "$got"

# --- read_units: empty file --------------------------------------------------
: > "$TMP/empty.txt"
got=$(read_units "$TMP/empty.txt" 2>/dev/null)
eq "read_units on empty file produces nothing" "" "$got"

# --- read_units: all comments -------------------------------------------------
cat > "$TMP/comments.txt" << 'EOF'
# only comments
# nothing else
EOF
got=$(read_units "$TMP/comments.txt" 2>/dev/null)
eq "read_units on all-comment file produces nothing" "" "$got"

# --- read_units: single line, no trailing newline ----------------------------
printf '4.20' > "$TMP/single.txt"
got=$(read_units "$TMP/single.txt")
eq "read_units on single line without newline" "4.20" "$got"

# --- latest_patch_in_graph ----------------------------------------------------
# stable-5.0 also lists 4.22.x (upgrade sources); candidate channels carry rcs.
cat > "$TMP/graph.json" << 'EOF'
{"nodes":[{"version":"4.22.21"},{"version":"4.22.22"},{"version":"5.0.0-rc.8"},
          {"version":"5.0.0"},{"version":"5.0.1"}],"edges":[[0,3],[1,4],[3,4]]}
EOF
eq "graph: picks the minor's patch, not the previous minor's" \
   "5.0.1" "$(latest_patch_in_graph 5.0 < "$TMP/graph.json")"
eq "graph: previous minor filtered by prefix" \
   "4.22.22" "$(latest_patch_in_graph 4.22 < "$TMP/graph.json")"

echo '{"nodes":[{"version":"4.22.9"},{"version":"4.22.22"},{"version":"4.22.10"}]}' > "$TMP/num.json"
eq "graph: numeric compare (4.22.22 > 4.22.9)" \
   "4.22.22" "$(latest_patch_in_graph 4.22 < "$TMP/num.json")"

echo '{"nodes":[{"version":"4.2.30"},{"version":"4.22.1"}]}' > "$TMP/prefix.json"
eq "graph: 4.2 does not match 4.22.x" \
   "4.2.30" "$(latest_patch_in_graph 4.2 < "$TMP/prefix.json")"

echo '{"nodes":[{"version":"5.0.0-ec.1"},{"version":"5.0.0-rc.0"}]}' > "$TMP/rc.json"
eq "graph: pre-releases only -> nothing" "" "$(latest_patch_in_graph 5.0 < "$TMP/rc.json")"
eq "graph: empty node list -> nothing" "" "$(echo '{"nodes":[]}' | latest_patch_in_graph 5.0)"
eq "graph: non-JSON (error page) -> nothing" "" "$(echo '<html>502</html>' | latest_patch_in_graph 5.0)"
eq "graph: empty input -> nothing" "" "$(latest_patch_in_graph 5.0 < /dev/null)"

# --- patches_in_graph ----------------------------------------------------------
eq "graph: all patches of the minor, numeric order" \
   "4.22.9,4.22.10,4.22.22," "$(patches_in_graph 4.22 < "$TMP/num.json" | tr '\n' ,)"
eq "graph: all patches skip previous minor and pre-releases" \
   "5.0.0,5.0.1," "$(patches_in_graph 5.0 < "$TMP/graph.json" | tr '\n' ,)"
eq "graph: all patches deduped" "4.22.1," \
   "$(echo '{"nodes":[{"version":"4.22.1"},{"version":"4.22.1"}]}' | patches_in_graph 4.22 | tr '\n' ,)"
eq "graph: all patches on non-JSON -> nothing" "" "$(echo '<html>' | patches_in_graph 4.22)"

# --- fetch_patch: graph first, mirror fallback --------------------------------
# curl is stubbed per case: GRAPH_BODY / MIRROR_BODY are what each endpoint
# returns; "FAIL" makes that endpoint fail like a network error.
curl() {
    local url="${*: -1}" body
    case "$url" in
        *upgrades_info*) body="$GRAPH_BODY" ;;
        *release.txt)    body="$MIRROR_BODY" ;;
        *)               return 99 ;;
    esac
    [[ "$body" == FAIL ]] && return 22
    printf '%s\n' "$body"
}
MIRROR_TXT=$'Name:      4.22.18\n  Version:  4.22.18\n'

GRAPH_BODY=$(cat "$TMP/num.json") MIRROR_BODY="$MIRROR_TXT"
eq "fetch_patch: graph wins over a stale mirror" "4.22.22" "$(fetch_patch 4.22)"

GRAPH_BODY=FAIL MIRROR_BODY="$MIRROR_TXT"
eq "fetch_patch: graph down -> mirror" "4.22.18" "$(fetch_patch 4.22)"

GRAPH_BODY='{"nodes":[]}' MIRROR_BODY="$MIRROR_TXT"
eq "fetch_patch: graph has no GA patch -> mirror" "4.22.18" "$(fetch_patch 4.22)"

GRAPH_BODY=FAIL MIRROR_BODY=FAIL
got=$(set -o pipefail; fetch_patch 5.0); rc=$?
eq "fetch_patch: both down -> empty" "" "$got"
if (( rc != 0 )); then pass "fetch_patch: both down -> non-zero (callers' '|| continue')"
else bad "fetch_patch: both down -> non-zero (callers' '|| continue')"; fi

# --- fetch_patches: graph only (the mirror names a single patch) -------------
GRAPH_BODY=$(cat "$TMP/num.json") MIRROR_BODY="$MIRROR_TXT"
eq "fetch_patches: every patch from the graph" "4.22.9,4.22.10,4.22.22," "$(fetch_patches 4.22 | tr '\n' ,)"
GRAPH_BODY=FAIL MIRROR_BODY="$MIRROR_TXT"
got=$(fetch_patches 4.22); rc=$?
eq "fetch_patches: graph down -> empty (no mirror fallback)" "" "$got"
if (( rc != 0 )); then pass "fetch_patches: graph down -> non-zero"; else bad "fetch_patches: graph down -> non-zero"; fi

# --- phase_a_rpm_fingerprint: all-or-nothing ----------------------------------
# A failed fetch for one minor must yield empty + non-zero (-> UNREACHABLE),
# never a hash over "<minor>:" (-> a false STALE / manual-needed).
mkdir -p "$TMP/cfg"
printf '4.21\n4.22\n' > "$TMP/cfg/phase-a-rpm-minors.txt"
SAVED_CONFIG_DIR="$CONFIG_DIR"; CONFIG_DIR="$TMP/cfg"

GRAPH_BODY='{"nodes":[{"version":"4.21.5"},{"version":"4.22.22"}]}' MIRROR_BODY=FAIL
want=$(printf '4.21:4.21.5\n4.22:4.22.22\n' | sha256sum | awk '{print $1}')
got=$(phase_a_rpm_fingerprint); rc=$?
eq "a-rpm fingerprint: all minors reachable -> sha256 of pairs" "$want" "$got"
eq "a-rpm fingerprint: all minors reachable -> rc 0" "0" "$rc"

# graph knows only 4.22, mirror is down: 4.21 cannot be resolved
GRAPH_BODY='{"nodes":[{"version":"4.22.22"}]}' MIRROR_BODY=FAIL
got=$(phase_a_rpm_fingerprint); rc=$?
eq "a-rpm fingerprint: one minor unreachable -> empty" "" "$got"
if (( rc != 0 )); then pass "a-rpm fingerprint: one minor unreachable -> non-zero"
else bad "a-rpm fingerprint: one minor unreachable -> non-zero"; fi

# same failure under set -e (casket-build.sh's context): the assignment aborts
( set -e; fp=$(phase_a_rpm_fingerprint); echo "reached:$fp" ) > "$TMP/sete.out" 2>&1
eq "a-rpm fingerprint: failure aborts a set -e caller" "" "$(cat "$TMP/sete.out")"

CONFIG_DIR="$SAVED_CONFIG_DIR"
unset -f curl

if (( fail )); then
    printf '\n%d test(s) failed\n' "$fail"; exit 1
fi
printf '\nall tests passed\n'
