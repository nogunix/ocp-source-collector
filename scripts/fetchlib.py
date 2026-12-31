"""Download + unpack one dependency archive, split out of collect-deps.py.

Input is a deplib Dep tuple (ecosystem, name, version, url, dest, strip),
whatever produced it. Nothing here knows about the casket layout: acquire() extracts into <store>/<dest> and caches the raw
download in <cache>/.

Stdlib only, so the module can be lifted out of this repo as-is.
"""
import io
import json
import os
import shutil
import tarfile
import time
import urllib.error
import urllib.request
import zipfile

import deplib

UA = "casket-ocp/1.0 (offline source archive)"
PYPI_JSON = "https://pypi.org/pypi/{name}/{version}/json"


def fetch(url, timeout=120, retries=3):
    last = None
    for attempt in range(retries):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return r.read()
        except (urllib.error.URLError, OSError, TimeoutError) as e:
            last = e
            # 404 is a real answer (yanked/renamed package), not worth retrying
            if isinstance(e, urllib.error.HTTPError) and e.code == 404:
                break
            time.sleep(1 + attempt)
    raise last


def pypi_sdist_url(name, version):
    """PyPI file URLs are hash-pathed, so the JSON API is the only way in.

    Prefer the sdist; fall back to a pure-python wheel (still real .py source)
    and record which one it was.
    """
    data = json.loads(fetch(PYPI_JSON.format(name=name, version=version)))
    urls = data.get("urls") or []
    for u in urls:
        if u.get("packagetype") == "sdist":
            return u["url"], "sdist"
    for u in urls:
        if u.get("packagetype") == "bdist_wheel" and u.get("filename", "").endswith("-none-any.whl"):
            return u["url"], "wheel"
    raise ValueError("no sdist or pure wheel")


def extract(blob, dest, strip, url):
    """Unpack an archive into dest (atomically via a tmp dir).

    strip="go": a module zip has every entry under "<module>@<version>/", which
    contains slashes, so a plain strip-1 would leave github.com/... in the way.
    strip="1": drop one leading directory (crate/npm/sdist convention).
    """
    tmp = dest + ".tmp"
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp, exist_ok=True)
    try:
        if url.endswith(".zip") or strip == "go":
            with zipfile.ZipFile(io.BytesIO(blob)) as z:
                names = [n for n in z.namelist() if n]
                prefix = ""
                if strip == "go" and names:
                    # entries are "<module>@<version>/<path>" and <module> has
                    # slashes of its own, so cut at the first "/" AFTER the "@"
                    first = names[0]
                    at = first.find("@")
                    slash = first.find("/", at) if at >= 0 else -1
                    if slash > 0:
                        prefix = first[:slash + 1]
                elif strip == "1" and names:
                    prefix = names[0].split("/", 1)[0] + "/"
                for n in names:
                    if n.endswith("/"):
                        continue
                    rel = n[len(prefix):] if prefix and n.startswith(prefix) else n
                    if not rel or rel.startswith("/") or ".." in rel.split("/"):
                        continue
                    out = os.path.join(tmp, rel)
                    os.makedirs(os.path.dirname(out), exist_ok=True)
                    with z.open(n) as src, open(out, "wb") as dst:
                        shutil.copyfileobj(src, dst)
        else:
            mode = "r:*"
            with tarfile.open(fileobj=io.BytesIO(blob), mode=mode) as t:
                for m in t.getmembers():
                    if not (m.isfile() or m.isdir()):
                        continue
                    parts = m.name.split("/")
                    rel = "/".join(parts[1:]) if strip == "1" else m.name
                    if not rel or ".." in parts:
                        continue
                    out = os.path.join(tmp, rel)
                    if m.isdir():
                        os.makedirs(out, exist_ok=True)
                        continue
                    os.makedirs(os.path.dirname(out), exist_ok=True)
                    src = t.extractfile(m)
                    if src is None:
                        continue
                    with open(out, "wb") as dst:
                        shutil.copyfileobj(src, dst)
        os.replace(tmp, dest)
        return True
    except Exception:
        shutil.rmtree(tmp, ignore_errors=True)
        raise


def acquire(dep, store, cache):
    """Download (cached) + extract one dep into the shared store."""
    eco, name, version, url, dest, strip = dep
    # Both checks run before dest touches the filesystem: join(store, "") is the
    # store itself, which isdir() calls "ok" and main() would then hardlink
    # whole into deps/.
    if not dest or not url:
        # non-github git dep, or a source string we don't know how to fetch
        return dest, "unsupported", url
    if not deplib.safe_dest(dest):
        # dest comes from lockfile text; a "../" name would extract and link
        # outside the store and the stage. Reported in DEPS.tsv, never fetched.
        return dest, "unsafe-dest", url
    target = os.path.join(store, dest)
    if os.path.isdir(target):
        return dest, "ok", ""
    kind = "sdist"
    try:
        if eco == "pypi" and url == "pypi-api":
            url, kind = pypi_sdist_url(name, version)
        # safe_dest() above makes this one plain filename inside the cache
        cache_key = dest.replace("/", "_") + (".zip" if strip == "go" else ".tar.gz")
        cpath = os.path.join(cache, cache_key)
        if os.path.exists(cpath):
            blob = open(cpath, "rb").read()
        else:
            blob = fetch(url)
            tmp = f"{cpath}.{os.getpid()}.tmp"
            with open(tmp, "wb") as f:
                f.write(blob)
            os.replace(tmp, cpath)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        extract(blob, target, strip, url)
        return dest, ("ok" if kind == "sdist" else "ok-wheel"), url
    except Exception as e:
        return dest, f"failed:{type(e).__name__}", url

