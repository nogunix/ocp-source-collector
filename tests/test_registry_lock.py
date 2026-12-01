"""Locking, monotonic entry IDs and conditional transitions in
scripts/registry.py (#18). Network-free; fixtures under tmp_path.

Run: pytest tests/test_registry_lock.py
"""
import fcntl
import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import threading
import types

import pytest

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent.parent / "scripts"
_SCRIPT = str(SCRIPTS_DIR / "registry.py")


def _load_registry():
    spec = importlib.util.spec_from_file_location("registry_lock_mod", _SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


reg = _load_registry()


@pytest.fixture(autouse=True)
def _no_inherited_lock(monkeypatch):
    monkeypatch.delenv(reg.LOCK_FD_ENV, raising=False)
    monkeypatch.delenv(reg.LOCK_TIMEOUT_ENV, raising=False)


def _seed(tmp_path, artifacts, **extra):
    path = tmp_path / "registry.json"
    path.write_text(json.dumps({"artifacts": artifacts, **extra}))
    return str(path)


def _e(entry_id, status="staged", id_="b-4.20"):
    return {"entry_id": entry_id, "id": id_, "phase": "b", "unit": "4.20",
            "status": status, "fingerprint": "f", "artifact_path": f"/a/{entry_id}",
            "built_at": "T", "live_since": None, "retired_at": None}


def _add_args(path):
    return types.SimpleNamespace(registry=path, phase="b", unit="4.21", fingerprint="f",
                                 artifact_path="/x", mount_path=None, status="staged")


# ------------------------------------------------------------ next_entry_id
def test_next_entry_id_respects_high_water_mark():
    assert reg.next_entry_id({"artifacts": [{"entry_id": 2}], "last_entry_id": 9}) == 10


def test_next_entry_id_legacy_registry_without_counter():
    assert reg.next_entry_id({"artifacts": [{"entry_id": 4}]}) == 5


def test_remove_highest_then_add_never_reuses_id(tmp_path, capsys):
    path = _seed(tmp_path, [_e(1), _e(2)])  # legacy file: no last_entry_id
    reg.cmd_remove(types.SimpleNamespace(registry=path, entry_id=2))
    assert reg.load(path)["last_entry_id"] == 2
    reg.cmd_add(_add_args(path))
    assert capsys.readouterr().out.strip() == "3"
    assert reg.load(path)["last_entry_id"] == 3


# ------------------------------------------------------- --expect-status
def test_transition_expect_status_match(tmp_path):
    path = _seed(tmp_path, [_e(1)])
    reg.cmd_transition(types.SimpleNamespace(registry=path, entry_id=1, to="live",
                                             retire_previous=False, mount_path=None,
                                             expect_status="staged"))
    assert reg.load(path)["artifacts"][0]["status"] == "live"


def test_transition_expect_status_mismatch_exits_3(tmp_path, capsys):
    path = _seed(tmp_path, [_e(1, status="retired")])
    with pytest.raises(SystemExit) as exc:
        reg.cmd_transition(types.SimpleNamespace(registry=path, entry_id=1, to="live",
                                                 retire_previous=False, mount_path=None,
                                                 expect_status="staged"))
    assert exc.value.code == 3
    assert "is retired, expected staged" in capsys.readouterr().err
    assert reg.load(path)["artifacts"][0]["status"] == "retired"


def test_remove_expect_status_mismatch_keeps_entry(tmp_path):
    path = _seed(tmp_path, [_e(1, status="live")])
    with pytest.raises(SystemExit) as exc:
        reg.cmd_remove(types.SimpleNamespace(registry=path, entry_id=1, expect_status="retired"))
    assert exc.value.code == 3
    assert len(reg.load(path)["artifacts"]) == 1


def test_parser_accepts_expect_status():
    p = reg.build_parser()
    a = p.parse_args(["transition", "--entry-id", "1", "--to", "live", "--expect-status", "staged"])
    assert a.expect_status == "staged"
    a = p.parse_args(["remove", "--entry-id", "1", "--expect-status", "retired"])
    assert a.expect_status == "retired"


# --------------------------------------------------------------- _open_lock
def test_open_lock_creates_file(tmp_path):
    lp = str(tmp_path / "r.json.lock")
    fd = reg._open_lock(lp)
    os.close(fd)
    assert os.path.exists(lp)


def test_open_lock_falls_back_to_readonly(tmp_path, monkeypatch):
    lp = tmp_path / "r.json.lock"
    lp.write_text("")
    real_open = os.open

    def fake_open(path, flags, *a):
        if flags & os.O_RDWR:
            raise PermissionError
        return real_open(path, flags, *a)

    monkeypatch.setattr(reg.os, "open", fake_open)
    fd = reg._open_lock(str(lp))
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)  # flock works read-only
    finally:
        os.close(fd)


def test_open_lock_chowns_new_file_when_root(tmp_path, monkeypatch):
    calls = []
    monkeypatch.setattr(reg.os, "geteuid", lambda: 0)
    monkeypatch.setattr(reg.os, "fchown", lambda fd, u, g: calls.append((u, g)))
    fd = reg._open_lock(str(tmp_path / "r.json.lock"))
    os.close(fd)
    st = os.stat(tmp_path)
    assert calls == [(st.st_uid, st.st_gid)]


def test_open_lock_existing_file_not_chowned_when_root(tmp_path, monkeypatch):
    lp = tmp_path / "r.json.lock"
    lp.write_text("")
    calls = []
    monkeypatch.setattr(reg.os, "geteuid", lambda: 0)
    monkeypatch.setattr(reg.os, "fchown", lambda *a: calls.append(a))
    os.close(reg._open_lock(str(lp)))
    assert calls == []


# ------------------------------------------------------- _inherited_lock_fd
def test_inherited_unset_returns_none(tmp_path):
    assert reg._inherited_lock_fd(str(tmp_path / "x.lock")) is None


def test_inherited_not_an_int(tmp_path, monkeypatch):
    monkeypatch.setenv(reg.LOCK_FD_ENV, "nine")
    assert reg._inherited_lock_fd(str(tmp_path / "x.lock")) is None


def test_inherited_fd_not_open(tmp_path, monkeypatch):
    lp = tmp_path / "x.lock"
    lp.write_text("")
    monkeypatch.setenv(reg.LOCK_FD_ENV, "987")
    assert reg._inherited_lock_fd(str(lp)) is None


def test_inherited_fd_for_another_file_is_ignored(tmp_path, monkeypatch):
    lp = tmp_path / "x.lock"
    lp.write_text("")
    other = os.open(str(tmp_path / "other"), os.O_RDWR | os.O_CREAT)
    try:
        monkeypatch.setenv(reg.LOCK_FD_ENV, str(other))
        assert reg._inherited_lock_fd(str(lp)) is None
    finally:
        os.close(other)


def test_inherited_fd_for_same_file(tmp_path, monkeypatch):
    lp = tmp_path / "x.lock"
    lp.write_text("")
    fd = os.open(str(lp), os.O_RDWR)
    try:
        monkeypatch.setenv(reg.LOCK_FD_ENV, str(fd))
        assert reg._inherited_lock_fd(str(lp)) == fd
    finally:
        os.close(fd)


# ------------------------------------------------------------------ locked
def test_locked_reuses_parent_lock_instead_of_deadlocking(tmp_path, monkeypatch, capsys):
    path = _seed(tmp_path, [])
    fd = os.open(reg.lock_path_for(path), os.O_RDWR | os.O_CREAT)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)          # the "driver" holds the lock
        monkeypatch.setenv(reg.LOCK_FD_ENV, str(fd))
        monkeypatch.setenv(reg.LOCK_TIMEOUT_ENV, "0.3")
        reg.cmd_add(_add_args(path))            # would time out if it re-locked
        assert capsys.readouterr().out.strip() == "1"
    finally:
        os.close(fd)


def test_locked_times_out_when_held_elsewhere(tmp_path, monkeypatch, capsys):
    path = _seed(tmp_path, [])
    holder = os.open(reg.lock_path_for(path), os.O_RDWR | os.O_CREAT)
    try:
        fcntl.flock(holder, fcntl.LOCK_EX)
        monkeypatch.setenv(reg.LOCK_TIMEOUT_ENV, "0.2")
        with pytest.raises(SystemExit) as exc:
            reg.cmd_add(_add_args(path))
        assert exc.value.code == 75
        assert "timed out" in capsys.readouterr().err
        assert reg.load(path)["artifacts"] == []
    finally:
        os.close(holder)


def test_locked_waits_for_release(tmp_path, monkeypatch, capsys):
    path = _seed(tmp_path, [])
    holder = os.open(reg.lock_path_for(path), os.O_RDWR | os.O_CREAT)
    fcntl.flock(holder, fcntl.LOCK_EX)
    t = threading.Timer(0.3, os.close, args=(holder,))
    t.start()
    try:
        monkeypatch.setenv(reg.LOCK_TIMEOUT_ENV, "10")
        reg.cmd_add(_add_args(path))
    finally:
        t.join()
    assert capsys.readouterr().out.strip() == "1"


def test_concurrent_cli_adds_never_lose_an_update(tmp_path):
    """Without the internal lock, parallel read-modify-write cycles drop
    entries and hand out duplicate IDs."""
    path = str(tmp_path / "registry.json")
    env = {k: v for k, v in os.environ.items() if k != reg.LOCK_FD_ENV}
    procs = [subprocess.Popen([sys.executable, _SCRIPT, "--registry", path, "add",
                               "--phase", "b", "--unit", f"4.{i}", "--fingerprint", "f",
                               "--artifact-path", f"/x{i}"],
                              stdout=subprocess.PIPE, text=True, env=env)
             for i in range(12)]
    ids = sorted(int(p.communicate()[0]) for p in procs)
    assert ids == list(range(1, 13))
    data = reg.load(path)
    assert sorted(e["entry_id"] for e in data["artifacts"]) == ids
    assert data["last_entry_id"] == 12
