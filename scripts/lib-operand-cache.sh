#!/bin/bash
# Per-product b-operand stage cache, keyed by the product's head bundle digest.
#
# Why: the redhat-operator-index digest rotates every few days, and any
# rotation made casket-build.sh rebuild the WHOLE minor -- ~190 products of
# label lookups, tarball extraction, submodule expansion and dependency
# collection (3-9 h) -- although typically only a handful of packages moved
# their head bundle. A product's 50-out/stage is a function of its head bundle
# (the CSV's relatedImages are fixed by the bundle digest) plus the pipeline
# code that turns it into a tree, so it can be reused verbatim when neither
# changed (issue #19).
#
# Layout (CASKET_OPERAND_CACHE, unset = cache off = previous behaviour):
#   <cache>/<pkg>/<key>/ENTRY.tsv   completion marker + the key's inputs;
#                                   written LAST, inside the tmp dir
#   <cache>/<pkg>/<key>/stage/      copy (hardlinks when on the same fs) of
#                                   phase-b-operand/<pkg>/<minor>/50-out/stage
#   <cache>/<pkg>/<key>/.last-used  touched on every store/hit; prune reads it
#   <cache>/<pkg>/.tmp-*            in-flight stores; never read, pruned
#
# A store is assembled in .tmp-* and renamed into place only after ENTRY.tsv is
# written, so an interrupted build can never leave a half entry that a later
# build would mistake for a complete one. A <key>/ dir without ENTRY.tsv (or
# whose ENTRY.tsv does not echo the key) is treated as a miss and replaced.
#
# What the key covers -- anything that changes the stage's bytes:
#   - OPERAND_CACHE_SCHEMA: bump on a stage-logic change the code hash misses
#   - package name, OCP minor, arch, head bundle image (must be digest-pinned:
#     a tag can move under the same name, so tag-only heads are never cached).
#     The minor is in because the stage names it (meta/MANIFEST.json ocp_minor,
#     README.txt): the same head bundle shipping in two minors' catalogs must
#     not restore a stage that claims the other minor.
#   - sha256 of the stage-producing scripts (fetch-source, resolver, osc
#     extras, package, lib-resolve, the submodule/dep/index collectors) and of
#     stage_enrich's body, so editing any of them invalidates every entry
#   - CASKET_COLLECT_SUBMODULES / CASKET_COLLECT_DEPS, and whether a GitHub
#     token was available (without one submodule pins degrade to branch heads;
#     such a stage must not be reused by a build that has a token)
#
# NOT covered, on purpose: upstream state that can change for a fixed bundle
# (a commit that 404'd last week may be public now; a dep newly mirrored). A
# hit reuses last build's answer. CASKET_OPERAND_CACHE_REFRESH=1 (casket-build.sh
# --refresh-operand-cache) skips lookups for one build and re-stores every
# product, which is the way to pick such changes up.
#
# The restored stage's meta/MANIFEST.json and README.txt keep the timestamps
# of the build that produced them; that is the build the tree came from.

# Bump when the stage changes shape in a way the code hash below cannot see
# (e.g. a new env knob that alters output).
OPERAND_CACHE_SCHEMA=1

# Files whose content determines a product stage. Relative to SCRIPT_DIR.
OPERAND_CACHE_CODE_FILES=(
    phase-b-operand-fetch-source.sh
    phase-b-operand-resolve-labels.py
    ocp-build-data.py
    phase-b-operand-osc-extras.sh
    phase-b-operand-package.sh
    lib-resolve.sh
    collect-submodules.py
    submodulelib.py
    collect-deps.py
    fetchlib.py
    deplib.py
    sbomlib.py
    build-source-index.py
)

_opc_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | awk '{print $1}'
    else
        shasum -a 256 | awk '{print $1}'
    fi
}

operand_cache_enabled() {
    [[ -n "${CASKET_OPERAND_CACHE:-}" ]]
}

# operand_cache_code_hash — one hash over the stage-producing code. Memoized:
# casket-build.sh asks once per product.
_OPC_CODE_HASH=""
operand_cache_code_hash() {
    if [[ -z "$_OPC_CODE_HASH" ]]; then
        # The concatenated sources go in a LOCAL, never in _OPC_CODE_HASH: a
        # caller that sets `_OPC_CODE_HASH= operand_cache_key ...` exports it,
        # and once the code files passed 128K (#31/#32) every child process of
        # the hash pipeline died with E2BIG on Linux (MAX_ARG_STRLEN).
        local dir="${OPERAND_CACHE_SCRIPT_DIR:-$SCRIPT_DIR}" f content
        content=$(
            for f in "${OPERAND_CACHE_CODE_FILES[@]}"; do
                printf '== %s\n' "$f"
                cat "$dir/$f" 2>/dev/null || printf 'MISSING\n'
            done
            printf '== stage_enrich\n'
            declare -f stage_enrich 2>/dev/null || printf 'MISSING\n'
        ) || true
        _OPC_CODE_HASH=$(printf '%s' "$content" | _opc_sha256)
    fi
    printf '%s\n' "$_OPC_CODE_HASH"
}

# operand_cache_inputs <pkg> <head_image> <arch> <minor> — the key material,
# one key=value per line. Fails (no output) when the head image is not pinned
# by digest or the minor is missing.
operand_cache_inputs() {
    local pkg="$1" head="$2" arch="$3" minor="${4:-}" auth=0
    [[ "$head" == *@sha256:* && -n "$minor" ]] || return 1
    [[ -n "${GITHUB_TOKEN:-}${GH_TOKEN:-}" ]] && auth=1
    printf 'schema=%s\n'     "$OPERAND_CACHE_SCHEMA"
    printf 'package=%s\n'    "$pkg"
    printf 'minor=%s\n'      "$minor"
    printf 'arch=%s\n'       "$arch"
    printf 'head_image=%s\n' "$head"
    printf 'code=%s\n'       "$(operand_cache_code_hash)"
    printf 'submodules=%s\n' "${CASKET_COLLECT_SUBMODULES:-1}"
    printf 'deps=%s\n'       "${CASKET_COLLECT_DEPS:-1}"
    printf 'github_auth=%s\n' "$auth"
}

# operand_cache_key <pkg> <head_image> <arch> <minor> — 32-hex entry name.
operand_cache_key() {
    local inputs
    inputs=$(operand_cache_inputs "$@") || return 1
    printf '%s' "$inputs" | _opc_sha256 | cut -c1-32
}

# operand_cache_head_image <pkg> <minor> — what discover recorded as the head.
operand_cache_head_image() {
    cat "${CASKET_WORK}/phase-b-operand/$1/$2/00-discover/bundle.image" 2>/dev/null
}

# _opc_clone <src> <dst> — hardlink copy, falling back to a real copy across
# filesystems. <dst> must not exist.
_opc_clone() {
    cp -al "$1" "$2" 2>/dev/null && return 0
    rm -rf "$2"
    cp -a "$1" "$2"
}

_opc_entry_ok() {
    local entry="$1" key="$2"
    [[ -d "$entry/stage" && -f "$entry/ENTRY.tsv" ]] \
        && grep -qx "key=$key" "$entry/ENTRY.tsv"
}

# operand_cache_restore <pkg> <minor> <arch> — on a hit, replace the product's
# 50-out/stage with the cached one and return 0. Return 1 on a miss, when the
# cache is off, when refresh is requested, or on any restore error (the caller
# then builds normally).
operand_cache_restore() {
    local pkg="$1" minor="$2" arch="$3" head key entry stage tmp
    operand_cache_enabled || return 1
    head=$(operand_cache_head_image "$pkg" "$minor") || head=""
    if ! key=$(operand_cache_key "$pkg" "$head" "$arch" "$minor"); then
        log "operand-cache: $pkg: head image not digest-pinned ('${head:-none}'), not cacheable"
        return 1
    fi
    if [[ "${CASKET_OPERAND_CACHE_REFRESH:-0}" == 1 ]]; then
        log "operand-cache: $pkg: refresh requested, skipping lookup ($key)"
        return 1
    fi
    entry="$CASKET_OPERAND_CACHE/$pkg/$key"
    if ! _opc_entry_ok "$entry" "$key"; then
        [[ -e "$entry" ]] && log "operand-cache: $pkg: incomplete entry $key ignored"
        log "operand-cache: MISS $pkg ($key)"
        return 1
    fi
    stage="${CASKET_WORK}/phase-b-operand/$pkg/$minor/50-out/stage"
    tmp="${stage}.cache-restore.$$"
    rm -rf "$tmp"
    mkdir -p "$(dirname "$stage")"
    if ! _opc_clone "$entry/stage" "$tmp"; then
        rm -rf "$tmp"
        log "operand-cache: $pkg: restore from $key failed, rebuilding"
        return 1
    fi
    rm -rf "$stage"
    mv "$tmp" "$stage"
    touch "$entry/.last-used"
    log "operand-cache: HIT  $pkg ($key) -> reused stage, skipped fetch/stage/submodules/deps"
    return 0
}

# operand_cache_store <pkg> <minor> <arch> — save the freshly built stage.
# Never fatal: returns 1 (and logs) on any problem, leaving no partial entry.
operand_cache_store() {
    local pkg="$1" minor="$2" arch="$3" head key inputs stage dir tmp old
    operand_cache_enabled || return 0
    head=$(operand_cache_head_image "$pkg" "$minor") || head=""
    inputs=$(operand_cache_inputs "$pkg" "$head" "$arch" "$minor") || return 0
    key=$(printf '%s' "$inputs" | _opc_sha256 | cut -c1-32)
    stage="${CASKET_WORK}/phase-b-operand/$pkg/$minor/50-out/stage"
    [[ -d "$stage/git" ]] || { log "operand-cache: $pkg: no stage to store"; return 1; }
    if [[ -e "$(dirname "$stage")/.enrich-failed" ]]; then
        log "operand-cache: $pkg: skipping store (enrich collector failed)"
        return 1
    fi
    dir="$CASKET_OPERAND_CACHE/$pkg"
    mkdir -p "$dir" || return 1
    tmp=$(mktemp -d "$dir/.tmp-$key.XXXXXX") || return 1
    if ! _opc_clone "$stage" "$tmp/stage"; then
        rm -rf "$tmp"; log "operand-cache: $pkg: store failed"; return 1
    fi
    {
        printf 'key=%s\n' "$key"
        printf '%s\n' "$inputs"
        printf 'stored_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } > "$tmp/ENTRY.tsv" || { rm -rf "$tmp"; return 1; }
    touch "$tmp/.last-used"
    # Move any previous entry of the same key aside first: rename(2) will not
    # replace a non-empty directory.
    if [[ -e "$dir/$key" ]]; then
        old="$dir/.tmp-old-$key.$$"
        mv "$dir/$key" "$old" || { rm -rf "$tmp"; return 1; }
        rm -rf "$old"
    fi
    if ! mv "$tmp" "$dir/$key"; then
        rm -rf "$tmp"; log "operand-cache: $pkg: store rename failed"; return 1
    fi
    log "operand-cache: stored $pkg ($key)"
}

# operand_cache_prune — drop entries unused for CASKET_OPERAND_CACHE_MAX_AGE_DAYS
# (default 45: covers a 3-week auto-update cycle twice over) and in-flight dirs
# older than a day (a store that was killed).
operand_cache_prune() {
    operand_cache_enabled || return 0
    [[ -d "$CASKET_OPERAND_CACHE" ]] || return 0
    local days="${CASKET_OPERAND_CACHE_MAX_AGE_DAYS:-45}" d n=0
    while IFS= read -r -d '' d; do
        rm -rf "$d"; n=$((n+1))
    done < <(find "$CASKET_OPERAND_CACHE" -mindepth 2 -maxdepth 2 -type d -name '.tmp-*' -mmin +1440 -print0)
    while IFS= read -r -d '' d; do
        [[ "$(basename "$d")" == .* ]] && continue
        if [[ -z "$(find "$d/.last-used" -mtime "-$days" 2>/dev/null)" ]]; then
            rm -rf "$d"; n=$((n+1))
        fi
    done < <(find "$CASKET_OPERAND_CACHE" -mindepth 2 -maxdepth 2 -type d -print0)
    log "operand-cache: pruned $n entr$( ((n == 1)) && echo y || echo ies)"
}
