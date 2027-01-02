"""Tests for the one-off scripts/sbom-probe.py (issue #53). Network-free."""
import base64
import importlib.util
import json
import pathlib

_SPEC = importlib.util.spec_from_file_location(
    "sbom_probe", pathlib.Path(__file__).resolve().parent.parent / "scripts" / "sbom-probe.py")
sp = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(sp)

SHA = "a" * 40
REPO = "https://github.com/openshift/foo"
CDX = {"bomFormat": "CycloneDX", "components": [
    {"purl": "pkg:golang/github.com/x/y@v1"}, {"purl": "pkg:golang/github.com/z/z@v2"},
    {"purl": "pkg:rpm/redhat/bash@5.1"},
    {"externalReferences": [{"type": "vcs", "url": f"git+{REPO}.git@{SHA}"}]}]}
SLSA = {"predicate": {"materials": [{"uri": f"git+{REPO}.git", "digest": {"sha1": SHA}}]}}


def test_facts_and_named():
    is_sbom, types, commits = sp.facts([CDX])
    assert is_sbom and types == {"golang": 2, "rpm": 1}
    assert commits == {("github.com/openshift/foo", SHA)}
    dsse = {"payload": base64.b64encode(json.dumps(SLSA).encode()).decode()}
    assert sp.facts([sp.unwrap(dsse)])[2] == commits
    assert sp.named(SHA, REPO, commits) == "yes"
    assert sp.named(SHA, "https://github.com/other/x", commits) == "no"
    assert sp.named("v1.0", REPO, commits) == "n/a"


def test_read_spec(tmp_path):
    (tmp_path / "images.tsv").write_text("foo\tq.io/art\tsha256:1\n")
    (tmp_path / "commits.tsv").write_text(f"foo\t{REPO}\t{SHA}\n")
    assert sp.read_spec(f"p={tmp_path}") == [("p", "foo", "q.io/art@sha256:1", REPO, SHA)]
    op = tmp_path / "op.tsv"
    op.write_text(f"c\tr.io/i@sha256:2\t{REPO}\tv1\t1.0\td:upstream-tag\n")
    assert sp.read_spec(f"o={op}") == [("o", "c", "r.io/i@sha256:2", REPO, "v1")]
    b = tmp_path / "b.tsv"
    b.write_text(f"r.io/ns/op@sha256:3\t{REPO}\t{SHA}\t1.0\n")
    assert sp.read_spec(f"b={b}") == [("b", "op", "r.io/ns/op@sha256:3", REPO, SHA)]


def test_probe_with_fake_registry(monkeypatch):
    index = {"manifests": [{"digest": "sha256:c", "platform": {"architecture": "amd64"}}]}
    store = {"docker://q.io/art@sha256:i": index}
    atts = {"q.io/art:sha256-c.sbom": [CDX], "q.io/art:sha256-i.att": [SLSA["predicate"]]}
    monkeypatch.setattr(sp, "skopeo", lambda *a: json.dumps(store[a[-1]]).encode())
    monkeypatch.setattr(sp, "attachment", lambda ref: atts.get(ref, []))
    r = sp.probe(("p", "foo", "q.io/art@sha256:i", REPO, SHA))
    assert (r["sbom"], r["purl_types"], r["sbom_commit"], r["att"], r["att_commit"]) == \
        ("yes", "golang:2,rpm:1", "yes", "yes", "yes")
    r = sp.probe(("p", "bar", "q.io/missing@sha256:x", REPO, "v1"))
    assert r["error"].startswith("KeyError")
    (line,) = sp.summary([dict(r, ref="v1", commits="1", error="")])
    assert "rescued=1/1" in line
