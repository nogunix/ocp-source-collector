#!/bin/bash
# Per-minor Phase A casket assembly (issue #40). Source after lib.sh.
#
# A per-minor casket holds every collected z-stream patch of one OCP minor:
#
#   git/<name>-<sha>/       pool: union of every patch's trees (no INDEX.tsv)
#   deps/<eco>/<pkg>/       pool: union of every patch's dependency sources
#   by-ocp/<patch>/         one view per patch, shaped like a per-patch casket root:
#     git/INDEX.tsv           that patch's index, unchanged
#     git/<dir>             -> ../../../git/<dir>
#     by-component/<name>   -> ../git/<dir>   (copied as-is from the patch)
#     by-repo/<repo>        -> ../git/<dir>
#     deps                  -> ../../deps
#     meta/                   that patch's meta/, unchanged
#   meta/PATCHES.tsv        patch | added_at | source
#   meta/README.txt
#
# A view is laid out exactly like the root of a per-patch casket, so readers
# that walk <unit>/git/INDEX.tsv, <unit>/by-component/ and <unit>/meta/ work on
# by-ocp/<patch>/ unchanged. The pool root deliberately carries no
# git/INDEX.tsv: a reader that took the minor root for a single unit would
# otherwise list every tree in the pool as belonging to one release.
#
# The pool is not copied. git/, deps/ and by-ocp/ are each a fuse-overlayfs
# mount over the inputs (the live minor casket and the per-patch units), and
# mksquashfs reads the merged view, so no unprivileged build ever extracts the
# old archive. Overlay order: inputs added later win per file; within the
# added units the newest patch wins; the base casket is lowest. A tree dir
# that sits in several inputs is the same (repo, commit) -- the name carries
# the short sha -- so the union of its files only fills in what one input
# lacked (a submodule dir one build could fill and another could not).
#
# CASKET_MINOR_ASSEMBLE=copy assembles with cp -a instead (same precedence),
# for tests and hosts without fuse-overlayfs. It extracts everything, so it is
# not meant for production-sized minors.

# minor_patch_ok <minor> <patch> -- the patch is a z-stream of the minor.
minor_patch_ok() {
    [[ "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "${2%.*}" == "$1" ]]
}

# minor_check_unit <dir> -- dies unless <dir> is a per-patch casket root.
minor_check_unit() {
    local d="$1"
    [[ -s "$d/meta/MANIFEST.json" ]] || die "not a Phase A unit (no meta/MANIFEST.json): $d"
    [[ -f "$d/git/INDEX.tsv" ]]      || die "not a Phase A unit (no git/INDEX.tsv): $d"
}

# minor_make_view <unit_dir> <view_dir> -- the by-ocp/<patch>/ view of one
# per-patch casket root. Only symlinks and the small meta/ files are written.
minor_make_view() {
    local unit="$1" view="$2" d name
    minor_check_unit "$unit"
    rm -rf "$view"
    mkdir -p "$view/git"
    cp -p "$unit/git/INDEX.tsv" "$view/git/INDEX.tsv"
    for d in "$unit"/git/*/; do
        [[ -d "$d" ]] || continue
        name="$(basename "$d")"
        ln -s "../../../git/$name" "$view/git/$name"
    done
    for d in by-component by-repo meta; do
        [[ -d "$unit/$d" ]] && cp -a "$unit/$d" "$view/$d"
    done
    [[ -d "$unit/deps" ]] && ln -s ../../deps "$view/deps"
    return 0
}

# minor_patches_tsv <base_tsv|""> <added_rows_file> -- merged PATCHES.tsv on
# stdout. An added patch replaces a base row of the same patch. Rows are
# version-sorted.
minor_patches_tsv() {
    local base="$1" added="$2"
    printf '#patch\tadded_at\tsource\n'
    {
        cat "$added"
        if [[ -n "$base" && -f "$base" ]]; then
            awk -F'\t' 'NR==FNR {seen[$1]=1; next} /^#/ || NF==0 {next} !($1 in seen)' \
                "$added" "$base"
        fi
    } | sort -t$'\t' -k1,1V
}

# minor_unmount <dir> -- fusermount3 where present, else fusermount.
minor_unmount() {
    if command -v fusermount3 >/dev/null 2>&1; then
        fusermount3 -u "$1" 2>/dev/null || fusermount3 -uz "$1"
    else
        fusermount -u "$1" 2>/dev/null || fusermount -uz "$1"
    fi
}

# minor_assemble_one <target> <scratch> <lower>... -- make <target> the union
# of the lowers. Lowers are given highest-priority first (overlayfs order).
# Missing lowers are skipped; with none left <target> is an empty dir.
MINOR_MOUNTS=()
minor_assemble_one() {
    local target="$1" scratch="$2"
    shift 2
    local l lowers=()
    for l in "$@"; do [[ -d "$l" ]] && lowers+=("$l"); done
    mkdir -p "$target"
    (( ${#lowers[@]} )) || return 0
    if [[ "${CASKET_MINOR_ASSEMBLE:-fuse}" == "copy" ]]; then
        local i
        for (( i=${#lowers[@]}-1; i>=0; i-- )); do
            cp -a "${lowers[$i]}/." "$target/"
        done
        return 0
    fi
    # fuse-overlayfs takes ':' as the lowerdir separator.
    for l in "${lowers[@]}"; do
        [[ "$l" != *:* && "$l" != *,* ]] || die "path unusable as an overlay lowerdir: $l"
    done
    mkdir -p "$scratch/upper" "$scratch/work"
    local joined
    joined="$(IFS=:; printf '%s' "${lowers[*]}")"
    fuse-overlayfs -o "lowerdir=$joined,upperdir=$scratch/upper,workdir=$scratch/work" "$target" \
        || die "fuse-overlayfs failed on $target"
    MINOR_MOUNTS+=("$target")
}

minor_cleanup() {
    local m
    for m in "${MINOR_MOUNTS[@]}"; do
        mountpoint -q "$m" 2>/dev/null && minor_unmount "$m"
    done
    MINOR_MOUNTS=()
}

# minor_build_inputs <minor> <new_patch> <per_minor_mount> <live_entries_json>
# What casket-build.sh merges for phase a, from the unit's LIVE registry
# entries (registry.py list --status live --json):
#   base<TAB><dir>             the live per-minor casket, if there is one
#   add<TAB><patch><TAB><dir>  each live per-patch casket of the minor (the
#                              legacy layout) not already in the base
# The new patch itself is not listed (the caller adds its fresh stage, which
# wins over any older copy). So a minor's first per-minor build absorbs every
# live per-patch casket and the swap that follows retires them -- nothing that
# is live today is dropped. For the same reason a live casket that is not
# actually readable (not mounted) is an error, never skipped.
minor_build_inputs() {
    local minor="$1" new="$2" per_minor="$3" live="$4" mp fp base="" legacy=()
    # Unit-separator, not tab: read collapses leading IFS whitespace, so an
    # empty mount_path would shift the fingerprint into its place.
    while IFS=$'\x1f' read -r mp fp; do
        [[ -n "$mp$fp" ]] || continue
        [[ -n "$mp" ]] || die "live phase-a entry '$fp' has no mount_path; cannot read it, and building without it would drop it"
        if [[ "$mp" == "$per_minor" ]]; then
            [[ -d "$mp/by-ocp" ]] \
                || die "live per-minor casket $mp is not readable (no by-ocp/ -- not mounted?); building without it would drop its patches"
            base="$mp"
        else
            minor_patch_ok "$minor" "$fp" \
                || die "live phase-a entry at $mp has fingerprint '$fp', not a $minor.z patch"
            [[ -s "$mp/meta/MANIFEST.json" && -f "$mp/git/INDEX.tsv" ]] \
                || die "live per-patch casket $fp is not readable at $mp (not mounted?); building without it would drop it"
            legacy+=("$fp"$'\t'"$mp")
        fi
    done < <(jq -r '.[] | [.mount_path // "", .fingerprint // ""] | join("\u001f")' <<<"$live")
    [[ -n "$base" ]] && printf 'base\t%s\n' "$base"
    local row
    for row in "${legacy[@]}"; do
        fp="${row%%$'\t'*}"; mp="${row#*$'\t'}"
        [[ "$fp" == "$new" ]] && continue
        [[ -n "$base" && -d "$base/by-ocp/$fp" ]] && continue
        printf 'add\t%s\t%s\n' "$fp" "$mp"
    done
    return 0
}

# minor_ver_gt <a> <b> -- X.Y.Z patch <a> is newer than <b> (numeric compare,
# so 4.20.10 > 4.20.9). An empty <b> is older than anything.
minor_ver_gt() {
    local a="$1" b="$2" i
    [[ -n "$b" ]] || return 0
    local -a x y
    IFS=. read -ra x <<<"$a"
    IFS=. read -ra y <<<"$b"
    for i in 0 1 2; do
        (( 10#${x[i]:-0} > 10#${y[i]:-0} )) && return 0
        (( 10#${x[i]:-0} < 10#${y[i]:-0} )) && return 1
    done
    return 1
}

# minor_live_newest <minor> <live_entries_json> -- the newest <minor>.z patch
# the unit's LIVE registry entries carry, or nothing when none is live. A
# per-minor casket's fingerprint is its newest patch (casket-build.sh
# registers it so), a legacy per-patch casket's is its own patch, so the max
# over the fingerprints is the newest patch anything live already holds.
minor_live_newest() {
    local minor="$1" live="$2" fp newest=""
    while IFS= read -r fp; do
        minor_patch_ok "$minor" "$fp" || continue
        minor_ver_gt "$fp" "$newest" && newest="$fp"
    done < <(jq -r '.[] | .fingerprint // empty' <<<"$live")
    [[ -n "$newest" ]] && printf '%s\n' "$newest"
    return 0
}

# minor_pending_patches <minor> <after> <before> -- the <minor>.z patches the
# weekly z-stream fetch (casket-fetch-zstreams.sh, #46) has already collected
# under $CASKET_WORK -- ocp<patch>/40-manifest/MANIFEST.json exists -- and
# that sit strictly between <after> (the newest live patch) and <before> (the
# patch being built), oldest first. An empty <after> yields nothing: with no
# live casket there is no baseline, and the fetch job skips such minors too.
# Patches at or below <after> are never listed, so an ocp<patch>/ left over
# from a retired per-patch build is not resurrected into the casket.
minor_pending_patches() {
    local minor="$1" after="$2" before="$3" m p
    [[ -n "$after" ]] || return 0
    for m in "$CASKET_WORK"/ocp"$minor".*/40-manifest/MANIFEST.json; do
        [[ -s "$m" ]] || continue
        p="${m%/40-manifest/MANIFEST.json}"; p="${p##*/ocp}"
        minor_patch_ok "$minor" "$p" || continue
        minor_ver_gt "$p" "$after" || continue
        minor_ver_gt "$before" "$p" || continue
        printf '%s\n' "$p"
    done | sort -t. -k1,1n -k2,2n -k3,3n
}

# minor_absorb_patches <minor> <after> <before> <channel_patches> -- every
# <minor>.z patch a phase-a build must package besides <before> (the patch it
# builds): the union of the channel's patches (<channel_patches>, one per
# line, from fetch_patches) and the ones already collected under $CASKET_WORK
# (minor_pending_patches), strictly between <after> (the newest live patch)
# and <before>, oldest first, each once. The channel half is what keeps a
# patch the weekly fetch missed (failed, or published after its last run)
# from being skipped for good once the fingerprint moves past it; the
# collected half keeps a patch that was pulled from the graph after it was
# fetched. An empty <after> yields nothing (no baseline, see above).
minor_absorb_patches() {
    local minor="$1" after="$2" before="$3" channel="$4" p
    [[ -n "$after" ]] || return 0
    {
        while IFS= read -r p; do
            minor_patch_ok "$minor" "$p" || continue
            minor_ver_gt "$p" "$after" || continue
            minor_ver_gt "$before" "$p" || continue
            printf '%s\n' "$p"
        done <<<"$channel"
        minor_pending_patches "$minor" "$after" "$before"
    } | sort -u -t. -k1,1n -k2,2n -k3,3n
}
