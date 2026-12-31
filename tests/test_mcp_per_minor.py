"""casket-mcp over a per-minor Phase A casket (issue #40).

/srv/sources-ocp<minor>/ pools every patch's trees under git/ and carries one
by-ocp/<patch>/ view per patch, laid out like a per-patch casket root, whose
git/<dir> entries link into the pool (scripts/lib-minor.sh builds it). These
tests check that every tool answers per patch exactly as it does for the
per-patch mounts, and that pool realpaths find their way back to a patch.

Network-free: a fake /srv under tmp_path.
Run: pytest tests/test_mcp_per_minor.py
"""
import os
import shutil

import pytest

import backends as be
import insight

# mcp shells out to ripgrep; CI installs it, a bare local run may not have it
needs_rg = pytest.mark.skipif(shutil.which("rg") is None,
                              reason="ripgrep not installed")


REPO = "https://github.com/etcd-io/etcd"
OLD, NEW = "a" * 40, "b" * 40


def _view(minor_root, patch, trees, commits):
    """by-ocp/<patch>/ over the pool: trees = {dir: (repo, ref, [components])}."""
    v = minor_root / "by-ocp" / patch
    (v / "git").mkdir(parents=True)
    (v / "by-component").mkdir()
    (v / "by-repo").mkdir()
    (v / "meta").mkdir()
    rows = ["dir\trepo\tref\tversion\tcomponents"]
    for d, (repo, ref, comps) in trees.items():
        (v / "git" / d).symlink_to(f"../../../git/{d}")
        rows.append(f"{d}\t{repo}\t{ref}\t\t{','.join(comps)}")
        for c in comps:
            (v / "by-component" / c).symlink_to(f"../git/{d}")
        (v / "by-repo" / repo.rsplit("/", 1)[-1]).symlink_to(f"../git/{d}")
    (v / "git" / "INDEX.tsv").write_text("\n".join(rows) + "\n")
    (v / "meta" / "commits.tsv").write_text(
        "".join(f"{c}\t{repo}\t{ref}\n" for repo, ref, comps in trees.values() for c in comps))
    (v / "meta" / "images.tsv").write_text(
        "".join(f"{c}\tquay.io/x@sha256:{patch.replace('.', '')}{c}\n"
                for _r, _f, comps in trees.values() for c in comps))
    return v


@pytest.fixture
def srv(tmp_path, monkeypatch):
    srv = tmp_path / "srv"
    m = srv / "sources-ocp4.20"
    for d, body in (("etcd-aaaaaaa", "old\n"), ("etcd-bbbbbbb", "new\n")):
        (m / "git" / d / "server").mkdir(parents=True)
        (m / "git" / d / "server" / "main.go").write_text(f"package main // {body}")
    (m / "meta").mkdir()
    (m / "meta" / "PATCHES.tsv").write_text("#patch\tadded_at\tsource\n")
    _view(m, "4.20.27", {"etcd-aaaaaaa": (REPO, OLD, ["etcd"])}, None)
    _view(m, "4.20.46", {"etcd-bbbbbbb": (REPO, NEW, ["etcd"])}, None)
    monkeypatch.setattr(be, "SRV", str(srv))
    monkeypatch.setattr(be, "ROOT_PREFIX", str(srv) + "/sources-")
    return srv


# ------------------------------------------------------------- list_mounts
def test_views_are_phase_a_mounts_and_the_root_is_not(srv):
    ms = be.list_mounts()
    assert [(m.name, m.phase, m.version) for m in ms] == [
        ("sources-ocp4.20/by-ocp/4.20.27", "a", "4.20.27"),
        ("sources-ocp4.20/by-ocp/4.20.46", "a", "4.20.46"),
    ]
    assert ms[0].path == str(srv / "sources-ocp4.20" / "by-ocp" / "4.20.27")


def test_stray_entries_under_by_ocp_are_not_views(srv):
    byocp = srv / "sources-ocp4.20" / "by-ocp"
    (byocp / "4.21.1" / "git").mkdir(parents=True)          # another minor
    (byocp / "4.21.1" / "git" / "INDEX.tsv").write_text("dir\n")
    (byocp / "4.20.50").mkdir()                              # no INDEX.tsv
    assert [m.version for m in be.list_mounts()] == ["4.20.27", "4.20.46"]


def test_a_minor_mount_without_by_ocp_is_classified_as_before(srv):
    (srv / "sources-ocp4.19" / "git").mkdir(parents=True)
    m = next(m for m in be.list_mounts() if m.name.startswith("sources-ocp4.19"))
    assert (m.name, m.phase, m.version) == ("sources-ocp4.19", "other", "")


def test_by_ocp_that_vanishes_yields_no_views(srv, monkeypatch):
    real = os.listdir
    monkeypatch.setattr(os, "listdir", lambda p: (_ for _ in ()).throw(OSError())
                        if str(p).endswith("by-ocp") else real(p))
    assert be.list_mounts() == []


def test_view_wins_over_a_legacy_mount_of_the_same_patch(srv):
    (srv / "sources-ocp4.20.46" / "git").mkdir(parents=True)
    (srv / "sources-ocp4.20.12" / "git").mkdir(parents=True)
    names = [m.name for m in be.list_mounts()]
    assert "sources-ocp4.20.46" not in names
    assert "sources-ocp4.20.12" in names                    # not in the minor casket
    assert "sources-ocp4.20/by-ocp/4.20.46" in names


def test_views_are_in_version_order(srv):
    m = srv / "sources-ocp4.20"
    _view(m, "4.20.9", {"etcd-aaaaaaa": (REPO, OLD, ["etcd"])}, None)
    assert [v.version for v in be.list_mounts()] == ["4.20.9", "4.20.27", "4.20.46"]
    assert be.coverage_report("4.20")["phases"]["a"]["mount"] == "sources-ocp4.20/by-ocp/4.20.46"


def test_a_mounted_patch_answers_for_itself_only(srv):
    (srv / "sources-ocp4.20-operators" / "git").mkdir(parents=True)
    names = {m.name for m in be._mounts_for_version("4.20.27")}
    assert names == {"sources-ocp4.20/by-ocp/4.20.27", "sources-ocp4.20-operators"}
    assert {os.path.basename(r["path"]) for r in be.resolve_component("etcd", "4.20.27")} == {"etcd-aaaaaaa"}
    # an unmounted patch still falls back to its minor
    assert {m.version for m in be._mounts_for_version("4.20.30", phase="a")} == {"4.20.27", "4.20.46"}


# ---------------------------------------------------------------- resolve
def test_resolve_component_answers_per_patch(srv):
    rows = be.resolve_component("etcd", "4.20")
    got = {(r["mount"], os.path.basename(r["path"])) for r in rows}
    assert ("sources-ocp4.20/by-ocp/4.20.27", "etcd-aaaaaaa") in got
    assert ("sources-ocp4.20/by-ocp/4.20.46", "etcd-bbbbbbb") in got
    assert all(r["path"].startswith(str(srv / "sources-ocp4.20" / "git")) for r in rows)


def test_pool_paths_pass_safe_path(srv):
    p = srv / "sources-ocp4.20" / "by-ocp" / "4.20.46" / "git" / "etcd-bbbbbbb" / "server" / "main.go"
    assert be.safe_path(str(p)) == str(srv / "sources-ocp4.20" / "git" / "etcd-bbbbbbb" / "server" / "main.go")


# --------------------------------------------------------------- permalink
def test_permalink_on_a_pool_path(srv):
    p = srv / "sources-ocp4.20" / "git" / "etcd-aaaaaaa" / "server" / "main.go"
    r = be.permalink(str(p), line=3)
    assert r["url"] == f"{REPO}/blob/{OLD}/server/main.go#L3"
    assert r["mount"] == "sources-ocp4.20/by-ocp/4.20.27"


def test_permalink_on_a_view_path(srv):
    p = srv / "sources-ocp4.20" / "by-ocp" / "4.20.46" / "by-component" / "etcd" / "server" / "main.go"
    r = be.permalink(str(p))
    assert r["ref"] == NEW and r["mount"] == "sources-ocp4.20/by-ocp/4.20.46"


def test_permalink_on_a_shadowed_legacy_path(srv):
    """Mid-migration the legacy mount is hidden behind the view; its paths
    (old OpenGrok hits, notes) still resolve, through the view."""
    legacy = srv / "sources-ocp4.20.46" / "git" / "etcd-bbbbbbb" / "server"
    legacy.mkdir(parents=True)
    (legacy / "main.go").write_text("package main\n")
    r = be.permalink(str(legacy / "main.go"))
    assert r["ref"] == NEW and r["mount"] == "sources-ocp4.20/by-ocp/4.20.46"
    assert be._view_for_shadowed(str(srv / "sources-ocp4.20.46" / "git" / "nope")) is None
    assert be._view_for_shadowed(str(srv / "sources-ocp4.20-operators" / "x")) is None


def test_half_built_view_does_not_capture_legacy_paths(srv):
    """by-ocp/<p>/ without git/INDEX.tsv is no view: list_mounts keeps the
    legacy mount, so its paths must stay on it."""
    m = srv / "sources-ocp4.20"
    (m / "by-ocp" / "4.20.50" / "git" / "x-abc1234").mkdir(parents=True)
    legacy = srv / "sources-ocp4.20.50" / "git" / "x-abc1234"
    legacy.mkdir(parents=True)
    (srv / "sources-ocp4.20.50" / "git" / "INDEX.tsv").write_text(
        f"dir\trepo\tref\tversion\tcomponents\nx-abc1234\t{REPO}\t{OLD}\t\tx\n")
    (legacy / "f.go").write_text("package x\n")
    assert be._view_for_shadowed(str(legacy / "f.go")) is None
    r = be.permalink(str(legacy / "f.go"))
    assert r["mount"] == "sources-ocp4.20.50" and r["ref"] == OLD


def test_non_numeric_view_names_are_not_patches(srv):
    v = srv / "sources-ocp4.20" / "by-ocp" / "4.20.0-rc.0" / "git"
    v.mkdir(parents=True)
    (v / "INDEX.tsv").write_text("dir\n")
    assert [m.version for m in be.list_mounts()] == ["4.20.27", "4.20.46"]
    # and a pool permalink on that minor still works (used to raise ValueError)
    p = srv / "sources-ocp4.20" / "git" / "etcd-aaaaaaa" / "server" / "main.go"
    assert be.permalink(str(p))["ref"] == OLD


def test_shared_tree_maps_to_the_newest_patch(srv):
    m = srv / "sources-ocp4.20"
    (m / "by-ocp" / "4.20.46" / "git" / "etcd-aaaaaaa").symlink_to("../../../git/etcd-aaaaaaa")
    assert be._view_for_pool_path(str(m / "git" / "etcd-aaaaaaa")) == \
        str(m / "by-ocp" / "4.20.46" / "git" / "etcd-aaaaaaa")


def test_pool_tree_in_no_view_is_not_mapped(srv):
    m = srv / "sources-ocp4.20"
    (m / "git" / "orphan-ccccccc").mkdir()
    assert be._view_for_pool_path(str(m / "git" / "orphan-ccccccc" / "x")) is None
    assert be._view_for_pool_path(str(srv / "sources-ocp4.20.27" / "git" / "x")) is None
    assert "error" in be.permalink(str(m / "git" / "orphan-ccccccc"))


# ---------------------------------------------------------------- ripgrep
def test_rg_roots_expand_views_into_pool_trees(srv):
    m = srv / "sources-ocp4.20"
    v27, v46 = m / "by-ocp" / "4.20.27", m / "by-ocp" / "4.20.46"
    assert be._rg_roots([str(v27)]) == [str(m / "git" / "etcd-aaaaaaa"), str(v27 / "meta")]
    # deps -> ../../deps is searched like a per-patch root's deps/
    (m / "deps" / "go").mkdir(parents=True)
    (v27 / "deps").symlink_to("../../deps")
    assert be._rg_roots([str(v27)]) == [str(m / "deps"), str(m / "git" / "etcd-aaaaaaa"),
                                         str(v27 / "meta")]
    assert be._rg_roots([str(v46 / "git")]) == [str(m / "git" / "etcd-bbbbbbb")]
    assert be._rg_roots(["/srv/sources-ocp4.20-operators"]) == ["/srv/sources-ocp4.20-operators"]
    # a minor's views share a tree -> searched once
    (v46 / "git" / "etcd-aaaaaaa").symlink_to("../../../git/etcd-aaaaaaa")
    assert be._rg_roots([str(v27 / "git"), str(v46 / "git")]) == [
        str(m / "git" / "etcd-aaaaaaa"), str(m / "git" / "etcd-bbbbbbb")]


def test_rg_roots_view_without_git(srv):
    v = srv / "sources-ocp4.20" / "by-ocp" / "4.20.99"
    v.mkdir()
    assert be._rg_roots([str(v)]) == []
    assert be._rg_roots([str(v.parent / "4.20.98")]) == []        # no such view
    assert be._rg_roots([str(v / "by-component")]) == []           # no such subdir


def test_rg_roots_other_view_subdirs(srv):
    m = srv / "sources-ocp4.20"
    v46 = m / "by-ocp" / "4.20.46"
    pool46 = str(m / "git" / "etcd-bbbbbbb")
    assert be._rg_roots([str(v46 / "by-component")]) == [pool46]
    assert be._rg_roots([str(v46 / "by-repo")]) == [pool46]
    assert be._rg_roots([str(m / "by-ocp")]) == [str(m / "git")]
    assert be._rg_roots([str(v46 / "meta")]) == [str(v46 / "meta")]   # real files


def test_grep_and_def_fallback_on_a_view_reach_the_pool(srv, monkeypatch):
    calls = []
    monkeypatch.setattr(be, "_rg", lambda args, timeout=60: calls.append(args) or [])
    v = str(srv / "sources-ocp4.20" / "by-ocp" / "4.20.46")
    be.grep("package", v)
    be._rg_def_fallback("main", v + "/git")
    pool = str(srv / "sources-ocp4.20" / "git" / "etcd-bbbbbbb")
    assert all(pool in a for a in calls) and len(calls) == 2


def test_grep_and_def_fallback_never_run_rg_without_a_path(srv, monkeypatch):
    """rg with no path argument reads stdin -- the MCP JSON-RPC pipe."""
    monkeypatch.setattr(be, "_rg", lambda *a, **k: pytest.fail("rg ran with no root"))
    v = srv / "sources-ocp4.20" / "by-ocp" / "4.20.97"
    (v / "git").mkdir(parents=True)
    assert be.grep("x", str(v))["count"] == 0
    assert be._rg_def_fallback("x", str(v / "git"))["count"] == 0


def test_scoped_search_on_a_view_reaches_the_pool(srv, monkeypatch):
    seen = {}
    monkeypatch.setattr(be, "_rg", lambda args, timeout=60: seen.setdefault("args", args) and [])
    be.search_text("package", path=str(srv / "sources-ocp4.20" / "by-ocp" / "4.20.27"))
    assert str(srv / "sources-ocp4.20" / "git" / "etcd-aaaaaaa") in seen["args"]


# ----------------------------------------------------------------- insight
def test_release_diff_between_two_views(srv):
    r = insight.release_diff("4.20.27", "4.20.46", include_rpms=False)
    assert r["changed_repos"] == 1
    assert (r["changed"][0]["from_commit"], r["changed"][0]["to_commit"]) == (OLD, NEW)


@needs_rg
def test_source_for_image_names_the_patch(srv):
    r = insight.source_for_image("etcd", version="4.20.46")
    assert r["count"] == 1
    assert r["matches"][0]["mount"] == "sources-ocp4.20/by-ocp/4.20.46"
    assert r["matches"][0]["ref"] == NEW


def test_check_patch_shipped_per_patch(srv):
    patch = ("diff --git a/server/main.go b/server/main.go\n"
             "--- a/server/main.go\n+++ b/server/main.go\n"
             "@@ -1 +1 @@\n-package main // old\n+package main // new\n")
    r = insight.check_patch_shipped(patch, REPO, "4.20")
    got = {x["version"]: x["result"] for x in r["results"]}
    assert got == {"4.20.27": "not_applied", "4.20.46": "applied"}
    assert r["first_applied_phase_a_patch"] == {"4.20": "4.20.46"}
