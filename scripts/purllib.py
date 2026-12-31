"""Package URL -> deplib Dep: the inverse of sbomlib.purl().

sbomlib turns a lockfile row into a PURL for the SBOM; this turns an SBOM
component's PURL (ours, or syft/hermeto/trivy output) back into a row that
fetchlib.acquire() can download. Same URL builders as deplib, same dest layout
as a casket's deps/, so one shared store serves both.

  golang  pkg:golang/github.com/Azure/go-autorest@v14.2.0%2Bincompatible
          -> proxy.golang.org zip, deps dest go/<module>@<version>
  cargo   pkg:cargo/rustls@0.23.40          -> static.crates.io .crate
  npm     pkg:npm/%40babel/core@7.24.0      -> registry.npmjs.org tarball
  pypi    pkg:pypi/ruamel-yaml@0.18.6       -> sdist via the PyPI JSON API
  github  pkg:github/owner/repo@<ref>       -> github archive tarball

A `download_url` qualifier, or a caller-supplied distribution URL (CycloneDX
externalReferences), overrides the derived URL when it is an https archive
fetchlib can unpack. An override is unpacked with strip="auto": nothing
vouches for its shape. Anything else comes back with an empty dest, which
acquire() reports as `unsupported` -- including Go's `stdlib` and
non-module versions such as syft's `(devel)` main module.

Pure: no network, no fs.
"""
from urllib.parse import unquote

import deplib

# PURL type -> deplib ecosystem (sbomlib._PURL_TYPE, reversed)
ECO = {"golang": "go", "cargo": "crates", "npm": "npm", "pypi": "pypi",
       "github": "github"}

# What fetchlib.extract() unpacks; a .jar URL is not used verbatim, and a .whl
# URL is not either: the PyPI API lookup prefers the sdist over any wheel.
_ARCHIVE_EXT = (".zip", ".tar.gz", ".tgz", ".crate", ".tar.bz2", ".tar.xz",
                ".tar")


class PurlError(ValueError):
    pass


def parse(purl):
    """Split a PURL into (type, namespace, name, version, qualifiers, subpath).

    Lenient where generators disagree: an unencoded npm scope
    ("pkg:npm/@babel/core@7.0.0") parses the same as the encoded one.
    namespace is "" when absent, version "" when absent.
    """
    if not isinstance(purl, str) or not purl.startswith("pkg:"):
        raise PurlError(f"not a purl: {purl!r}")
    rest = purl[4:].lstrip("/")
    rest, _, subpath = rest.partition("#")
    rest, _, qs = rest.partition("?")
    quals = {}
    for kv in qs.split("&") if qs else ():
        k, _, v = kv.partition("=")
        if k:
            quals[k.lower()] = unquote(v)
    ptype, _, path = rest.partition("/")
    if not ptype or not path:
        raise PurlError(f"no type/name: {purl!r}")
    version = ""
    head, at, tail = path.rpartition("@")
    # "@" inside the path only when it is not a scope marker / has no "/" after
    if at and head and "/" not in tail and not head.endswith("/"):
        path, version = head, unquote(tail)
    segs = [unquote(s) for s in path.strip("/").split("/") if s]
    if not segs:
        raise PurlError(f"no name: {purl!r}")
    return (ptype.lower(), "/".join(segs[:-1]), segs[-1], version, quals,
            subpath.strip("/"))


def usable_url(url):
    """https, and an archive extension extract() handles (query ignored).

    Plain http is refused: an override URL usually carries no digest, so
    transport security is the only integrity it gets.
    """
    return isinstance(url, str) and url.startswith("https://") and \
        url.split("#", 1)[0].split("?", 1)[0].lower().endswith(_ARCHIVE_EXT)


def to_dep(purl, distribution_url=None, use_qualifier=True):
    """Dep tuple for one PURL; dest "" (-> unsupported) when it cannot be fetched.

    use_qualifier=False ignores a `download_url` qualifier (the caller does
    not trust URLs written in the SBOM). Raises PurlError only for a string
    that is not a PURL at all.
    """
    ptype, ns, name, version, quals, _sub = parse(purl)
    eco = ECO.get(ptype, ptype)
    full = f"{ns}/{name}" if ns else name
    cands = (quals.get("download_url") if use_qualifier else None, distribution_url)
    override = next((u for u in cands if usable_url(u)), None)

    if not version:
        return (eco, full, "", "", "", "0")          # nothing pinned to fetch
    if ptype == "golang":
        # the toolchain (pkg:golang/stdlib@go1.22.5) and a binary's own main
        # module (@(devel)) are not on the module proxy; real versions are v*
        if full == "stdlib" or not version.startswith("v"):
            return ("go", full, version, "", "", "0")
        if override:
            return ("go", full, version, override, f"go/{full}@{version}", "auto")
        url = f"{deplib.GOPROXY}/{deplib.go_escape(full)}/@v/{deplib.go_escape(version)}.zip"
        return ("go", full, version, url, f"go/{full}@{version}", "go")
    if ptype == "cargo":
        url = deplib.CRATES_IO.format(n=name, v=version)
        return ("crates", name, version, override or url,
                f"crates/{name}-{version}", "auto" if override else "1")
    if ptype == "npm":
        # sbomlib encodes the scope's "@"; tolerate a namespace given without it
        if ns and not ns.startswith("@"):
            full = f"@{ns}/{name}"
        return ("npm", full, version, override or deplib.npm_tarball_url(full, version),
                f"npm/{full}@{version}", "auto" if override else "1")
    if ptype == "pypi":
        return ("pypi", name, version, override or "pypi-api",
                f"pypi/{name}-{version}", "auto" if override else "1")
    if ptype == "github" and ns:
        url = f"{deplib.GITHUB_PREFIX}{ns}/{name}/archive/{version}.tar.gz"
        return ("github", full, version, override or url,
                f"github/{full}@{version}", "auto" if override else "1")
    if override:
        # unknown type, but the SBOM says where its archive lives
        return (eco, full, version, override, f"{ptype}/{full}@{version}", "auto")
    return (eco, full, version, "", "", "0")
