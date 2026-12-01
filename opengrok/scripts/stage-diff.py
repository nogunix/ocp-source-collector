#!/usr/bin/env python3
"""stage-diff.py — compare two OpenGrok staging roots project by project.

Used by `stage-sources.sh --dry-run` to show what a re-stage would change
before anything under /srv/opengrok-src is touched:

    + <project>                      new project
    - <project>                      project that would disappear
    ~ <project>  (+A -R ~C entries)  project whose contents differ

Each top-level entry is a project. It is resolved once (the live tree's
entries are symlinks into a generation dir, a dry-run build's are real dirs,
and the pre-generation layout had real dirs too -- that difference is layout,
not content). Inside a project nothing is followed: a symlink is compared by
its target string, a regular file (SOURCE-NOT-COLLECTED notes, README.txt) by
content, a directory by presence. That is exactly what stage-sources.sh
produces, and it never descends into the casket mounts, so a dry-run stays
seconds, not the hours a walk of the sources would take.

Exit 0 always (it is a report); a missing OLD root reads as empty.
"""
import hashlib
import os
import sys


def signature(root: str) -> dict:
    """Map relpath -> ("L", target) | ("F", sha1) | ("D", "") under <root>."""
    sig: dict = {}
    if not os.path.isdir(root):
        return sig
    for dirpath, dirnames, filenames in os.walk(root):
        for name in dirnames + filenames:
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, root)
            if os.path.islink(full):
                sig[rel] = ("L", os.readlink(full))
            elif os.path.isdir(full):
                sig[rel] = ("D", "")
            else:
                with open(full, "rb") as f:
                    sig[rel] = ("F", hashlib.sha1(f.read()).hexdigest())
        # os.walk(followlinks=False) lists a symlinked dir in dirnames but
        # never descends into it, which is what keeps us out of the caskets.
    return sig


def projects(root: str) -> dict:
    """Map project name -> resolved path for each top-level entry of <root>."""
    if not os.path.isdir(root):
        return {}
    return {n: os.path.realpath(os.path.join(root, n))
            for n in sorted(os.listdir(root)) if not n.startswith(".")}


def diff(old_root: str, new_root: str) -> list:
    old, new = projects(old_root), projects(new_root)
    out = []
    for name in sorted(set(old) | set(new)):
        if name not in old:
            out.append(f"+ {name}")
        elif name not in new:
            out.append(f"- {name}")
        else:
            a, b = signature(old[name]), signature(new[name])
            added = len(b.keys() - a.keys())
            removed = len(a.keys() - b.keys())
            changed = sum(1 for k in a.keys() & b.keys() if a[k] != b[k])
            if added or removed or changed:
                out.append(f"~ {name}  (+{added} -{removed} ~{changed} entries)")
    return out


def main(argv=None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if len(argv) != 2:
        print("usage: stage-diff.py OLD_ROOT NEW_ROOT", file=sys.stderr)
        return 2
    lines = diff(argv[0], argv[1])
    for line in lines:
        print(line)
    n = {c: sum(1 for x in lines if x.startswith(c)) for c in "+-~"}
    print(f"summary: {n['+']} added, {n['-']} removed, {n['~']} changed", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
