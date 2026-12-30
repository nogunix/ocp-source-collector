"""Safety tests for scripts/collect-submodules.py: tar link members, submodule
paths that escape the stage, and branch heads that must never be served from
a by-name cache. Network-free (fetch is monkeypatched).
"""
import hashlib
import importlib.util
import io
import os
import pathlib
import sys
import tarfile

import submodulelib as sml

_SPEC = importlib.util.spec_from_file_location(
    "collect_submodules",
    pathlib.Path(__file__).resolve().parent.parent / "scripts" / "collect-submodules.py")
cs = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(cs)


def _targz(files=(), links=(), commit=None):
    """In-memory codeload-style .tar.gz; links are (name, target) symlinks.
    commit: put it in the pax global header, as `git archive` does."""
    buf = io.BytesIO()
    kw = {"format": tarfile.PAX_FORMAT, "pax_headers": {"comment": commit}} if commit else {}
    with tarfile.open(fileobj=buf, mode="w:gz", **kw) as tf:
        for name, target in links:
            info = tarfile.TarInfo(name=f"repo-abc/{name}")
            info.type = tarfile.SYMTYPE
            info.linkname = target
            tf.addfile(info)
        for name, content in dict(files).items():
            info = tarfile.TarInfo(name=f"repo-abc/{name}")
            data = content.encode()
            info.size = len(data)
            tf.addfile(info, io.BytesIO(data))
    return buf.getvalue()


def _branch_pin():
    return sml.Pin("sub", "org/repo", "release/v1", False,
                   "https://github.com/org/repo/archive/release/v1.tar.gz")


# ------------------------------------------------------- tar link members
class TestExtractLinks:
    def test_absolute_symlink_write_through_is_refused(self, tmp_path):
        victim = tmp_path / "victim"
        victim.mkdir()
        blob = _targz(files={"x/authorized_keys": "pwned"},
                      links=[("x", str(victim))])
        cs.extract(blob, str(tmp_path / "out"))
        assert not (victim / "authorized_keys").exists()
        # the link is dropped, so x/ is a real dir inside the target
        assert not os.path.islink(tmp_path / "out" / "x")
        assert (tmp_path / "out" / "x" / "authorized_keys").read_text() == "pwned"

    def test_outward_link_skipped_rest_of_submodule_lands(self, tmp_path,
                                                          monkeypatch):
        # a harmless fixture link must not cost the whole submodule
        blob = _targz(files={"main.go": "package main"},
                      links=[("testdata/null", "/dev/null"),
                             ("docs/LICENSE", "../../LICENSE")])
        monkeypatch.setattr(cs, "fetch", lambda url, **kw: blob)
        pin = sml.Pin("sub", "org/repo", "abc", True,
                      "https://github.com/org/repo/archive/abc.tar.gz")
        (tmp_path / "store").mkdir()
        (tmp_path / "cache").mkdir()
        dest, st = cs.acquire(pin, str(tmp_path / "store"), str(tmp_path / "cache"))
        assert st == "ok"
        tree = tmp_path / "store" / dest
        assert (tree / "main.go").read_text() == "package main"
        assert not os.path.lexists(tree / "testdata" / "null")
        assert not os.path.lexists(tree / "docs" / "LICENSE")

    def test_in_tree_symlink_still_extracts(self, tmp_path):
        blob = _targz(files={"real/f": "ok"}, links=[("alias", "real")])
        cs.extract(blob, str(tmp_path / "out"))
        assert os.readlink(tmp_path / "out" / "alias") == "real"
        assert (tmp_path / "out" / "real" / "f").read_text() == "ok"


# ------------------------------------------------- branch-head freshness
class TestBranchHeadNotCached:
    def test_branch_head_refetched_into_content_addressed_dir(self, tmp_path,
                                                              monkeypatch):
        store, cache = tmp_path / "store", tmp_path / "cache"
        store.mkdir()
        cache.mkdir()
        # a stale by-name store dir and cache file from an older build
        (store / "org_repo@release_v1").mkdir()
        (store / "org_repo@release_v1" / "old.go").write_text("stale")
        (cache / "org_repo@release_v1.tar.gz").write_bytes(
            _targz(files={"old.go": "stale"}))
        blobs = iter([_targz(files={"v1.go": "one"}),
                      _targz(files={"v2.go": "two"})])
        monkeypatch.setattr(cs, "fetch", lambda url, **kw: next(blobs))

        d1, s1 = cs.acquire(_branch_pin(), str(store), str(cache))
        d2, s2 = cs.acquire(_branch_pin(), str(store), str(cache))
        assert (s1, s2) == ("ok", "ok")
        assert d1 != d2 and d1.startswith("org_repo@release_v1@")
        assert (store / d1 / "v1.go").exists()
        assert (store / d2 / "v2.go").exists()
        # the first build's tree is untouched by the second fetch
        assert not (store / d1 / "v2.go").exists()
        # nothing new written to the tarball cache
        assert sorted(os.listdir(cache)) == ["org_repo@release_v1.tar.gz"]

    def test_same_content_reuses_existing_store_dir(self, tmp_path, monkeypatch):
        store, cache = tmp_path / "store", tmp_path / "cache"
        store.mkdir()
        cache.mkdir()
        blob = _targz(files={"v1.go": "one"})
        dest = f"org_repo@release_v1@{hashlib.sha256(blob).hexdigest()[:16]}"
        (store / dest).mkdir()
        (store / dest / "marker").write_text("pre-existing")
        monkeypatch.setattr(cs, "fetch", lambda url, **kw: blob)
        assert cs.acquire(_branch_pin(), str(store), str(cache)) == (dest, "ok")
        # not re-extracted: the existing (complete) tree stays as it was
        assert (store / dest / "marker").exists()

    def test_branch_head_stored_under_its_commit(self, tmp_path, monkeypatch):
        store, cache = tmp_path / "store", tmp_path / "cache"
        store.mkdir()
        cache.mkdir()
        sha = "a" * 40
        monkeypatch.setattr(cs, "fetch",
                            lambda url, **kw: _targz(files={"v.go": "x"}, commit=sha))
        dest, st = cs.acquire(_branch_pin(), str(store), str(cache))
        assert (dest, st) == (f"org_repo@{sha}", "ok")
        # an exact pin of the same commit shares that dir (no second copy)
        exact = sml.Pin("sub", "org/repo", sha, True,
                        f"https://github.com/org/repo/archive/{sha}.tar.gz")
        assert cs.acquire(exact, str(store), str(cache)) == (dest, "ok-cached")

    def test_branch_fetch_failure_reported(self, tmp_path, monkeypatch):
        def boom(url, **kw):
            raise OSError("down")
        monkeypatch.setattr(cs, "fetch", boom)
        assert cs.acquire(_branch_pin(), str(tmp_path), str(tmp_path)) == (
            "org_repo@release_v1", "failed:OSError")


class TestArchiveCommit:
    def test_reads_pax_comment(self):
        assert cs.archive_commit(_targz(files={"f": "x"}, commit="b" * 40)) == "b" * 40

    def test_non_sha_comment_ignored(self):
        assert cs.archive_commit(_targz(files={"f": "x"}, commit="hello")) == ""

    def test_not_a_tarball(self):
        assert cs.archive_commit(b"not gzip") == ""


# ------------------------------------------------------------- main() paths
def _run_main(tmp_path, monkeypatch, gm, blob):
    stage = tmp_path / "stage"
    git = stage / "git" / "my-comp"
    git.mkdir(parents=True)
    (stage / "meta").mkdir()
    (git / ".gitmodules").write_text(gm)
    store = tmp_path / "store"
    monkeypatch.setattr(sys, "argv", [
        "collect-submodules.py", str(stage), "--store", str(store),
        "--max-depth", "1"])
    monkeypatch.setenv("CASKET_SUBMODULE_STORE", str(store))
    monkeypatch.setenv("CASKET_SUBMODULE_CACHE", str(tmp_path / "cache"))
    monkeypatch.setenv("GITHUB_TOKEN", "fake")
    monkeypatch.setattr(cs, "fetch", lambda url, **kw: blob)
    return stage, git, store


class TestMainSafety:
    def test_dotdot_path_never_reaches_the_filesystem(self, tmp_path, monkeypatch):
        gm = ('[submodule "x"]\n\tpath = ../../../outside\n'
              '\turl = https://github.com/org/x.git\n\tbranch = main\n')
        stage, _git, _store = _run_main(tmp_path, monkeypatch, gm,
                                        _targz(files={"f": "x"}))
        assert cs.main() == 0
        assert not (tmp_path / "outside").exists()
        unc = (stage / "meta" / "SUBMODULES-uncovered.txt").read_text()
        assert "unsafe-path" in unc

    def test_symlinked_parent_redirect_is_refused(self, tmp_path, monkeypatch):
        gm = ('[submodule "x"]\n\tpath = lnk/child\n'
              '\turl = https://github.com/org/x.git\n\tbranch = main\n')
        stage, git, _store = _run_main(tmp_path, monkeypatch, gm,
                                       _targz(files={"f": "x"}))
        outside = tmp_path / "outside"
        (outside / "child").mkdir(parents=True)
        os.symlink(outside, git / "lnk")
        assert cs.main() == 0
        assert os.listdir(outside / "child") == []
        unc = (stage / "meta" / "SUBMODULES-uncovered.txt").read_text()
        assert "my-comp\tlnk/child\thttps://github.com/org/x/archive/main.tar.gz" \
               "\tunsafe-path" in unc
        # the row is not reported as landed just because the archive was fetched
        tsv = (stage / "meta" / "SUBMODULES.tsv").read_text()
        assert "my-comp\tlnk/child\torg/x\tmain\t0\tunsafe-path\n" in tsv
        assert "# submodules that did NOT land (1/1)" in unc

    def test_branch_head_linked_from_content_addressed_dir(self, tmp_path,
                                                           monkeypatch):
        gm = ('[submodule "child"]\n\tpath = child\n'
              '\turl = https://github.com/org/child.git\n\tbranch = main\n')
        blob = _targz(files={"main.go": "package main"})
        _stage, git, store = _run_main(tmp_path, monkeypatch, gm, blob)
        (git / "child").mkdir()
        assert cs.main() == 0
        dest = f"org_child@main@{hashlib.sha256(blob).hexdigest()[:16]}"
        assert os.path.samefile(git / "child" / "main.go",
                                store / dest / "main.go")
