#!/bin/bash
# Plan-manifest + registry-lock helpers for the mutating operational drivers
# (casket-swap.sh, casket-cleanup.sh). Source after lib.sh.
#
# Why plan manifests (2026-12, #23): the drivers used to guard the gap between
# a reviewed dry-run and the later --apply with per-script pins (--entry-id,
# --entry-ids, --approval-token) that each captured only part of the intended
# transition, and a bare --apply ran with no pin at all. Now a dry-run can
# write the complete reviewed transition to a file (--plan-out), and
# --apply-plan re-derives every precondition under the registry lock and
# refuses to touch anything unless it still matches the file exactly.
#
# Plan file format: one JSON object, keys sorted.
#   kind        "casket-swap" | "casket-cleanup"
#   version     PLAN_VERSION
#   created_at  ISO-8601 UTC (informational, excluded from the comparison)
#   plan_id     sha256 (16 hex) over the canonical body without created_at /
#               plan_id -- a hand-edited plan no longer matches its own id.
#   ...         kind-specific body (see the driver).

PLAN_VERSION=1
: "${REGISTRY_JSON:=$CASKET_WORK/state/registry.json}"

# registry_lock_acquire — take the exclusive registry lock (the same
# <registry>.lock registry.py flocks internally) on fd 9 and export
# CASKET_REGISTRY_LOCK_FD so the registry.py calls made while it is held reuse
# it instead of blocking on their own parent. Held until the script exits.
registry_lock_acquire() {
    local lock="$REGISTRY_JSON.lock" timeout="${CASKET_REGISTRY_LOCK_TIMEOUT:-600}" created=0
    mkdir -p "$(dirname "$lock")"
    [[ -e "$lock" ]] || created=1
    # flock works on a read-only fd: fall back when the file isn't writable.
    { exec 9>>"$lock"; } 2>/dev/null || exec 9<"$lock" || die "cannot open $lock"
    if (( created )) && [[ $EUID -eq 0 ]]; then
        # Keep it usable by the unprivileged build/auto-update runs.
        chown --reference="$(dirname "$lock")" "$lock" 2>/dev/null || true
    fi
    flock -w "$timeout" 9 || die "timed out after ${timeout}s waiting for $lock"
    export CASKET_REGISTRY_LOCK_FD=9
}

# artifact_stat PATH — {"size":N,"mtime":N} for an existing file, else null.
# Pins the exact bytes a plan reviewed: a rebuild that reuses the same path
# changes at least the mtime.
artifact_stat() {
    if [[ -e "$1" ]]; then
        stat -L -c '{"size":%s,"mtime":%Y}' -- "$1"
    else
        echo null
    fi
}

# plan_body JSON — canonical (sorted, compact) body without created_at/plan_id.
plan_body() {
    jq -S -c 'del(.created_at, .plan_id)' <<<"$1"
}

plan_id_of() {
    plan_body "$1" | sha256sum | cut -c1-16
}

# plan_write FILE JSON — stamp plan_id + created_at and write FILE atomically.
plan_write() {
    local file="$1" body="$2" id tmp
    id=$(plan_id_of "$body")
    tmp=$(mktemp "$(dirname -- "$file")/.plan.XXXXXX") || die "cannot create temp file next to $file"
    if ! jq -S --arg id "$id" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            '. + {plan_id: $id, created_at: $ts}' <<<"$body" > "$tmp"; then
        rm -f "$tmp"; die "failed to write plan $file"
    fi
    chmod 0644 "$tmp"
    mv -f "$tmp" "$file"
    echo "$id"
}

# plan_load FILE KIND — print the plan JSON after checking it is readable,
# of the expected kind/version, and that its plan_id still matches its body.
plan_load() {
    local file="$1" kind="$2" json got_kind got_ver want_id got_id
    [[ -r "$file" ]] || die "plan file not readable: $file"
    json=$(jq -S -c . "$file" 2>/dev/null) || die "plan file is not valid JSON: $file"
    got_kind=$(jq -r '.kind // empty' <<<"$json")
    got_ver=$(jq -r '.version // empty' <<<"$json")
    [[ "$got_kind" == "$kind" ]] || die "plan $file is kind '${got_kind:-?}', expected '$kind'"
    [[ "$got_ver" == "$PLAN_VERSION" ]] || die "plan $file is version '${got_ver:-?}', this script reads version $PLAN_VERSION"
    want_id=$(jq -r '.plan_id // empty' <<<"$json")
    got_id=$(plan_id_of "$json")
    [[ -n "$want_id" && "$want_id" == "$got_id" ]] \
        || die "plan $file was modified after it was written (plan_id ${want_id:-<none>} != body hash $got_id); re-run the dry-run with --plan-out"
    printf '%s\n' "$json"
}

# plan_require_match PLANNED_JSON CURRENT_JSON WHAT — die with a diff unless the
# two bodies are identical.
plan_require_match() {
    local planned current
    planned=$(plan_body "$1" | jq -S .)
    current=$(plan_body "$2" | jq -S .)
    if [[ "$planned" != "$current" ]]; then
        log "state changed since the plan was reviewed ($3):"
        diff <(printf '%s\n' "$planned") <(printf '%s\n' "$current") \
            | sed 's/^</  planned:/; s/^>/  current:/' >&2
        die "refusing to apply a stale plan; re-run the dry-run with --plan-out and re-approve"
    fi
}
