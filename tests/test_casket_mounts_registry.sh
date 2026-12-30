#!/bin/bash
# casket-mounts.sh must refuse to reconcile when the registry can't be read.
# Otherwise only config/static-mounts.tsv would make it into the desired
# state, and every registry-managed /srv/sources-* mount would be unmounted.
# Dry-run only; losetup/mountpoint are stubbed, so this runs without root.
#
# Run: bash tests/test_casket_mounts_registry.sh   (exit 0 = pass)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MOUNTS="$HERE/../scripts/casket-mounts.sh"
REGISTRY_PY="$HERE/../scripts/registry.py"

fail=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/state" "$TMP/config" "$TMP/bin"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/mountpoint"
# losetup -nO BACK-FILE <dev>: every loop device is backed by the old casket
printf '#!/bin/sh\necho %s\n' "$TMP/old.sqfs.xz" > "$TMP/bin/losetup"
chmod +x "$TMP/bin/mountpoint" "$TMP/bin/losetup"
# No casket mounts unless a test writes some.
: > "$TMP/proc-mounts"
echo x > "$TMP/rhel.sqfs.xz"
printf '%s\t%s\n' "$TMP/rhel.sqfs.xz" /srv/sources-rhel9 > "$TMP/config/static-mounts.tsv"

mounts() {
    OUT=$(PATH="$TMP/bin:$PATH" CASKET_WORK="$TMP" CONFIG_DIR="$TMP/config" REGISTRY_PY="$REGISTRY_PY" \
        CASKET_PROC_MOUNTS="$TMP/proc-mounts" \
        bash "$MOUNTS" 2>&1)
    RC=$?
}

echo "# casket-mounts.sh registry read failure"
echo '{"artifacts": [' > "$TMP/state/registry.json"
mounts
{ (( RC != 0 )) && grep -qF "cannot read the registry" <<<"$OUT" && ! grep -q "UMOUNT\|MOUNT\|SKIP" <<<"$OUT"; } \
    && pass "corrupt registry.json aborts before any mount action" \
    || { bad "corrupt registry.json aborts before any mount action"; echo "$OUT" | sed 's/^/       /'; }

cat > "$TMP/state/registry.json" <<JSON
{"artifacts":[
  {"entry_id":1,"id":"b-4.20","phase":"b","unit":"4.20","status":"live","built_at":"2026-09-01T00:00:00Z","artifact_path":"$TMP/b420.sqfs.xz","mount_path":"/srv/sources-ocp4.20-operators","fingerprint":"f1"}
]}
JSON
mounts
{ grep -qF "/srv/sources-ocp4.20-operators" <<<"$OUT" && grep -qF "/srv/sources-rhel9" <<<"$OUT" \
  && ! grep -qF "cannot read the registry" <<<"$OUT"; } \
    && pass "readable registry: live and static entries are both desired" \
    || { bad "readable registry: live and static entries are both desired"; echo "$OUT" | sed 's/^/       /'; }

echo '{"artifacts": []}' > "$TMP/state/registry.json"
mounts
{ grep -qF "/srv/sources-rhel9" <<<"$OUT" && ! grep -qF "cannot read the registry" <<<"$OUT"; } \
    && pass "empty but valid registry still reconciles the static mounts" \
    || { bad "empty but valid registry still reconciles the static mounts"; echo "$OUT" | sed 's/^/       /'; }

# A registry-managed casket is mounted, but the registry is missing.
echo "/dev/loop7 /srv/sources-ocp4.20-operators squashfs ro 0 0" > "$TMP/proc-mounts"
rm -f "$TMP/state/registry.json"
mounts
{ (( RC == 0 )) && grep -qF "does not exist; mounting static entries only and unmounting nothing" <<<"$OUT" \
  && grep -qF "/srv/sources-rhel9" <<<"$OUT"; } \
    && pass "missing registry: static mounts still reconciled" \
    || { bad "missing registry: static mounts still reconciled"; echo "$OUT" | sed 's/^/       /'; }
{ grep -qF "KEEP  /srv/sources-ocp4.20-operators" <<<"$OUT" && ! grep -qF "+ umount" <<<"$OUT"; } \
    && pass "missing registry: an existing mount is kept, no umount planned" \
    || { bad "missing registry: an existing mount is kept, no umount planned"; echo "$OUT" | sed 's/^/       /'; }

# Control: with a valid registry that no longer wants it, the same mount IS
# unmounted -- so the KEEP above is the guard's doing, not the fixture's.
echo '{"artifacts": []}' > "$TMP/state/registry.json"
mounts
grep -qF "+ umount /srv/sources-ocp4.20-operators" <<<"$OUT" \
    && pass "control: valid registry unmounts a no-longer-desired mount" \
    || { bad "control: valid registry unmounts a no-longer-desired mount"; echo "$OUT" | sed 's/^/       /'; }

if (( fail )); then
    printf '\n%d test(s) failed\n' "$fail"; exit 1
fi
echo "all tests passed"
