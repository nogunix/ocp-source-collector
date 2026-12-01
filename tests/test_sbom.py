"""Tests for issue #32: pnpm/uv/Pipfile lockfiles, poetry non-PyPI sources,
vendored-tree inventory, and the CycloneDX SBOM (meta/sbom.cdx.json).

Network-free: collect-deps' fetch step is stubbed out.
"""
import importlib.util
import json
import pathlib

import deplib
import sbomlib

_SPEC = importlib.util.spec_from_file_location(
    "collect_deps",
    pathlib.Path(__file__).resolve().parent.parent / "scripts" / "collect-deps.py")
cd = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(cd)


def _nv(deps):
    return {(d[1], d[2]) for d in deps}


# ------------------------------------------------------------------- pnpm
PNPM_V5 = """\
lockfileVersion: 5.4

specifiers:
  lodash: ^4.17.21

dependencies:
  lodash: 4.17.21

packages:

  /lodash/4.17.21:
    resolution: {integrity: sha512-v2kDE}
    dev: false

  /@babel/core/7.24.0_supports-color@8.1.1:
    resolution: {integrity: sha512-abc}

  /local-thing/link:../local:
    resolution: {directory: ../local, type: directory}
"""

PNPM_V6 = """\
lockfileVersion: '6.0'

packages:

  /lodash@4.17.21:
    resolution: {integrity: sha512-v2kDE}

  /@types/react@18.2.0(@types/prop-types@15.7.5):
    resolution: {integrity: sha512-x}

  /tarred@1.0.0:
    resolution: {tarball: https://example.com/tarred-1.0.0.tgz}
"""

PNPM_V9 = """\
lockfileVersion: '9.0'

importers:
  .:
    dependencies:
      lodash:
        specifier: ^4.17.21
        version: 4.17.21

packages:

  '@babel/core@7.24.0':
    resolution: {integrity: sha512-abc}
    engines: {node: '>=6.9.0'}

  lodash@4.17.21:
    resolution:
      integrity: sha512-v2kDE

  gitdep@https://codeload.github.com/o/r/tar.gz/abc:
    resolution: {tarball: https://codeload.github.com/o/r/tar.gz/abc}
    version: 1.0.0

snapshots:

  '@babel/core@7.24.0(supports-color@8.1.1)':
    dependencies:
      debug: 4.3.4
"""


def test_pnpm_v5():
    deps = deplib.resolve_pnpm_lock(PNPM_V5)
    assert _nv(deps) == {("lodash", "4.17.21"), ("@babel/core", "7.24.0")}
    babel = next(d for d in deps if d[1] == "@babel/core")
    assert babel[3] == "https://registry.npmjs.org/@babel/core/-/core-7.24.0.tgz"
    assert babel[4] == "npm/@babel/core@7.24.0"


def test_pnpm_v6_strips_peer_suffix_and_keeps_tarball():
    deps = {d[1]: d for d in deplib.resolve_pnpm_lock(PNPM_V6)}
    assert deps["@types/react"][2] == "18.2.0"
    assert deps["tarred"][3] == "https://example.com/tarred-1.0.0.tgz"


def test_pnpm_v9_quoted_keys_and_snapshots_ignored():
    deps = deplib.resolve_pnpm_lock(PNPM_V9)
    names = [d[1] for d in deps]
    assert names.count("@babel/core") == 1          # snapshots: not double-counted
    assert ("lodash", "4.17.21") in _nv(deps)
    git = next(d for d in deps if d[1] == "gitdep")
    assert git[3].startswith("https://codeload.github.com/")


def test_pnpm_routed_by_scan_tree(tmp_path):
    (tmp_path / "pnpm-lock.yaml").write_text(PNPM_V9)
    rows = list(deplib.scan_tree(str(tmp_path)))
    assert {r[0] for r in rows} == {"pnpm-lock.yaml"}


# --------------------------------------------------------------------- uv
UV_LOCK = """\
version = 1
requires-python = ">=3.11"

[[package]]
name = "myproj"
version = "0.1.0"
source = { editable = "." }
dependencies = [
    { name = "urllib3" },
]

[[package]]
name = "urllib3"
version = "2.2.1"
source = { registry = "https://pypi.org/simple" }
sdist = { url = "https://files.pythonhosted.org/packages/7a/50/urllib3-2.2.1.tar.gz", hash = "sha256:d0", size = 291 }
wheels = [
    { url = "https://files.pythonhosted.org/packages/a2/73/urllib3-2.2.1-py3-none-any.whl", hash = "sha256:45" },
]

[[package]]
name = "wheelonly"
version = "1.0"
source = { registry = "https://pypi.org/simple" }

[[package]]
name = "fromgit"
version = "0.3.0"
source = { git = "https://github.com/org/fromgit?rev=main#0123456789abcdef0123" }
"""


def test_uv_lock():
    deps = {d[1]: d for d in deplib.resolve_uv_lock(UV_LOCK)}
    assert "myproj" not in deps                     # the editable root itself
    assert deps["urllib3"][3].endswith("urllib3-2.2.1.tar.gz")
    assert deps["urllib3"][4] == "pypi/urllib3-2.2.1"
    assert deps["wheelonly"][3] == "pypi-api"
    assert deps["fromgit"][3] == "https://github.com/org/fromgit/archive/0123456789abcdef0123.tar.gz"
    assert deps["fromgit"][4] == "pypi/fromgit-g0123456789ab"


# ----------------------------------------------------------- Pipfile.lock
PIPFILE_LOCK = json.dumps({
    "_meta": {"hash": {"sha256": "x"}},
    "default": {
        "requests": {"hashes": [], "version": "==2.31.0"},
        "local": {"path": ".", "editable": True},
        "gitpkg": {"git": "https://github.com/o/gitpkg.git", "ref": "abcdef1234567890"},
    },
    "develop": {"pytest": {"version": "==8.0.0"}},
})


def test_pipfile_lock_default_only():
    deps = {d[1]: d for d in deplib.resolve_pipfile_lock(PIPFILE_LOCK)}
    assert set(deps) == {"requests", "gitpkg"}
    assert deps["requests"][2] == "2.31.0"
    assert deps["gitpkg"][3] == "https://github.com/o/gitpkg/archive/abcdef1234567890.tar.gz"


def test_pipfile_lock_malformed():
    assert deplib.resolve_pipfile_lock("{not json") == []
    assert deplib.resolve_pipfile_lock("[]") == []


# ------------------------------------------------------- poetry sources
POETRY_LOCK = """\
[[package]]
name = "requests"
version = "2.31.0"
description = "HTTP"

[package.dependencies]
urllib3 = ">=1.21.1,<3"

[[package]]
name = "mylib"
version = "0.1.0"

[package.source]
type = "directory"
url = "../mylib"

[[package]]
name = "forked"
version = "1.2.3"

[package.source]
type = "git"
url = "https://github.com/org/forked.git"
reference = "main"
resolved_reference = "fedcba9876543210fedcba"
"""


def test_poetry_non_pypi_sources():
    deps = {d[1]: d for d in deplib.resolve_poetry_lock(POETRY_LOCK)}
    assert set(deps) == {"requests", "forked"}
    assert deps["requests"][3] == "pypi-api"
    assert deps["forked"][3] == "https://github.com/org/forked/archive/fedcba9876543210fedcba.tar.gz"


# -------------------------------------------------------------- vendored
MODULES_TXT = """\
# github.com/Azure/go-autorest v14.2.0+incompatible
## explicit
github.com/Azure/go-autorest
# golang.org/x/net v0.25.0
## explicit; go 1.18
golang.org/x/net/http2
# k8s.io/api v0.0.0 => ./staging/src/k8s.io/api
k8s.io/api/core/v1
# github.com/old/mod v1.0.0 => github.com/new/mod v1.1.0
# github.com/old/bare => github.com/new/bare v2.0.0
"""


def test_go_vendor_modules():
    deps = deplib.resolve_go_vendor_modules(MODULES_TXT)
    assert _nv(deps) == {("github.com/Azure/go-autorest", "v14.2.0+incompatible"),
                         ("golang.org/x/net", "v0.25.0"),
                         ("github.com/new/mod", "v1.1.0"),
                         ("github.com/new/bare", "v2.0.0")}
    assert all(d[3] == deplib.VENDORED and d[4] == "" for d in deps)


def test_scan_tree_vendored_default_skips(tmp_path):
    (tmp_path / "go.sum").write_text("golang.org/x/net v0.25.0 h1:a=\n")
    (tmp_path / "vendor").mkdir()
    (tmp_path / "vendor" / "modules.txt").write_text(MODULES_TXT)
    assert list(deplib.scan_tree(str(tmp_path))) == []


def test_scan_tree_vendored_go_inventory(tmp_path):
    (tmp_path / "go.sum").write_text("golang.org/x/net v0.20.0 h1:a=\n")
    (tmp_path / "vendor").mkdir()
    (tmp_path / "vendor" / "modules.txt").write_text(MODULES_TXT)
    rows = list(deplib.scan_tree(str(tmp_path), include_vendored=True))
    assert {r[0] for r in rows} == {"vendor/modules.txt"}
    # modules.txt's selected version, not go.sum's
    assert ("golang.org/x/net", "v0.25.0") in _nv(r[1] for r in rows)


def test_scan_tree_vendored_go_without_modules_txt(tmp_path):
    (tmp_path / "go.sum").write_text("golang.org/x/net v0.20.0 h1:a=\n")
    (tmp_path / "vendor").mkdir()
    assert list(deplib.scan_tree(str(tmp_path), include_vendored=True)) == []


def test_scan_tree_vendored_cargo_inventory(tmp_path):
    (tmp_path / "Cargo.lock").write_text(
        '[[package]]\nname = "rustls"\nversion = "0.23.40"\n'
        'source = "registry+https://github.com/rust-lang/crates.io-index"\n')
    (tmp_path / "vendor").mkdir()
    rows = list(deplib.scan_tree(str(tmp_path), include_vendored=True))
    assert rows == [("Cargo.lock", ("crates", "rustls", "0.23.40", deplib.VENDORED, "", "0"))]


# ------------------------------------------------------------------ purl
def test_purl_forms():
    assert sbomlib.purl("go", "github.com/Azure/go-autorest", "v14.2.0+incompatible") == \
        "pkg:golang/github.com/Azure/go-autorest@v14.2.0%2Bincompatible"
    assert sbomlib.purl("npm", "@babel/core", "7.24.0") == "pkg:npm/%40babel/core@7.24.0"
    assert sbomlib.purl("npm", "lodash", "4.17.21") == "pkg:npm/lodash@4.17.21"
    assert sbomlib.purl("pypi", "Ruamel.YAML_x", "0.18.6") == "pkg:pypi/ruamel-yaml-x@0.18.6"
    assert sbomlib.purl("crates", "rustls", "0.23.40") == "pkg:cargo/rustls@0.23.40"
    assert sbomlib.purl("pypi", "gitpkg", "-") == "pkg:pypi/gitpkg"


# ------------------------------------------------------------- build_sbom
ROWS = [
    ("comp-a", "go.sum", ("go", "golang.org/x/net", "v0.25.0",
                          "https://proxy.golang.org/golang.org/x/net/@v/v0.25.0.zip",
                          "go/golang.org/x/net@v0.25.0", "go")),
    ("comp-b", "vendor/modules.txt", ("go", "golang.org/x/net", "v0.25.0",
                                      deplib.VENDORED, "", "0")),
    ("comp-b", "package-lock.json", ("npm", "@babel/core", "7.24.0",
                                     "https://registry.npmjs.org/@babel/core/-/core-7.24.0.tgz",
                                     "npm/@babel/core@7.24.0", "1")),
]
STATUS = {"go/golang.org/x/net@v0.25.0": "ok", "npm/@babel/core@7.24.0": "failed:HTTPError"}


def test_build_sbom_shape():
    doc = sbomlib.build_sbom("ocp4.20.22", ["comp-a", "comp-b", "comp-c"], ROWS, STATUS)
    assert doc["bomFormat"] == "CycloneDX" and doc["specVersion"] == "1.5"
    assert doc["serialNumber"].startswith("urn:uuid:")
    assert "timestamp" not in doc["metadata"]
    apps = [c for c in doc["components"] if c["type"] == "application"]
    libs = {c["purl"]: c for c in doc["components"] if c["type"] == "library"}
    assert [a["name"] for a in apps] == ["comp-a", "comp-b", "comp-c"]
    # the same module in two trees is ONE component, both statuses kept
    net = libs["pkg:golang/golang.org/x/net@v0.25.0"]
    props = {(p["name"], p["value"]) for p in net["properties"]}
    assert ("casket:status", "ok") in props and ("casket:status", "vendored") in props
    assert ("casket:dir", "deps/go/golang.org/x/net@v0.25.0") in props
    assert ("casket:found-in", "git/comp-b/vendor/modules.txt") in props
    # a failed fetch still ships -> still listed
    assert "pkg:npm/%40babel/core@7.24.0" in libs
    deps = {d["ref"]: d["dependsOn"] for d in doc["dependencies"]}
    assert deps["tree:comp-b"] == sorted(["pkg:golang/golang.org/x/net@v0.25.0",
                                          "pkg:npm/%40babel/core@7.24.0"])
    assert deps["tree:comp-c"] == []
    assert deps["casket:ocp4.20.22"] == ["tree:comp-a", "tree:comp-b", "tree:comp-c"]
    # every dependsOn target exists
    refs = {c["bom-ref"] for c in doc["components"]}
    assert all(t in refs for d in doc["dependencies"] for t in d["dependsOn"])


def test_build_sbom_is_deterministic():
    a = sbomlib.build_sbom("x", ["comp-a", "comp-b"], ROWS, STATUS)
    b = sbomlib.build_sbom("x", ["comp-b", "comp-a"], list(reversed(ROWS)), STATUS)
    assert json.dumps(a) == json.dumps(b)
    c = sbomlib.build_sbom("x", [], ROWS, STATUS, timestamp="2026-12-01T00:00:00Z")
    assert c["metadata"]["timestamp"] == "2026-12-01T00:00:00Z"


# ------------------------------------------------------- collect-deps main
def test_sbom_name(monkeypatch):
    monkeypatch.delenv("CASKET_SBOM_NAME", raising=False)
    assert cd.sbom_name("/w/ocp4.20.22/50-out/stage") == "ocp4.20.22"
    assert cd.sbom_name("/srv/sources-ocp-4.20.22") == "sources-ocp-4.20.22"
    monkeypatch.setenv("CASKET_SBOM_NAME", "custom")
    assert cd.sbom_name("/w/x/50-out/stage") == "custom"


def test_main_vendored_rows_and_sbom(tmp_path, monkeypatch):
    stage = tmp_path / "ocp4.20.22" / "50-out" / "stage"
    vend = stage / "git" / "vendored-comp"
    (vend / "vendor").mkdir(parents=True)
    (vend / "go.sum").write_text("golang.org/x/net v0.20.0 h1:a=\n")
    (vend / "vendor" / "modules.txt").write_text("# golang.org/x/net v0.25.0\n")
    plain = stage / "git" / "npm-comp"
    plain.mkdir(parents=True)
    (plain / "pnpm-lock.yaml").write_text(PNPM_V6)
    (stage / "git" / "no-deps").mkdir()

    fetched = []

    def fake_acquire(dep, store, cache):
        fetched.append(dep)
        return dep[4], "failed:URLError", dep[3]

    monkeypatch.setattr(cd, "acquire", fake_acquire)
    monkeypatch.delenv("CASKET_SBOM_NAME", raising=False)
    monkeypatch.delenv("SOURCE_DATE_EPOCH", raising=False)
    monkeypatch.setenv("CASKET_DEP_STORE", str(tmp_path / "store"))
    monkeypatch.setattr("sys.argv", ["collect-deps.py", str(stage), "--jobs", "1",
                                     "--store", str(tmp_path / "store")])
    assert cd.main() == 0

    assert all(d[3] != deplib.VENDORED for d in fetched)     # vendored never fetched
    tsv = (stage / "meta" / "DEPS.tsv").read_text()
    assert ("vendored-comp\tvendor/modules.txt\tgo\tgolang.org/x/net\tv0.25.0\t-\tvendored"
            in tsv)
    unc = (stage / "meta" / "DEPS-uncovered.txt").read_text()
    assert "vendored-comp" not in unc                          # in-tree is covered
    assert "npm-comp" in unc

    doc = json.loads((stage / "meta" / "sbom.cdx.json").read_text())
    assert doc["metadata"]["component"]["name"] == "ocp4.20.22"
    apps = {c["name"] for c in doc["components"] if c["type"] == "application"}
    assert apps == {"vendored-comp", "npm-comp", "no-deps"}
    purls = {c["purl"] for c in doc["components"] if c["type"] == "library"}
    assert "pkg:golang/golang.org/x/net@v0.25.0" in purls
    assert "pkg:npm/lodash@4.17.21" in purls


def test_main_no_rows_still_writes_sbom(tmp_path, monkeypatch):
    stage = tmp_path / "stage"
    (stage / "git" / "empty-comp").mkdir(parents=True)
    monkeypatch.setenv("CASKET_DEP_STORE", str(tmp_path / "store"))
    monkeypatch.setattr("sys.argv", ["collect-deps.py", str(stage),
                                     "--store", str(tmp_path / "store")])
    assert cd.main() == 0
    doc = json.loads((stage / "meta" / "sbom.cdx.json").read_text())
    assert [c["name"] for c in doc["components"]] == ["empty-comp"]


# ------------------------------------------------- edge cases (coverage)
def test_go_vendor_modules_edge_lines():
    text = ("# github.com/main/mod\n"                 # no version: main-module line
            "# golang.org/x/net v0.25.0\n"
            "# golang.org/x/net v0.25.0\n")           # duplicate
    assert _nv(deplib.resolve_go_vendor_modules(text)) == {("golang.org/x/net", "v0.25.0")}


def test_pnpm_unparseable_and_non_registry_entries():
    text = ("packages:\n"
            "  plainname:\n"                          # neither name@ver nor name/ver
            "    resolution: {integrity: x}\n"
            "  /linked/link:\n"                       # non-numeric version, no tarball
            "    resolution: {directory: ../x}\n"
            "  /ok/1.0.0:\n"
            "    resolution: {integrity: y}\n")
    assert _nv(deplib.resolve_pnpm_lock(text)) == {("ok", "1.0.0")}
    assert deplib._pnpm_key("plainname") == ("", "")


def test_git_dep_off_github_is_unsupported():
    d = deplib._github_git_dep("pypi", "x", "1", "https://gitlab.com/o/x.git", "abc", "pypi")
    assert d == ("pypi", "x", "1", "https://gitlab.com/o/x", "", "0")


def test_poetry_url_source_and_nameless_block():
    text = ('[[package]]\nversion = "1"\n\n'
            '[[package]]\nname = "direct"\nversion = "2.0"\n\n'
            '[package.source]\ntype = "url"\nurl = "https://example.com/direct-2.0.tar.gz"\n')
    assert deplib.resolve_poetry_lock(text) == [
        ("pypi", "direct", "2.0", "https://example.com/direct-2.0.tar.gz", "pypi/direct-2.0", "1")]


def test_uv_sourceless_and_duplicate_blocks():
    text = ('[[package]]\nname = "nosrc"\nversion = "1"\n\n'
            '[[package]]\nname = "dup"\nversion = "1"\nsource = { registry = "https://pypi.org/simple" }\n\n'
            '[[package]]\nname = "Dup"\nversion = "1"\nsource = { registry = "https://pypi.org/simple" }\n\n'
            '[[package]]\nname = "u"\nversion = "3"\nsource = { url = "https://example.com/u-3.tar.gz" }\n')
    deps = deplib.resolve_uv_lock(text)
    assert [(d[1], d[3]) for d in deps] == [("dup", "pypi-api"),
                                            ("u", "https://example.com/u-3.tar.gz")]


def test_pipfile_non_dict_entry():
    text = json.dumps({"default": {"weird": "==1.0", "ok": {"version": "==1.0"}}})
    assert _nv(deplib.resolve_pipfile_lock(text)) == {("ok", "1.0")}


def test_build_sbom_versionless_component():
    rows = [("c", "Pipfile.lock", ("pypi", "gitpkg", "-", "https://gitlab.com/o/gitpkg", "", "0"))]
    lib = [c for c in sbomlib.build_sbom("x", [], rows, {})["components"]
           if c["type"] == "library"][0]
    assert "version" not in lib and lib["purl"] == "pkg:pypi/gitpkg"


def test_write_sbom_source_date_epoch(tmp_path, monkeypatch):
    monkeypatch.setenv("SOURCE_DATE_EPOCH", "1764547200")
    monkeypatch.setenv("CASKET_SBOM_NAME", "x")
    cd.write_sbom(str(tmp_path), str(tmp_path), [], [], {})
    doc = json.loads((tmp_path / "meta" / "sbom.cdx.json").read_text())
    assert doc["metadata"]["timestamp"] == "2025-12-01T00:00:00Z"


def test_pnpm_duplicate_package_listed_once():
    text = "packages:\n  /a/1.0.0:\n    x: 1\n  /a@1.0.0:\n    x: 1\n"
    assert len(deplib.resolve_pnpm_lock(text)) == 1
