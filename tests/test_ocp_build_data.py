"""Tests for scripts/ocp-build-data.py and the resolvers' use of it (#31).

Network-free: the tarball fetch is injected.
"""
import importlib.util
import io
import json
import os
import pathlib
import sys
import tarfile
import time

import pytest

_SCRIPTS = pathlib.Path(__file__).resolve().parent.parent / "scripts"


def _load(name, file):
    spec = importlib.util.spec_from_file_location(name, _SCRIPTS / file)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


obd = _load("ocp_build_data", "ocp-build-data.py")
rl = _load("resolve_labels_obd", "phase-b-operand-resolve-labels.py")


LSO = {
    "content": {"source": {"git": {
        "url": "git@github.com:openshift-priv/local-storage-operator.git",
        "web": "https://github.com/openshift/local-storage-operator",
        "branch": {"target": "release-{MAJOR}.{MINOR}"}}}},
    "delivery": {"bundle_delivery_repo_name": "openshift4/ose-local-storage-operator-bundle",
                 "delivery_repo_names": ["openshift4/ose-local-storage-rhel9-operator"]},
    "name": "openshift4/ose-local-storage-rhel9-operator",
}
PRIV_ONLY = {"content": {"source": {"git": {
    "url": "git@github.com:openshift-priv/router.git"}}},
    "delivery": {"delivery_repo_names": ["openshift4/ose-haproxy-router-rhel9"]}}
BASE = {"content": {"source": {"git": {"web": "https://github.com/openshift-eng/ocp-build-data"}}},
        "name": "openshift/base-rhel9"}
DISABLED = dict(LSO, mode="disabled", name="openshift4/disabled")


# ---------------------------------------------------------------- helpers
@pytest.mark.parametrize("url, expect", [
    ("https://github.com/openshift/local-storage-operator", "https://github.com/openshift/local-storage-operator"),
    ("git@github.com:openshift-priv/router.git", "https://github.com/openshift/router"),
    ("https://github.com/org/repo/", "https://github.com/org/repo"),
    ("https://gitlab.cee.redhat.com/x/y", ""),
    ("https://github.com/org", ""),
    ("", ""),
])
def test_github_web(url, expect):
    assert obd.github_web(url) == expect


@pytest.mark.parametrize("ref, expect", [
    ("registry.redhat.io/openshift4/ose-x-rhel9@sha256:abc", "openshift4/ose-x-rhel9"),
    ("registry.redhat.io/openshift4/ose-x-rhel9:v4.20", "openshift4/ose-x-rhel9"),
    ("localhost:5000/ns/img:tag", "ns/img"),
    ("openshift4/ose-x", "openshift4/ose-x"),
    ("quay.io/a/b/c@sha256:1", "a/b/c"),
    ("", ""),
])
def test_image_key(ref, expect):
    assert obd.image_key(ref) == expect


def test_map_rows():
    rows = obd.map_rows([("lso.yml", LSO), ("router.yml", PRIV_ONLY), ("base.yml", BASE),
                         ("dis.yml", DISABLED), ("junk.yml", "not a dict")], "4.20")
    by = {r[0]: r for r in rows}
    assert by["openshift4/ose-local-storage-rhel9-operator"] == (
        "openshift4/ose-local-storage-rhel9-operator",
        "https://github.com/openshift/local-storage-operator", "release-4.20", "lso.yml")
    assert by["openshift4/ose-local-storage-operator-bundle"][1].endswith("/local-storage-operator")
    # openshift-priv mirror maps back to the public org; no branch declared
    assert by["openshift4/ose-haproxy-router-rhel9"][1:3] == ("https://github.com/openshift/router", "")
    assert "openshift/base-rhel9" not in by           # ocp-build-data itself: no product source
    assert "openshift4/disabled" not in by
    assert rows == sorted(rows)


def _tarball(docs):
    yaml = pytest.importorskip("yaml")
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as t:
        for name, d in docs.items():
            data = (d if isinstance(d, str) else yaml.safe_dump(d)).encode()
            ti = tarfile.TarInfo(f"ocp-build-data-openshift-4.20/images/{name}")
            ti.size = len(data)
            t.addfile(ti, io.BytesIO(data))
        ti = tarfile.TarInfo("ocp-build-data-openshift-4.20/group.yml")
        t.addfile(ti, io.BytesIO(b""))
    return buf.getvalue()


def test_build_map_from_tarball_skips_bad_yml():
    blob = _tarball({"lso.yml": LSO, "bad.yml": "a: [unclosed"})
    rows = obd.build_map_from_tarball(blob, "4.20")
    assert {r[3] for r in rows} == {"lso.yml"}


# -------------------------------------------------------------- ensure_map
@pytest.fixture
def store(tmp_path, monkeypatch):
    monkeypatch.setenv("CASKET_OBD_STORE", str(tmp_path / "obd"))
    return tmp_path / "obd"


def test_ensure_map_fetches_and_caches(store):
    calls = []
    blob = _tarball({"lso.yml": LSO})

    def fetch(url):
        calls.append(url)
        return blob

    path = obd.ensure_map("4.20", fetch=fetch)
    assert path == str(store / "openshift-4.20" / "map.tsv")
    assert calls == [obd.TARBALL.format(minor="4.20")]
    m = obd.load_map(path)
    assert m["openshift4/ose-local-storage-rhel9-operator"][1] == "release-4.20"
    # fresh cache: no refetch
    assert obd.ensure_map("4.20", fetch=fetch) == path and len(calls) == 1
    # --refresh forces one
    obd.ensure_map("4.20", refresh=True, fetch=fetch)
    assert len(calls) == 2


def test_ensure_map_failure_keeps_stale(store):
    obd.ensure_map("4.20", fetch=lambda u: _tarball({"lso.yml": LSO}))
    path = store / "openshift-4.20" / "map.tsv"
    old = time.time() - 30 * 86400
    os.utime(path, (old, old))

    def boom(url):
        raise OSError("offline")
    assert obd.ensure_map("4.20", fetch=boom) == str(path)


def test_ensure_map_failure_without_cache(store):
    def boom(url):
        raise OSError("offline")
    assert obd.ensure_map("4.20", fetch=boom) == ""
    assert obd.ensure_map("4.20", fetch=lambda u: _tarball({})) == ""   # nothing parsed
    assert obd.ensure_map("latest", fetch=boom) == ""                   # bad minor


def test_load_map_and_lookup(tmp_path):
    p = tmp_path / "map.tsv"
    p.write_text(obd.HEADER + "openshift4/x\thttps://github.com/openshift/x\trelease-4.20\tx.yml\nshort\n")
    m = obd.load_map(str(p))
    assert obd.lookup(m, "registry.redhat.io/openshift4/x@sha256:1") == (
        "https://github.com/openshift/x", "release-4.20", "x.yml")
    assert obd.lookup(m, "registry.redhat.io/openshift4/y@sha256:1") is None
    assert obd.load_map("") == {} and obd.load_map(str(tmp_path / "none")) == {}
    assert obd.lookup({}, "x") is None


def test_cli_disabled(monkeypatch, capsys):
    monkeypatch.setenv("CASKET_OCP_BUILD_DATA", "0")
    assert obd.main(["map", "-m", "4.20"]) == 0
    assert capsys.readouterr().out == "\n"


def test_cli_lookup(store, monkeypatch, capsys):
    monkeypatch.delenv("CASKET_OCP_BUILD_DATA", raising=False)
    obd.ensure_map("4.20", fetch=lambda u: _tarball({"lso.yml": LSO}))
    assert obd.main(["lookup", "-m", "4.20",
                     "registry.redhat.io/openshift4/ose-local-storage-rhel9-operator@sha256:1",
                     "registry.redhat.io/nope/nope@sha256:1"]) == 0
    lines = capsys.readouterr().out.strip().splitlines()
    assert len(lines) == 1 and "\thttps://github.com/openshift/local-storage-operator\t" in lines[0]


# ------------------------------------------------- B-operand resolver rule g
def _resolve(monkeypatch, capsys, labels, argv, obd_map=""):
    monkeypatch.setenv("OBD_MAP", obd_map)
    monkeypatch.setattr(sys, "argv", ["resolve-labels.py"] + argv)
    monkeypatch.setattr(sys, "stdin", io.StringIO(json.dumps(
        {"config": {"config": {"Labels": labels}}})))
    assert rl.main() == 0
    return capsys.readouterr().out.rstrip("\n").split("\t")


@pytest.fixture
def map_file(tmp_path):
    p = tmp_path / "map.tsv"
    p.write_text(obd.HEADER + "openshift4/ose-lso-rhel9-operator\t"
                 "https://github.com/openshift/local-storage-operator\trelease-4.20\tlso.yml\n")
    return str(p)


IMG = "registry.redhat.io/openshift4/ose-lso-rhel9-operator@sha256:" + "a" * 64


def test_rule_g_fires_when_labels_name_no_repo(monkeypatch, capsys, map_file):
    out = _resolve(monkeypatch, capsys,
                   {"vcs-ref": "0123456789abcdef", "version": "v4.20.0"},
                   ["ose-lso-operator", "4.20.0-202511", IMG], map_file)
    assert out == ["https://github.com/openshift/local-storage-operator",
                   "0123456789abcdef", "4.20.0", "g:ocp-build-data"]


def test_rule_g_falls_back_to_csv_version(monkeypatch, capsys, map_file):
    out = _resolve(monkeypatch, capsys, {}, ["ose-lso-operator", "4.20.3", IMG], map_file)
    assert out[2:] == ["4.20.3", "g:ocp-build-data"]


def test_rule_g_never_overrides_a_label(monkeypatch, capsys, map_file):
    out = _resolve(monkeypatch, capsys,
                   {"org.opencontainers.image.source": "https://github.com/org/real",
                    "vcs-ref": "abc1234"}, ["x", "", IMG], map_file)
    assert out[3] == "c:source-label"


def test_rule_g_off_without_map_or_image(monkeypatch, capsys, map_file):
    assert _resolve(monkeypatch, capsys, {}, ["x", "", IMG], "")[-1] == "z:none"
    assert _resolve(monkeypatch, capsys, {}, ["x"], map_file)[-1] == "z:none"
    other = "registry.redhat.io/container-native-virtualization/virt-x@sha256:1"
    assert _resolve(monkeypatch, capsys, {}, ["x", "", other], map_file)[-1] == "z:none"


# ------------------------------------------------- edge cases (coverage)
def test_map_rows_malformed_fields():
    odd_git = {"content": {"source": {"git": "not-a-dict"}}, "name": "x/odd"}
    odd_keys = dict(LSO, delivery={"delivery_repo_names": [None, "", 7, "openshift4/ok"]},
                    name=None)
    rows = obd.map_rows([("odd.yml", odd_git), ("keys.yml", odd_keys)], "4.20")
    assert [r[0] for r in rows] == ["openshift4/ok"]


def test_fetch_uses_user_agent(monkeypatch):
    seen = {}

    class Resp:
        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False

        def read(self):
            return b"blob"

    def fake_urlopen(req, timeout):
        seen["ua"], seen["timeout"] = req.get_header("User-agent"), timeout
        return Resp()

    monkeypatch.setattr(obd.urllib.request, "urlopen", fake_urlopen)
    assert obd._fetch("https://example.com/x") == b"blob"
    assert seen == {"ua": obd.UA, "timeout": 60}


def test_cli_map_prints_path(store, monkeypatch, capsys):
    monkeypatch.delenv("CASKET_OCP_BUILD_DATA", raising=False)
    obd.ensure_map("4.20", fetch=lambda u: _tarball({"lso.yml": LSO}))
    assert obd.main(["map", "-m", "4.20"]) == 0
    assert capsys.readouterr().out.strip() == str(store / "openshift-4.20" / "map.tsv")
