#!/bin/bash
# lib-run.sh — container argument builders for run-opengrok.sh, split out so
# they can be unit-tested without podman/systemctl (run-opengrok.sh recreates
# the live container on load, so it is not sourceable).
#
# Tests: tests/test_opengrok_run.sh

command -v log >/dev/null 2>&1 || log() { printf '[lib-run] %s\n' "$*" >&2; }

# _under <path> <dir> — true when <path> is <dir> or lies beneath it.
_under() {
    local p="${1%/}" d="${2%/}"
    [ "$p" = "$d" ] || [ "${p#"$d"/}" != "$p" ]
}

# build_mount_args <mode> <stage-dir> <gen-root> <sources-parent> <srv-root>
#
# Fill the global array MOUNT_ARGS with the podman -v options that make the
# staging tree resolve inside the container exactly as on the host.
#
# mode=parent (default): ONE bind of <sources-parent> (default /srv) at the
#   same path, `ro,rslave`. Every /srv/sources-* casket and the staging
#   generations under <gen-root> resolve through it, and because the bind is a
#   slave of the host mount, a casket mounted or swapped on the host after the
#   container started shows up inside it -- no recreate, no full resync. The
#   old per-casket binds were `rprivate`: a swapped casket stayed invisible and
#   its loop device busy until the container was recreated (2026-09-27, see
#   docs/operational-pitfalls.md). Needs <sources-parent> to be on a shared
#   mount on the host (`findmnt -o TARGET,PROPAGATION -T /srv` -> shared; the
#   systemd default for /).
#
# mode=per-mount: the previous behaviour, kept for hosts where the parent is
#   not shared (podman refuses rslave there) -- bind only the casket mounts the
#   staged tree references, plus <gen-root>. Snapshot semantics: a later
#   host-side mount needs a container recreate.
#
# Either way <stage-dir> is bound at /opengrok/src. It is a real directory with
# a stable inode (stage-sources.sh never replaces it), whose entries are
# symlinks into <gen-root>.
build_mount_args() {
    local mode="$1" stage="$2" genroot="$3" parent="$4" srv="$5"
    local link target mount_path p
    MOUNT_ARGS=( -v "$stage:/opengrok/src:ro" )
    case "$mode" in
        parent)
            if ! _under "$srv" "$parent"; then
                log "ERROR: SRV_ROOT $srv is not under OPENGROK_SOURCES_PARENT $parent"
                return 1
            fi
            MOUNT_ARGS+=( -v "$parent:$parent:ro,rslave" )
            if ! _under "$genroot" "$parent"; then
                MOUNT_ARGS+=( -v "$genroot:$genroot:ro" )
            fi
            log "source mounts: $parent (ro,rslave — host mount changes propagate)"
            ;;
        per-mount)
            MOUNT_ARGS+=( -v "$genroot:$genroot:ro" )
            local -A seen=()
            # Projects are symlinks into the current generation; the trailing
            # slash makes find start inside the linked dir.
            for p in "$stage"/*; do
                [ -d "$p" ] || continue
                while IFS= read -r link; do
                    target="$(readlink "$link" 2>/dev/null)" || continue
                    # /srv/sources-ocp4.20.27/git/etcd-... -> /srv/sources-ocp4.20.27
                    case "$target" in "${srv%/}"/sources-*) ;; *) continue ;; esac
                    mount_path="${srv%/}/$(printf '%s' "${target#"${srv%/}"/}" | cut -d/ -f1)"
                    [ -d "$mount_path" ] || continue
                    [ "${seen[$mount_path]+_}" ] && continue
                    seen["$mount_path"]=1
                    MOUNT_ARGS+=( -v "$mount_path:$mount_path:ro" )
                done < <(find "$p"/ -maxdepth 2 -type l 2>/dev/null)
            done
            log "${#seen[@]} source mounts bound individually (per-mount mode; recreate after host mount changes)"
            ;;
        *)
            log "ERROR: unknown OPENGROK_MOUNT_MODE '$mode' (parent|per-mount)"
            return 1
            ;;
    esac
}

# build_indexer_opt <srv-root> <gen-root> <token-file> <ignore-opt>
#
# Print the INDEXER_OPT string. start.py splits it on whitespace and appends it
# to every indexer run, including the per-project reindex the sync performs.
#
# <token-file> (container path, default /opengrok/etc/webapp_api_token) is
# passed as `--token @<file>`, so the indexer authenticates its completion
# notifications to the webapp REST API instead of drawing 401s when the webapp
# requires bearer tokens. A file reference rather than the value keeps the
# token out of `podman inspect` and the process list. entrypoint-ro.sh makes
# sure the file exists before start.py's first indexer run. Empty = omit.
build_indexer_opt() {
    local srv="${1%/}" genroot="${2%/}" token_file="$3" ignore_opt="$4" opt
    opt="--disableRepository Perforce --disableRepository git --disableRepository CVS --canonicalRoot $srv/"
    _under "$genroot" "$srv" || opt="$opt --canonicalRoot $genroot/"
    [ -n "$token_file" ] && opt="$opt --token @$token_file"
    printf '%s%s' "$opt" "$ignore_opt"
}
