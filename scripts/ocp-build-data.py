#!/usr/bin/env python3
"""ART's ocp-build-data as a fallback image -> upstream repo resolver (#31).

Phase B / B-operand resolve an image's source from its labels, then the CSV's
`repository`. When both fail (labels pointing at internal Konflux/Brew repos,
or absent), the image ends up NO_SOURCE / z:none. For every image ART itself
builds -- the payload plus the OLM operators it ships (local-storage, nmstate,
ptp, ...) -- openshift-eng/ocp-build-data declares the public repo outright:

    images/local-storage-operator.yml  (branch openshift-4.20)
      content.source.git.web: https://github.com/openshift/local-storage-operator
      content.source.git.branch.target: release-{MAJOR}.{MINOR}
      delivery.delivery_repo_names: [openshift4/ose-local-storage-rhel9-operator]

delivery_repo_names is the registry.redhat.io path, so the join key is just
the image reference with host and digest/tag stripped. Layered products (CNV,
ACM, ODF, ...) are NOT in ocp-build-data; this only helps ART-built images.

Provenance: the repo identity is ART's own declaration (exact), but the ref
is not -- the fetch still walks candidate_source_urls from the labelled
commit (if any) down to release-<minor>, and fetched.tsv's exact flag stays
the authority on whether the tree is the shipped commit.

  ocp-build-data.py map -m 4.20 [--refresh] [--max-age-days 7]
      ensure the cached map for that minor; print its path (empty on failure)
  ocp-build-data.py lookup -m 4.20 <image-ref>...
      print  image <TAB> repo <TAB> branch <TAB> yml  per hit

Never fatal: a fetch failure keeps a stale map, or yields none (exit 0).
Cache: $CASKET_OBD_STORE (default $CASKET_WORK/cache/ocp-build-data), a few
hundred KB per minor. CASKET_OCP_BUILD_DATA=0 disables the fallback.
"""
import argparse
import io
import os
import re
import sys
import tarfile
import time
import urllib.request

CASKET_WORK = os.environ.get("CASKET_WORK") or os.path.dirname(
    os.path.dirname(os.path.abspath(__file__)))
TARBALL = ("https://codeload.github.com/openshift-eng/ocp-build-data/"
           "tar.gz/refs/heads/openshift-{minor}")
UA = "casket-ocp/1.0 (offline source archive)"
HEADER = "# key\trepo\tbranch\tyml\n"


def log(msg):
    print(f"[ocp-build-data] {msg}", file=sys.stderr, flush=True)


def store_dir():
    return os.environ.get("CASKET_OBD_STORE") or os.path.join(
        CASKET_WORK, "cache", "ocp-build-data")


def github_web(url):
    """https://github.com/<org>/<repo> or ''; openshift-priv is the private
    mirror of openshift/<repo>, so map it back to the public org."""
    url = (url or "").strip().rstrip("/")
    if url.startswith("git@github.com:"):
        url = "https://github.com/" + url[len("git@github.com:"):]
    if "github.com/" not in url:
        return ""
    parts = url.split("github.com/", 1)[1].removesuffix(".git").split("/")
    if len(parts) < 2 or not parts[0] or not parts[1]:
        return ""
    org = "openshift" if parts[0] == "openshift-priv" else parts[0]
    return f"https://github.com/{org}/{parts[1]}"


def image_key(ref):
    """registry.redhat.io/openshift4/ose-x-rhel9@sha256:.. -> openshift4/ose-x-rhel9"""
    ref = (ref or "").strip().split("@", 1)[0]
    head, _, last = ref.rpartition("/")
    if ":" in last:                      # a tag, not a port (that's in head)
        last = last.split(":", 1)[0]
    ref = f"{head}/{last}" if head else last
    parts = ref.split("/")
    # first component is a registry host when it looks like one
    if len(parts) > 2 or (len(parts) == 2 and ("." in parts[0] or ":" in parts[0])):
        parts = parts[1:]
    return "/".join(parts)


def map_rows(docs, minor):
    """[(yml_name, parsed_yaml_dict)] -> sorted unique (key, repo, branch, yml).

    Keys: every delivery_repo_name, the bundle's delivery repo, and `name`
    (the brew-side repo, which some older catalogs still reference). A repo
    of ocp-build-data itself is a base/CI image with no product source.
    """
    major, _, mnr = minor.partition(".")
    out = {}
    for yml, d in docs:
        if not isinstance(d, dict) or d.get("mode") == "disabled":
            continue
        git = ((d.get("content") or {}).get("source") or {}).get("git") or {}
        if not isinstance(git, dict):
            continue
        repo = github_web(git.get("web") or "") or github_web(git.get("url") or "")
        if not repo or repo.endswith("/ocp-build-data"):
            continue
        branch = (git.get("branch") or {}).get("target") or ""
        branch = str(branch).replace("{MAJOR}", major).replace("{MINOR}", mnr)
        delivery = d.get("delivery") or {}
        keys = list(delivery.get("delivery_repo_names") or [])
        if delivery.get("bundle_delivery_repo_name"):
            keys.append(delivery["bundle_delivery_repo_name"])
        if d.get("name"):
            keys.append(d["name"])
        for k in keys:
            if isinstance(k, str) and k:
                out.setdefault(k, (k, repo, branch, yml))
    return sorted(out.values())


def build_map_from_tarball(blob, minor):
    import yaml                          # only the map build needs it
    docs = []
    with tarfile.open(fileobj=io.BytesIO(blob), mode="r:gz") as t:
        for m in t.getmembers():
            parts = m.name.split("/")
            if (len(parts) == 3 and parts[1] == "images" and m.isfile()
                    and parts[2].endswith((".yml", ".yaml"))):
                try:
                    docs.append((parts[2], yaml.safe_load(t.extractfile(m))))
                except Exception as exc:  # noqa: BLE001 - one bad yml costs itself
                    log(f"skip {parts[2]}: {type(exc).__name__}")
    return map_rows(docs, minor)


def ensure_map(minor, refresh=False, max_age_days=7.0, fetch=None):
    """Path to the cached map.tsv for <minor>, or '' when none can be had."""
    if not re.fullmatch(r"\d+\.\d+", minor or ""):
        log(f"bad minor {minor!r}")
        return ""
    path = os.path.join(store_dir(), f"openshift-{minor}", "map.tsv")
    fresh = (os.path.isfile(path)
             and time.time() - os.path.getmtime(path) < max_age_days * 86400)
    if fresh and not refresh:
        return path
    try:
        blob = (fetch or _fetch)(TARBALL.format(minor=minor))
        rows = build_map_from_tarball(blob, minor)
        if not rows:
            raise ValueError("no image definitions parsed")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path + ".tmp", "w") as f:
            f.write(HEADER)
            for r in rows:
                f.write("\t".join(r) + "\n")
        os.replace(path + ".tmp", path)
        log(f"openshift-{minor}: {len(rows)} image keys -> {path}")
        return path
    except Exception as exc:              # noqa: BLE001 - fallback, never fatal
        if os.path.isfile(path):
            log(f"refresh failed ({type(exc).__name__}: {exc}); keeping stale {path}")
            return path
        log(f"unavailable for {minor} ({type(exc).__name__}: {exc}); fallback disabled")
        return ""


def _fetch(url, timeout=60):
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def load_map(path):
    """map.tsv -> {key: (repo, branch, yml)}; {} for '' or a missing file."""
    out = {}
    if not path or not os.path.isfile(path):
        return out
    with open(path) as f:
        for line in f:
            if line.startswith("#"):
                continue
            p = line.rstrip("\n").split("\t")
            if len(p) >= 4:
                out[p[0]] = (p[1], p[2], p[3])
    return out


def lookup(mapping, image_ref):
    """(repo, branch, yml) for an image reference, or None."""
    return mapping.get(image_key(image_ref)) if mapping else None


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    m = sub.add_parser("map")
    m.add_argument("-m", "--minor", required=True)
    m.add_argument("--refresh", action="store_true")
    m.add_argument("--max-age-days", type=float, default=7.0)
    lk = sub.add_parser("lookup")
    lk.add_argument("-m", "--minor", required=True)
    lk.add_argument("images", nargs="+")
    args = ap.parse_args(argv)

    if os.environ.get("CASKET_OCP_BUILD_DATA", "1") == "0":
        log("disabled (CASKET_OCP_BUILD_DATA=0)")
        print("")
        return 0
    if args.cmd == "map":
        print(ensure_map(args.minor, args.refresh, args.max_age_days))
        return 0
    mapping = load_map(ensure_map(args.minor))
    for img in args.images:
        hit = lookup(mapping, img)
        if hit:
            print("\t".join((img,) + hit))
    return 0


if __name__ == "__main__":
    sys.exit(main())
