#!/bin/bash
# Regression tests for opengrok/scripts/lib-run.sh (container mount and
# INDEXER_OPT builders used by run-opengrok.sh) and the webapp API token
# bootstrap in entrypoint-ro.sh. Network-free; podman/gosu/chown are stubbed.
#
# Run: bash tests/test_opengrok_run.sh   (exit 0 = pass)
# shellcheck disable=SC2034  # variables are read inside check's eval strings
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OG="$HERE/../opengrok/scripts"
# shellcheck source=../opengrok/scripts/lib-run.sh
source "$OG/lib-run.sh"
log() { :; }

fail=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
check() { if eval "$2"; then pass "$1"; else bad "$1"; fi; }
has_arg() { local a; for a in "${MOUNT_ARGS[@]}"; do [ "$a" = "$1" ] && return 0; done; return 1; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

echo "# build_mount_args: parent mode (default)"
build_mount_args parent /srv/opengrok-src /srv/opengrok-src.gen /srv /srv
check "staging tree bound at /opengrok/src" 'has_arg /srv/opengrok-src:/opengrok/src:ro'
check "one parent bind with ro,rslave propagation" 'has_arg /srv:/srv:ro,rslave'
check "no per-casket binds" '[ "${#MOUNT_ARGS[@]}" -eq 4 ]'

build_mount_args parent /data/stage /data/stage.gen /srv /srv
check "generation root outside the parent gets its own bind" 'has_arg /data/stage.gen:/data/stage.gen:ro'

build_mount_args parent /srv/opengrok-src /srv/opengrok-src.gen /srv /mnt/elsewhere 2>/dev/null; rc=$?
check "SRV_ROOT outside the parent is refused" '[ "$rc" -ne 0 ]'
build_mount_args parent /srv/opengrok-src /srv/opengrok-src.gen /srvfoo /srv 2>/dev/null; rc=$?
check "prefix match is path-aware (/srv is not under /srvfoo)" '[ "$rc" -ne 0 ]'
build_mount_args bogus /a /b /c /d 2>/dev/null; rc=$?
check "unknown mode is refused" '[ "$rc" -ne 0 ]'

echo "# build_mount_args: per-mount (legacy) mode"
SRV="$T/srv"
mkdir -p "$SRV/sources-ocp4.20.2/git/etcd-1234567" "$SRV/sources-ocp-srpms/srpms/bash-5" \
         "$SRV/sources-unused/git" "$SRV/opengrok-src.gen/g1/ocp-4.20.2" \
         "$SRV/opengrok-src.gen/g1/srpms-4.20.2" "$SRV/opengrok-src"
ln -s "$SRV/sources-ocp4.20.2/git/etcd-1234567" "$SRV/opengrok-src.gen/g1/ocp-4.20.2/etcd"
ln -s "$SRV/sources-ocp-srpms/srpms/bash-5" "$SRV/opengrok-src.gen/g1/srpms-4.20.2/bash"
ln -s "$SRV/opengrok-src.gen/g1/ocp-4.20.2" "$SRV/opengrok-src/ocp-4.20.2"
ln -s "$SRV/opengrok-src.gen/g1/srpms-4.20.2" "$SRV/opengrok-src/srpms-4.20.2"
build_mount_args per-mount "$SRV/opengrok-src" "$SRV/opengrok-src.gen" "$SRV" "$SRV"
check "follows project symlinks into the generation to find caskets" \
      'has_arg "$SRV/sources-ocp4.20.2:$SRV/sources-ocp4.20.2:ro"'
check "srpms casket bound" 'has_arg "$SRV/sources-ocp-srpms:$SRV/sources-ocp-srpms:ro"'
check "unreferenced casket not bound" '! has_arg "$SRV/sources-unused:$SRV/sources-unused:ro"'
check "generation root bound" 'has_arg "$SRV/opengrok-src.gen:$SRV/opengrok-src.gen:ro"'
check "no rslave in per-mount mode" '! printf "%s\n" "${MOUNT_ARGS[@]}" | grep -q rslave'

echo "# build_indexer_opt"
opt="$(build_indexer_opt /srv /srv/opengrok-src.gen /opengrok/etc/webapp_api_token " -i a -i b")"
check "passes the API token by file reference" \
      'case " $opt " in *" --token @/opengrok/etc/webapp_api_token "*) true;; *) false;; esac'
check "keeps disableRepository + canonicalRoot" \
      'case "$opt" in "--disableRepository Perforce --disableRepository git --disableRepository CVS --canonicalRoot /srv/"*) true;; *) false;; esac'
check "ignore patterns appended" 'case "$opt" in *" -i a -i b") true;; *) false;; esac'
check "no extra canonicalRoot when generations are under SRV_ROOT" \
      '[ "$(printf "%s" "$opt" | grep -o -- "--canonicalRoot" | wc -l | tr -d " ")" = 1 ]'
opt="$(build_indexer_opt /srv /data/stage.gen "" "")"
check "generation root outside SRV_ROOT gets a canonicalRoot" \
      'case "$opt" in *"--canonicalRoot /data/stage.gen/"*) true;; *) false;; esac'
check "empty token file = no --token" 'case "$opt" in *--token*) false;; *) true;; esac'

echo "# entrypoint-ro.sh: token bootstrap"
STUB="$T/bin"; mkdir -p "$STUB"
printf '#!/bin/sh\nexit 0\n' > "$STUB/chown"
printf '#!/bin/sh\necho appuser\n' > "$STUB/stat"
printf '#!/bin/sh\necho "gosu $*"\n' > "$STUB/gosu"
chmod +x "$STUB"/*
ETC="$T/etc"
out="$(PATH="$STUB:$PATH" OPENGROK_INDEXER_TOKEN_FILE="$ETC/webapp_api_token" bash "$OG/entrypoint-ro.sh" 2>&1)"
check "creates the token file before start.py runs" '[ -s "$ETC/webapp_api_token" ]'
tok="$(head -n1 "$ETC/webapp_api_token" 2>/dev/null)"
check "token is 64 hex chars (start.py format)" 'printf "%s" "$tok" | grep -Eqx "[0-9a-f]{64}"'
check "headers file carries the same bearer token" \
      '[ "$(cat "$ETC/webapp_api_headers")" = "Authorization: Bearer $tok" ]'
check "token file is private (0600)" \
      '[ "$(ls -l "$ETC/webapp_api_token" | cut -c1-10)" = "-rw-------" ]'
check "still execs start.py" 'printf "%s\n" "$out" | grep -q "gosu appuser /scripts/start.py"'
PATH="$STUB:$PATH" OPENGROK_INDEXER_TOKEN_FILE="$ETC/webapp_api_token" bash "$OG/entrypoint-ro.sh" >/dev/null 2>&1
check "an existing token is kept across restarts" '[ "$(head -n1 "$ETC/webapp_api_token")" = "$tok" ]'
rm -f "$ETC/webapp_api_headers"
PATH="$STUB:$PATH" OPENGROK_INDEXER_TOKEN_FILE="$ETC/webapp_api_token" bash "$OG/entrypoint-ro.sh" >/dev/null 2>&1
tok2="$(head -n1 "$ETC/webapp_api_token")"
check "a half-present pair is regenerated together (as start.py does)" \
      '[ "$tok2" != "$tok" ] && [ "$(cat "$ETC/webapp_api_headers")" = "Authorization: Bearer $tok2" ]'
rm -rf "$ETC"
PATH="$STUB:$PATH" OPENGROK_INDEXER_TOKEN_FILE="" bash "$OG/entrypoint-ro.sh" >/dev/null 2>&1
check "empty OPENGROK_INDEXER_TOKEN_FILE creates nothing" '[ ! -e "$ETC" ]'

echo "# run-opengrok.sh wiring"
RUN="$OG/run-opengrok.sh"
check "uses build_mount_args output for podman create" 'grep -q "\"\${MOUNT_ARGS\[@\]}\"" "$RUN"'
check "INDEXER_OPT comes from build_indexer_opt" 'grep -q "INDEXER_OPT=\"\$(build_indexer_opt" "$RUN"'
check "token file env reaches the entrypoint" 'grep -q -- "-e OPENGROK_INDEXER_TOKEN_FILE=" "$RUN"'

if (( fail )); then
    printf '\n%d test(s) FAILED\n' "$fail"; exit 1
fi
printf '\nall opengrok run tests passed\n'
