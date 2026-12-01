#!/usr/bin/env python3
"""casket artifact lifecycle registry.

Tracks the *lifecycle* of built casket artifacts (staged -> live -> retired)
separately from their *content* (each artifact's own staged meta/MANIFEST.json
still describes what's inside it). One JSON file, one entry per build attempt;
the same (phase, unit) can have several entries over time as new builds are
staged, swapped live, and retired.

Storage: $CASKET_WORK/state/registry.json (override with --registry), written
atomically (tmp file + os.replace) so a crash mid-write can't corrupt it.

Concurrency (2026-12, #18): every mutating subcommand (add, transition,
remove) holds an exclusive fcntl.flock on the sidecar <registry>.lock for its
whole load-modify-save cycle, so two writers can no longer lose each other's
update even when no outer shell lock is in place. A driver that must keep the
registry stable across several steps (casket-swap.sh / casket-cleanup.sh
--apply-plan: verify, mount/delete, transition) takes the same lock itself and
exports CASKET_REGISTRY_LOCK_FD=<fd>; registry.py then reuses that already-held
lock instead of deadlocking against its own parent. Plain reads (list, get) take
no lock -- os.replace already guarantees they see a whole file.

Entry IDs are monotonic: the registry persists last_entry_id, so removing the
highest-numbered entry never lets a later build reuse its ID (ID-pinned
approvals must not be able to match a different artifact).

Subcommands: add, list, get, transition, remove. Driver scripts (casket-check.sh
/ casket-build.sh / casket-swap.sh / casket-cleanup.sh) call this instead of
editing the JSON with jq.
"""
import argparse
import contextlib
import fcntl
import json
import os
import sys
import tempfile
import time
from datetime import datetime, timezone

DEFAULT_WORK = os.environ.get("CASKET_WORK") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LOCK_FD_ENV = "CASKET_REGISTRY_LOCK_FD"
LOCK_TIMEOUT_ENV = "CASKET_REGISTRY_LOCK_TIMEOUT"
DEFAULT_LOCK_TIMEOUT = 600.0


def registry_path(args):
    if args.registry:
        return args.registry
    return os.path.join(DEFAULT_WORK, "state", "registry.json")


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def load(path):
    if not os.path.exists(path):
        return {"artifacts": []}
    with open(path) as f:
        return json.load(f)


def save(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    # Preserve the existing file's owner/group/mode across the atomic
    # replace: casket-swap.sh runs this under sudo, and without this the
    # registry flips to root-owned and the unprivileged check/build/
    # auto-update runs can no longer read it.
    st = os.stat(path) if os.path.exists(path) else None
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".registry-")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(data, f, indent=2, sort_keys=True)
            f.write("\n")
        if st is not None:
            os.chmod(tmp, st.st_mode)
            if os.geteuid() == 0:
                os.chown(tmp, st.st_uid, st.st_gid)
        else:
            os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except Exception:
        os.unlink(tmp)
        raise


def lock_path_for(path):
    return path + ".lock"


def _open_lock(lock_path):
    """Open (creating if needed) the lock file. flock works on a read-only fd,
    so fall back to O_RDONLY when the file exists but isn't ours to write
    (e.g. created by an earlier sudo run before the chown below existed)."""
    created = not os.path.exists(lock_path)
    try:
        fd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o664)
    except PermissionError:
        return os.open(lock_path, os.O_RDONLY)
    if created and os.geteuid() == 0:
        # Same reason as save(): a lock file left root-owned by a sudo swap
        # must stay usable by the unprivileged build / auto-update runs.
        st = os.stat(os.path.dirname(lock_path))
        os.fchown(fd, st.st_uid, st.st_gid)
    return fd


def _inherited_lock_fd(lock_path):
    """Return the fd from CASKET_REGISTRY_LOCK_FD if it is an open descriptor
    for *this* registry's lock file, else None."""
    raw = os.environ.get(LOCK_FD_ENV)
    if not raw:
        return None
    try:
        fd = int(raw)
        st_fd = os.fstat(fd)
        st_path = os.stat(lock_path)
    except (ValueError, OSError):
        return None
    if (st_fd.st_dev, st_fd.st_ino) != (st_path.st_dev, st_path.st_ino):
        return None
    return fd


def _flock_with_timeout(fd, timeout):
    deadline = time.monotonic() + timeout
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return
        except BlockingIOError:
            if time.monotonic() >= deadline:
                raise TimeoutError
            time.sleep(0.1)


@contextlib.contextmanager
def locked(path):
    """Exclusive lock on <path>.lock for a read-modify-write cycle."""
    lock_path = lock_path_for(path)
    os.makedirs(os.path.dirname(lock_path), exist_ok=True)
    inherited = _inherited_lock_fd(lock_path)
    if inherited is not None:
        # Same open file description as the parent's flock -> this is a no-op
        # conversion, not a second (self-deadlocking) lock.
        fcntl.flock(inherited, fcntl.LOCK_EX)
        yield
        return
    timeout = float(os.environ.get(LOCK_TIMEOUT_ENV) or DEFAULT_LOCK_TIMEOUT)
    fd = _open_lock(lock_path)
    try:
        try:
            _flock_with_timeout(fd, timeout)
        except TimeoutError:
            print(f"timed out after {timeout:g}s waiting for {lock_path}", file=sys.stderr)
            sys.exit(75)  # EX_TEMPFAIL
        yield
    finally:
        os.close(fd)


def next_entry_id(data):
    highest = max((e["entry_id"] for e in data["artifacts"]), default=0)
    return 1 + max(highest, data.get("last_entry_id", 0))


def _check_expected_status(entry, args):
    expected = getattr(args, "expect_status", None)
    if expected and entry["status"] != expected:
        print(f"entry_id {entry['entry_id']} is {entry['status']}, expected {expected}",
              file=sys.stderr)
        sys.exit(3)


def cmd_add(args):
    path = registry_path(args)
    with locked(path):
        _add_locked(path, args)


def _add_locked(path, args):
    data = load(path)
    entry = {
        "entry_id": next_entry_id(data),
        "id": f"{args.phase}-{args.unit}",
        "phase": args.phase,
        "unit": args.unit,
        "fingerprint": args.fingerprint,
        "artifact_path": args.artifact_path,
        "mount_path": args.mount_path,
        "built_at": now_iso(),
        "status": args.status,
        "live_since": now_iso() if args.status == "live" else None,
        "retired_at": None,
    }
    data["artifacts"].append(entry)
    data["last_entry_id"] = entry["entry_id"]
    save(path, data)
    print(entry["entry_id"])


def _matches(e, args):
    if args.phase and e["phase"] != args.phase:
        return False
    if args.unit and e["unit"] != args.unit:
        return False
    if args.id and e["id"] != args.id:
        return False
    if args.status and e["status"] != args.status:
        return False
    return True


def cmd_list(args):
    data = load(registry_path(args))
    rows = [e for e in data["artifacts"] if _matches(e, args)]
    rows.sort(key=lambda e: e["entry_id"])
    if args.json:
        json.dump(rows, sys.stdout, indent=2, sort_keys=True)
        print()
        return
    if not rows:
        return
    cols = ["entry_id", "id", "status", "fingerprint", "built_at", "artifact_path"]
    print("\t".join(cols))
    for e in rows:
        print("\t".join(str(e.get(c, "")) for c in cols))


def cmd_get(args):
    data = load(registry_path(args))
    if args.entry_id is not None:
        matches = [e for e in data["artifacts"] if e["entry_id"] == args.entry_id]
    else:
        matches = [e for e in data["artifacts"] if _matches(e, args)]
        matches.sort(key=lambda e: e["entry_id"])
    if not matches:
        sys.exit(1)
    json.dump(matches[-1], sys.stdout, indent=2, sort_keys=True)
    print()


def cmd_transition(args):
    path = registry_path(args)
    with locked(path):
        _transition_locked(path, args)


def _transition_locked(path, args):
    data = load(path)
    target = next((e for e in data["artifacts"] if e["entry_id"] == args.entry_id), None)
    if target is None:
        print(f"no such entry_id: {args.entry_id}", file=sys.stderr)
        sys.exit(1)
    _check_expected_status(target, args)

    if args.to == "live" and args.retire_previous:
        for e in data["artifacts"]:
            if e is not target and e["id"] == target["id"] and e["status"] == "live":
                e["status"] = "retired"
                e["retired_at"] = now_iso()

    target["status"] = args.to
    if args.to == "live":
        target["live_since"] = now_iso()
    elif args.to == "retired":
        target["retired_at"] = now_iso()
    if args.mount_path:
        target["mount_path"] = args.mount_path

    save(path, data)


def cmd_remove(args):
    path = registry_path(args)
    with locked(path):
        _remove_locked(path, args)


def _remove_locked(path, args):
    data = load(path)
    target = next((e for e in data["artifacts"] if e["entry_id"] == args.entry_id), None)
    if target is None:
        print(f"no such entry_id: {args.entry_id}", file=sys.stderr)
        sys.exit(1)
    _check_expected_status(target, args)
    # Pin the high-water mark before the entry disappears, so a registry
    # written before last_entry_id existed can't hand this ID out again.
    data["last_entry_id"] = next_entry_id(data) - 1
    data["artifacts"] = [e for e in data["artifacts"] if e is not target]
    save(path, data)


def build_parser():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--registry", help="override registry.json path (default: $CASKET_WORK/state/registry.json)")
    sub = p.add_subparsers(dest="cmd", required=True)

    a = sub.add_parser("add", help="register a newly built artifact (default status: staged)")
    a.add_argument("--phase", required=True, choices=["a", "a-rpm", "b", "b-operand"])
    a.add_argument("--unit", required=True, help="minor/patch (a/b/b-operand), or 'all' (a-rpm)")
    a.add_argument("--fingerprint", required=True)
    a.add_argument("--artifact-path", required=True)
    a.add_argument("--mount-path", default=None)
    a.add_argument("--status", default="staged", choices=["staged", "live", "retired"])
    a.set_defaults(func=cmd_add)

    ls = sub.add_parser("list", help="list artifacts, optionally filtered")
    ls.add_argument("--phase", choices=["a", "a-rpm", "b", "b-operand"])
    ls.add_argument("--unit")
    ls.add_argument("--id")
    ls.add_argument("--status", choices=["staged", "live", "retired"])
    ls.add_argument("--json", action="store_true")
    ls.set_defaults(func=cmd_list)

    g = sub.add_parser("get", help="print the latest matching entry as JSON (or by --entry-id)")
    g.add_argument("--entry-id", type=int)
    g.add_argument("--phase", choices=["a", "a-rpm", "b", "b-operand"])
    g.add_argument("--unit")
    g.add_argument("--id")
    g.add_argument("--status", choices=["staged", "live", "retired"])
    g.set_defaults(func=cmd_get)

    t = sub.add_parser("transition", help="move one entry to a new status")
    t.add_argument("--entry-id", type=int, required=True)
    t.add_argument("--to", required=True, choices=["staged", "live", "retired"])
    t.add_argument("--mount-path", default=None)
    t.add_argument("--retire-previous", action="store_true",
                    help="when --to live: also retire any other live entry with the same id (swap semantics)")
    t.add_argument("--expect-status", choices=["staged", "live", "retired"],
                   help="refuse (exit 3) unless the entry currently has this status; checked under the lock")
    t.set_defaults(func=cmd_transition)

    r = sub.add_parser("remove", help="delete an entry outright (after its file is deleted by cleanup)")
    r.add_argument("--entry-id", type=int, required=True)
    r.add_argument("--expect-status", choices=["staged", "live", "retired"],
                   help="refuse (exit 3) unless the entry currently has this status; checked under the lock")
    r.set_defaults(func=cmd_remove)

    return p


def main():
    args = build_parser().parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
