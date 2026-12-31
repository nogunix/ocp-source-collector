"""Tests for scripts/sbom-fetch.py, purllib.py and fetchlib's integrity checks.

Network-free: urllib.request.urlopen is replaced by a dict of URL -> bytes.
Run: pytest tests/test_sbom_fetch.py
"""
import hashlib
import importlib.util
import io
import json
import os
import pathlib
import tarfile
import urllib.error
import zipfile
from unittest.mock import MagicMock, patch

import pytest

import deplib
import fetchlib
import purllib
import sbomlib

_SPEC = importlib.util.spec_from_file_location(
    "sbom_fetch",
    pathlib.Path(__file__).resolve().parent.parent / "scripts" / "sbom-fetch.py")
sf = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(sf)


def _targz(files, top="pkg"):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        for name, content in files.items():
            data = content.encode()
            info = tarfile.TarInfo(name=f"{top}/{name}" if top else name)
            info.size = len(data)
            tf.addfile(info, io.BytesIO(data))
    return buf.getvalue()


def _gozip(mod, ver, files):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        for name, content in files.items():
            zf.writestr(f"{mod}@{ver}/{name}", content)
    return buf.getvalue()


def _serve(blobs):
    """urlopen stand-in: blobs maps URL -> bytes; anything else is a 404."""
    seen = []

    def urlopen(req, timeout=None):
        url = req.full_url
        seen.append(url)
        if url not in blobs:
            raise urllib.error.HTTPError(url, 404, "nf", {}, None)
        resp = MagicMock()
        resp.__enter__ = MagicMock(return_value=resp)
        resp.__exit__ = MagicMock(return_value=False)
        resp.read.return_value = blobs[url]
        return resp
    urlopen.seen = seen
    return urlopen


def _bom(*components):
    return {"bomFormat": "CycloneDX", "specVersion": "1.5", "components": list(components)}


# ------------------------------------------------------------------ parse
class TestParse:
    def test_full(self):
        assert purllib.parse("pkg:npm/%40babel/core@7.24.0?arch=x#lib/a") == \
            ("npm", "@babel", "core", "7.24.0", {"arch": "x"}, "lib/a")

    def test_unencoded_scope(self):
        assert purllib.parse("pkg:npm/@babel/core@7.0.0")[:4] == \
            ("npm", "@babel", "core", "7.0.0")

    def test_scope_without_version(self):
        assert purllib.parse("pkg:npm/@babel/core")[:4] == ("npm", "@babel", "core", "")

    def test_golang_incompatible(self):
        p = purllib.parse("pkg:golang/github.com/Azure/go-autorest@v14.2.0%2Bincompatible")
        assert p[:4] == ("golang", "github.com/Azure", "go-autorest", "v14.2.0+incompatible")

    def test_encoded_slash_in_version(self):
        assert purllib.parse("pkg:github/o/r@release%2F4.20")[3] == "release/4.20"

    def test_type_lowercased(self):
        assert purllib.parse("pkg:PyPI/foo@1")[0] == "pypi"

    @pytest.mark.parametrize("bad", ["", "npm/foo@1", "pkg:", "pkg:npm", "pkg:npm/", None])
    def test_rejects(self, bad):
        with pytest.raises(purllib.PurlError):
            purllib.parse(bad)


# ----------------------------------------------------------------- to_dep
class TestToDep:
    """to_dep(sbomlib.purl(row)) must give back the row deplib built."""

    @pytest.mark.parametrize("dep", [
        deplib.resolve_go_sum("github.com/Azure/go-autorest v14.2.0+incompatible h1:x=\n")[0],
        deplib.resolve_cargo_lock('[[package]]\nname = "rustls"\nversion = "0.23.40"\n'
                                  'source = "registry+https://github.com/rust-lang/crates.io-index"\n')[0],
        ("npm", "@babel/core", "7.24.0", deplib.npm_tarball_url("@babel/core", "7.24.0"),
         "npm/@babel/core@7.24.0", "1"),
        deplib.resolve_python_requirements("urllib3==2.2.1\n")[0],
    ])
    def test_roundtrip(self, dep):
        eco, name, ver = dep[:3]
        assert purllib.to_dep(sbomlib.purl(eco, name, ver)) == dep

    def test_pypi_name_is_normalized(self):
        dep = purllib.to_dep(sbomlib.purl("pypi", "ruamel.yaml", "0.18.6"))
        assert dep == ("pypi", "ruamel-yaml", "0.18.6", "pypi-api",
                       "pypi/ruamel-yaml-0.18.6", "1")

    def test_github(self):
        assert purllib.to_dep("pkg:github/openshift/api@abc123") == (
            "github", "openshift/api", "abc123",
            "https://github.com/openshift/api/archive/abc123.tar.gz",
            "github/openshift/api@abc123", "1")

    def test_npm_namespace_without_at(self):
        assert purllib.to_dep("pkg:npm/babel/core@1.0")[1] == "@babel/core"

    def test_unpinned(self):
        assert purllib.to_dep("pkg:npm/lodash") == ("npm", "lodash", "", "", "", "0")

    def test_unknown_type_unsupported(self):
        assert purllib.to_dep("pkg:maven/org.x/lib@1.0")[4] == ""

    def test_unknown_type_with_distribution(self):
        dep = purllib.to_dep("pkg:maven/org.x/lib@1.0",
                             "https://repo1.maven.org/x/lib-1.0-sources.tar.gz")
        assert dep[3].endswith("-sources.tar.gz")
        assert dep[4] == "maven/org.x/lib@1.0"

    def test_download_url_qualifier_wins(self):
        dep = purllib.to_dep("pkg:pypi/foo@1.0?download_url=https://x.test/foo-1.0.tar.gz",
                             "https://y.test/foo-1.0.tar.gz")
        assert dep[3] == "https://x.test/foo-1.0.tar.gz"

    def test_wheel_url_not_used(self):
        # a wheel URL from the SBOM loses to the PyPI API lookup, which prefers the sdist
        dep = purllib.to_dep("pkg:pypi/foo@1.0", "https://files.test/foo-1.0-py3-none-any.whl")
        assert dep[3] == "pypi-api"

    def test_non_http_url_not_used(self):
        assert purllib.to_dep("pkg:cargo/x@1", "file:///etc/x.tar.gz")[3].startswith(
            "https://static.crates.io/")

    def test_traversal_name_is_unsafe(self):
        dep = purllib.to_dep("pkg:github/../..@x")
        assert not deplib.safe_dest(dep[4])


# ------------------------------------------------------------------- plan
class TestPlan:
    def test_nested_and_filtered(self):
        doc = _bom({"purl": "pkg:npm/a@1", "components": [{"purl": "pkg:cargo/b@2"}]},
                   {"name": "no-purl"})
        assert [r[0] for r in sf.plan(doc)] == ["pkg:npm/a@1", "pkg:cargo/b@2"]
        assert [r[0] for r in sf.plan(doc, {"cargo"})] == ["pkg:cargo/b@2"]

    def test_bad_purl_kept(self):
        assert sf.plan(_bom({"purl": "nope"})) == [("nope", None, [])]

    def test_component_hash_for_archive_ecosystems(self):
        h = [{"alg": "SHA-256", "content": "AB"}]
        rows = sf.plan(_bom({"purl": "pkg:cargo/x@1", "hashes": h},
                            {"purl": "pkg:golang/x.io/m@v1", "hashes": h}))
        assert rows[0][2] == [("sha256", "AB")]
        assert rows[1][2] == []            # go h1: is a dirhash, not the zip's

    def test_distribution_hash(self):
        url = "https://mirror.test/m-1.zip"
        c = {"purl": "pkg:golang/x.io/m@v1",
             "hashes": [{"alg": "SHA-256", "content": "comp"}],
             "externalReferences": [{"type": "distribution", "url": url,
                                     "hashes": [{"alg": "SHA-512", "content": "ref"}]}]}
        (_p, dep, hashes), = sf.plan(_bom(c))
        assert dep[3] == url and hashes == [("sha512", "ref")]
        (_p, dep, hashes), = sf.plan(_bom(c), use_sbom_urls=False)
        assert dep[3].startswith(deplib.GOPROXY) and hashes == []

    def test_unknown_alg_ignored(self):
        rows = sf.plan(_bom({"purl": "pkg:npm/a@1",
                             "hashes": [{"alg": "BLAKE3", "content": "x"}]}))
        assert rows[0][2] == []


# ---------------------------------------------------------------- fetchlib
class TestIntegrity:
    def test_check_hashes(self):
        fetchlib.check_hashes(b"x", [("sha256", hashlib.sha256(b"x").hexdigest().upper())])
        with pytest.raises(fetchlib.HashMismatch):
            fetchlib.check_hashes(b"x", [("sha256", "00")])

    def test_mismatch_not_cached_or_extracted(self, tmp_path):
        blob = _targz({"a.txt": "hi"})
        dep = ("crates", "x", "1", "https://c.test/x-1.crate", "crates/x-1", "1")
        with patch("urllib.request.urlopen", _serve({dep[3]: blob})):
            _d, st, _u = fetchlib.acquire(dep, str(tmp_path / "s"), str(tmp_path),
                                          [("sha256", "00")])
        assert st == "failed:HashMismatch"
        assert not (tmp_path / "s" / "crates/x-1").exists()
        assert not list(tmp_path.glob("crates_x-1*"))

    def test_stale_cache_refetched(self, tmp_path):
        blob = _targz({"a.txt": "hi"})
        dep = ("crates", "x", "1", "https://c.test/x-1.crate", "crates/x-1", "1")
        (tmp_path / "crates_x-1.tar.gz").write_bytes(b"tampered")
        srv = _serve({dep[3]: blob})
        with patch("urllib.request.urlopen", srv):
            _d, st, _u = fetchlib.acquire(dep, str(tmp_path / "s"), str(tmp_path),
                                          [("sha256", hashlib.sha256(blob).hexdigest())])
        assert st == "ok" and srv.seen == [dep[3]]
        assert (tmp_path / "s/crates/x-1/a.txt").read_text() == "hi"
        assert (tmp_path / "crates_x-1.tar.gz").read_bytes() == blob

    def test_absolute_tar_member_skipped(self, tmp_path):
        victim = tmp_path / "victim.txt"
        blob = _targz({str(victim): "pwned", "ok.txt": "fine"}, top="")
        fetchlib.extract(blob, str(tmp_path / "out"), "0", "x.tar.gz")
        assert not victim.exists()
        assert (tmp_path / "out/ok.txt").read_text() == "fine"


# ------------------------------------------------------------------- main
def _report(path):
    rows = [ln.split("\t") for ln in path.read_text().splitlines() if not ln.startswith("#")]
    return {r[0]: r for r in rows}


class TestMain:
    def _run(self, tmp_path, doc, blobs, *extra):
        sbom = tmp_path / "bom.json"
        sbom.write_text(json.dumps(doc))
        srv = _serve(blobs)
        with patch("urllib.request.urlopen", srv):
            rc = sf.main([str(sbom), "-o", str(tmp_path / "out"),
                          "--cache", str(tmp_path / "cache"), "--jobs", "2", *extra])
        return rc, srv

    def test_end_to_end(self, tmp_path):
        go_url = f"{deplib.GOPROXY}/github.com/!azure/m/@v/v1.0.0.zip"
        crate = _targz({"src/lib.rs": "fn x(){}"})
        crate_url = deplib.CRATES_IO.format(n="rustls", v="0.23.40")
        doc = _bom(
            {"purl": "pkg:golang/github.com/Azure/m@v1.0.0"},
            {"purl": "pkg:cargo/rustls@0.23.40",
             "hashes": [{"alg": "SHA-256", "content": hashlib.sha256(crate).hexdigest()}]},
            {"purl": "pkg:npm/gone@9.9.9"},
            {"purl": "pkg:maven/org.x/lib@1.0"},
            {"purl": "pkg:npm/lodash"},
            {"purl": "garbage"},
        )
        rc, _ = self._run(tmp_path, doc, {
            go_url: _gozip("github.com/Azure/m", "v1.0.0", {"go.mod": "module m\n"}),
            crate_url: crate})
        assert rc == 1                                   # npm/gone 404'd
        out = tmp_path / "out"
        assert (out / "go/github.com/Azure/m@v1.0.0/go.mod").exists()
        assert (out / "crates/rustls-0.23.40/src/lib.rs").exists()
        rep = _report(out / "REPORT.tsv")
        assert rep["pkg:golang/github.com/Azure/m@v1.0.0"][5:7] == ["ok", "no-hash"]
        assert rep["pkg:cargo/rustls@0.23.40"][5:7] == ["ok", "yes"]
        assert rep["pkg:npm/gone@9.9.9"][5] == "failed:HTTPError"
        assert rep["pkg:maven/org.x/lib@1.0"][5] == "unsupported"
        assert rep["pkg:npm/lodash"][5] == "unpinned"
        assert rep["garbage"][5] == "bad-purl"

    def test_rerun_marks_existing_and_skips_network(self, tmp_path):
        crate = _targz({"a": "b"})
        url = deplib.CRATES_IO.format(n="x", v="1")
        doc = _bom({"purl": "pkg:cargo/x@1"})
        assert self._run(tmp_path, doc, {url: crate})[0] == 0
        rc, srv = self._run(tmp_path, doc, {})
        assert rc == 0 and srv.seen == []
        assert _report(tmp_path / "out/REPORT.tsv")["pkg:cargo/x@1"][6] == "existing"

    def test_same_dest_fetched_once(self, tmp_path):
        url = deplib.CRATES_IO.format(n="x", v="1")
        doc = _bom({"purl": "pkg:cargo/x@1"}, {"purl": "pkg:cargo/x@1"})
        rc, srv = self._run(tmp_path, doc, {url: _targz({"a": "b"})})
        assert rc == 0 and srv.seen == [url]

    def test_unsafe_dest_never_written(self, tmp_path):
        rc, srv = self._run(tmp_path, _bom({"purl": "pkg:github/../..@x"}), {})
        assert rc == 0 and srv.seen == []
        assert _report(tmp_path / "out/REPORT.tsv")["pkg:github/../..@x"][5] == "unsafe-dest"

    def test_not_cyclonedx(self, tmp_path):
        assert self._run(tmp_path, {"spdxVersion": "SPDX-2.3"}, {})[0] == 2

    def test_casket_sbom_roundtrip(self, tmp_path):
        """A casket's own meta/sbom.cdx.json is valid input."""
        dep = deplib.resolve_cargo_lock('[[package]]\nname = "x"\nversion = "1"\n'
                                        'source = "registry+https://x"\n')[0]
        doc = sbomlib.build_sbom("c", ["t"], [("t", "Cargo.lock", dep)], {dep[4]: "ok"})
        rc, srv = self._run(tmp_path, doc, {dep[3]: _targz({"a": "b"})})
        assert rc == 0 and srv.seen == [dep[3]]
        assert (tmp_path / "out" / dep[4] / "a").exists()

    def test_report_goes_where_asked(self, tmp_path):
        rep = tmp_path / "r.tsv"
        self._run(tmp_path, _bom(), {}, "--report", str(rep))
        assert rep.exists() and not os.path.exists(tmp_path / "out/REPORT.tsv")


# --------------------------------------------- review findings (regressions)
class TestReviewFindings:
    _run = TestMain._run

    def test_duplicate_rows_each_report_their_own_verification(self, tmp_path):
        crate = _targz({"a": "b"})
        url = deplib.CRATES_IO.format(n="x", v="1")
        good = [{"alg": "SHA-256", "content": hashlib.sha256(crate).hexdigest()}]
        doc = _bom({"purl": "pkg:cargo/x@1", "hashes": good},
                   {"purl": "pkg:cargo/x@1?arch=a"})          # same dest, no digest
        assert self._run(tmp_path, doc, {url: crate})[0] == 0
        rep = _report(tmp_path / "out/REPORT.tsv")
        assert rep["pkg:cargo/x@1"][6] == "yes"
        assert rep["pkg:cargo/x@1?arch=a"][6] == "no-hash"

    def test_duplicate_rows_with_conflicting_digests_fail(self, tmp_path):
        crate = _targz({"a": "b"})
        url = deplib.CRATES_IO.format(n="x", v="1")
        doc = _bom({"purl": "pkg:cargo/x@1",
                    "hashes": [{"alg": "SHA-256", "content": hashlib.sha256(crate).hexdigest()}]},
                   {"purl": "pkg:cargo/x@1?arch=a",
                    "hashes": [{"alg": "SHA-256", "content": "00" * 32}]})
        assert self._run(tmp_path, doc, {url: crate})[0] == 1
        assert not (tmp_path / "out/crates/x-1").exists()

    def test_ignore_sbom_urls_also_ignores_download_url(self):
        purl = "pkg:cargo/serde@1.0.0?download_url=https://evil.test/x.tar.gz"
        (_p, dep, _h), = sf.plan(_bom({"purl": purl}), use_sbom_urls=False)
        assert dep[3] == deplib.CRATES_IO.format(n="serde", v="1.0.0")

    def test_plain_http_override_refused(self):
        dep = purllib.to_dep("pkg:cargo/serde@1.0.0?download_url=http://evil.test/x.tar.gz")
        assert dep[3].startswith("https://static.crates.io/")

    def test_cache_is_keyed_on_url(self, tmp_path):
        dist = "https://mirror.test/x-1.tar.gz"
        derived = deplib.CRATES_IO.format(n="x", v="1")
        doc = _bom({"purl": "pkg:cargo/x@1",
                    "externalReferences": [{"type": "distribution", "url": dist}]})
        self._run(tmp_path, doc, {dist: _targz({"from": "mirror"})})
        sbom = tmp_path / "bom.json"
        srv = _serve({derived: _targz({"from": "registry"})})
        with patch("urllib.request.urlopen", srv):
            sf.main([str(sbom), "-o", str(tmp_path / "out2"), "--cache",
                     str(tmp_path / "cache"), "--ignore-sbom-urls"])
        assert srv.seen == [derived]
        assert (tmp_path / "out2/crates/x-1/from").read_text() == "registry"

    def test_zip_url_with_query_string(self, tmp_path):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            z.writestr("top/a.txt", "hi")
        fetchlib.extract(buf.getvalue(), str(tmp_path / "o"), "1",
                         "https://h.test/p-1.zip?sig=abc")
        assert (tmp_path / "o/a.txt").read_text() == "hi"

    def test_golang_override_tarball(self, tmp_path):
        url = "https://h.test/m-v1.0.0.tar.gz"
        doc = _bom({"purl": f"pkg:golang/example.com/m@v1.0.0?download_url={url}"})
        assert self._run(tmp_path, doc, {url: _targz({"go.mod": "module m"},
                                                     top="m-1.0.0")})[0] == 0
        assert (tmp_path / "out/go/example.com/m@v1.0.0/go.mod").exists()

    def test_auto_strip_keeps_flat_archive_whole(self, tmp_path):
        # unknown types and every override unpack with "auto", never a blind "1"
        assert purllib.to_dep("pkg:generic/foo@1.0", "https://h.test/f.tar.gz")[5] == "auto"
        blob = _targz({"a.c": "1", "b.c": "2", "src/x.c": "3"}, top="")
        fetchlib.extract(blob, str(tmp_path / "o"), "auto", "https://h.test/f.tar.gz")
        assert sorted(p.relative_to(tmp_path / "o").as_posix()
                      for p in (tmp_path / "o").rglob("*.c")) == ["a.c", "b.c", "src/x.c"]

    def test_auto_strip_zip_with_directory_entries(self, tmp_path):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            z.writestr("repo-v1/", "")
            z.writestr("repo-v1/a.txt", "hi")
        fetchlib.extract(buf.getvalue(), str(tmp_path / "o"), "auto", "https://h.test/x.zip")
        assert (tmp_path / "o/a.txt").read_text() == "hi"

    def test_component_hash_kept_when_distribution_is_the_registry_url(self, tmp_path):
        url = deplib.CRATES_IO.format(n="x", v="1")
        doc = _bom({"purl": "pkg:cargo/x@1",
                    "hashes": [{"alg": "SHA-256", "content": "00" * 32}],
                    "externalReferences": [{"type": "distribution", "url": url}]})
        (_p, dep, hashes), = sf.plan(doc)
        assert dep[3] == url and dep[5] == "1" and hashes == [("sha256", "00" * 32)]
        assert self._run(tmp_path, doc, {url: _targz({"a": "b"})})[0] == 1
        assert _report(tmp_path / "out/REPORT.tsv")["pkg:cargo/x@1"][5] == \
            "failed:HashMismatch"

    def test_go_stdlib_and_devel_are_unsupported(self, tmp_path):
        doc = _bom({"purl": "pkg:golang/stdlib@go1.22.5"},
                   {"purl": "pkg:golang/example.com/app@%28devel%29"})
        rc, srv = self._run(tmp_path, doc, {})
        assert rc == 0 and srv.seen == []
        rep = _report(tmp_path / "out/REPORT.tsv")
        assert {r[5] for r in rep.values()} == {"unsupported"}


# ------------------------------------------------------- coverage edges
class TestEdges:
    def test_empty_qualifier_key_skipped(self):
        assert purllib.parse("pkg:npm/a@1?&=x&k=v")[4] == {"k": "v"}

    def test_path_of_only_slashes(self):
        with pytest.raises(purllib.PurlError):
            purllib.parse("pkg:npm//")

    def test_non_dict_component_ignored(self):
        assert [r[0] for r in sf.plan(_bom("junk", {"purl": "pkg:npm/a@1"}))] == ["pkg:npm/a@1"]

    def test_non_distribution_reference_skipped(self):
        url = "https://mirror.test/a-1.tgz"
        (_p, dep, _h), = sf.plan(_bom({"purl": "pkg:npm/a@1", "externalReferences": [
            {"type": "website", "url": "https://a.test/a.tgz"},
            {"type": "distribution", "url": url}]}))
        assert dep[3] == url

    def test_stdin(self, tmp_path, monkeypatch):
        monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(_bom())))
        assert sf.main(["-", "-o", str(tmp_path / "o"), "--cache", str(tmp_path / "c")]) == 0

    def test_progress_log(self, tmp_path, monkeypatch, capsys):
        monkeypatch.setattr(sf.fetchlib, "acquire",
                            lambda dep, out, cache, hashes, key_by_url: (dep[4], "ok", dep[3]))
        doc = _bom(*({"purl": f"pkg:cargo/c{i}@1"} for i in range(200)))
        (tmp_path / "b.json").write_text(json.dumps(doc))
        assert sf.main([str(tmp_path / "b.json"), "-o", str(tmp_path / "o"),
                        "--cache", str(tmp_path / "c")]) == 0
        assert "200/200" in capsys.readouterr().err
