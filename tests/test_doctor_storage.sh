#!/bin/bash
# Tests for casket-doctor.sh's storage-tier checks (issue #22): leftover
# stages / phase-a work dirs and CASKET_*_STORE on the work filesystem.
#
# Run: bash tests/test_doctor_storage.sh   (exit 0 = pass)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOCTOR="$HERE/../scripts/casket-doctor.sh"

fail=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
check() { if eval "$2"; then pass "$1"; else bad "$1"; fi; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
W="$T/work"
mkdir -p "$W/ocp4.20.22/10-git" "$W/ocp4.20.30/10-git" "$W/ocp4.20.19/10-git" "$W/ocp4.20.24/40-manifest" "$W/ocp4.20.40/40-manifest" \
         "$W/ocp4.22.3/10-git" "$W/ocp4.21.5/50-out/stage" \
         "$W/phase-b/4.20/50-out" "$W/phase-b/4.20/20-git" \
         "$W/phase-b-operand/cnv/4.20/50-out" "$W/phase-b-operand/_layered/4.20/stage" \
         "$W/phase-a-rpm/50-out" "$W/state" "$W/config"

# ---- functions (sourced without running the checks) -------------------------
CASKET_WORK="$W" CASKET_DOCTOR_LIB_ONLY=1 source "$DOCTOR"
set +e +o pipefail
# The doctor defines its own ok/warn/bad (bad sets FAIL, not fail): put the
# test's helpers back, or a failed check would print FAIL and still exit 0.
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }

stages="$(leftover_stages "$W" | sort)"
check "leftover_stages: ocp<VER>/50-out"            'grep -qx "$W/ocp4.21.5/50-out" <<<"$stages"'
check "leftover_stages: phase-b/<minor>/50-out"     'grep -qx "$W/phase-b/4.20/50-out" <<<"$stages"'
check "leftover_stages: b-operand/<pkg>/<minor>/50-out" 'grep -qx "$W/phase-b-operand/cnv/4.20/50-out" <<<"$stages"'
check "leftover_stages: _layered/<minor> farm"      'grep -qx "$W/phase-b-operand/_layered/4.20" <<<"$stages"'
check "leftover_stages: phase-a-rpm/50-out"         'grep -qx "$W/phase-a-rpm/50-out" <<<"$stages"'
check "leftover_stages: tarball dirs not flagged"   '! grep -q "git" <<<"$stages"'
check "leftover_stages: stage/ inside 50-out pruned" '! grep -q "50-out/" <<<"$stages"'

REG='[{"phase":"a","fingerprint":"4.20.22","status":"live"},
      {"phase":"a","fingerprint":"4.20.30","status":"retired"},
      {"phase":"a","fingerprint":"4.21.5","status":"staged"},
      {"phase":"a","fingerprint":"4.20.40","status":"staged"}]'
wd="$(leftover_phase_a_workdirs "$W" "$REG" | sort)"
check "phase_a_workdirs: live patch flagged"       'grep -qx "$W/ocp4.20.22" <<<"$wd"'
check "phase_a_workdirs: staged patch flagged"     'grep -qx "$W/ocp4.21.5" <<<"$wd"'
check "phase_a_workdirs: retired-only patch not flagged" '! grep -q "ocp4.20.30" <<<"$wd"'
check "phase_a_workdirs: patch below live (absorbed) flagged" 'grep -qx "$W/ocp4.20.19" <<<"$wd"'
check "phase_a_workdirs: patch above live (pending fetch) not flagged" '! grep -q "ocp4.20.24" <<<"$wd"'
check "phase_a_workdirs: minor with nothing live not flagged" '! grep -q "ocp4.22.3" <<<"$wd"'
check "phase_a_workdirs: below a staged build but above live not flagged" '! grep -q "ocp4.20.30" <<<"$wd"'
check "phase_a_workdirs: staged fingerprint itself flagged" 'grep -qx "$W/ocp4.20.40" <<<"$wd"'
check "phase_a_workdirs: empty registry -> nothing" '[[ -z "$(leftover_phase_a_workdirs "$W" "")" ]]'

check "fs_mount_of: existing path"   '[[ -n "$(fs_mount_of "$W")" ]]'
check "fs_mount_of: missing path resolves via ancestor" \
    '[[ "$(fs_mount_of "$W/no/such/dir")" == "$(fs_mount_of "$W")" ]]'

# ---- a full --build run reports them ----------------------------------------
# Most build checks fail on a test host (no oc, no authfile); only the storage
# lines matter here. The registry is stubbed so no real state is read.
cat > "$T/registry.py" <<EOF
import sys
print('''$REG''')
EOF
printf '' > "$T/build.env"
echo '[]' > "$W/state/registry.json"   # registry must be readable for the workdir check
out="$(CASKET_WORK="$W" REGISTRY_PY="$T/registry.py" CASKET_BUILD_ENV="$T/build.env" \
       CASKET_DEP_STORE="$W/dep-store" CASKET_GIT_STORE= CASKET_SRPM_DIR="$W/none" \
       CASKET_OPERAND_CACHE="$W/operand-cache" \
       bash "$DOCTOR" --build 2>/dev/null)"
if grep -q "leftover check skipped: a build is running" <<<"$out"; then
    echo "  skip leftover assertions (a real build is running on this host)"
else
    check "doctor: leftover stage reported"   'grep -q "WARN  leftover stage: $W/phase-b/4.20/50-out" <<<"$out"'
    check "doctor: leftover workdir reported" 'grep -q "WARN  leftover workdir: $W/ocp4.20.22" <<<"$out"'
fi
check "doctor: store on work fs warned" \
    'grep -q "WARN  CASKET_DEP_STORE=$W/dep-store is on the same filesystem as CASKET_WORK" <<<"$out"'
check "doctor: unset CASKET_GIT_STORE warned" 'grep -q "WARN  CASKET_GIT_STORE unset" <<<"$out"'
check "doctor: operand cache on work fs is ok (hardlinked)" \
    'grep -q "OK    CASKET_OPERAND_CACHE=$W/operand-cache on .* (hardlinked into stages)" <<<"$out"'
check "doctor: absent SRPM dir not checked"   '! grep -q "CASKET_SRPM_DIR" <<<"$out"'

echo
if (( fail )); then echo "FAILED: $fail"; exit 1; fi
echo "all passed"
