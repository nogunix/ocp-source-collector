#!/usr/bin/env python3
"""Fetch the source archive of every package a CycloneDX SBOM lists.

  sbom-fetch.py <sbom.cdx.json|-> -o <out> [--jobs 8] [--type golang,npm,...]
                [--cache DIR] [--ignore-sbom-urls] [--report FILE]

Works on any CycloneDX JSON with PURLs (syft, hermeto, trivy, or a casket's
own meta/sbom.cdx.json). Each component is mapped PURL -> download URL by
purllib and fetched/unpacked by fetchlib, the same code collect-deps.py uses,
so the output has a casket's deps/ layout:

  <out>/go/<module>@<version>/       proxy.golang.org module zips
  <out>/crates/<name>-<version>/     crates.io .crate archives
  <out>/npm/<name>@<version>/        registry.npmjs.org tarballs
  <out>/pypi/<name>-<version>/       PyPI sdists
  <out>/github/<owner>/<repo>@<ref>/ github archive tarballs
  <out>/REPORT.tsv                   purl | ecosystem | name | version | dir | status | verified | url

Supported PURL types: golang, cargo, npm, pypi, github. Any other type is
fetched only when the SBOM names an https archive URL for it (download_url
qualifier or a `distribution` externalReference); otherwise it is reported
`unsupported`, as are Go's `stdlib` and non-module versions like `(devel)`.
Components without a version are reported `unpinned`. --ignore-sbom-urls
ignores both kinds of SBOM-named URL. Archives from SBOM-named URLs are
unpacked by content, stripping a top directory only when every entry shares it.

Integrity (REPORT.tsv `verified`):
  yes       matched a digest from the SBOM before anything was unpacked
  no-hash   the SBOM gives no digest that describes this exact archive
  existing  <out>/<dir> was already there and was not re-checked
A mismatch is never unpacked (status failed:HashMismatch). Component-level
`hashes` are trusted only where their meaning is the registry archive itself
(cargo .crate sha256, npm tarball integrity) and the URL is the derived one;
digests on a distribution externalReference always apply to that URL. When
several components name one archive, it must match all of their digests,
and each row's `verified` reflects only its own.

Re-running is cheap: finished dirs are skipped and raw downloads are cached
under --cache (default $XDG_CACHE_HOME/sbom-fetch), keyed on dest + URL.

Exit status: 0 when every fetchable package landed, 1 when any fetch failed,
2 on unreadable input.
"""
import argparse
import concurrent.futures as cf
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import deplib  # noqa: E402
import fetchlib  # noqa: E402
import purllib  # noqa: E402

# CycloneDX hash-alg enum -> hashlib name (BLAKE*/unknown: ignored)
_ALG = {"MD5": "md5", "SHA-1": "sha1", "SHA-256": "sha256", "SHA-384": "sha384",
        "SHA-512": "sha512", "SHA3-256": "sha3_256", "SHA3-384": "sha3_384",
        "SHA3-512": "sha3_512"}
# ecosystems whose component digest is, by convention, the registry archive's
_ARCHIVE_HASHED = {"crates", "npm"}


def log(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", file=sys.stderr, flush=True)


def _hashes(entries):
    out = []
    for h in entries or ():
        alg = _ALG.get(str(h.get("alg", "")).upper())
        content = str(h.get("content", "")).strip()
        if alg and content:
            out.append((alg, content))
    return out


def walk_components(doc):
    """Every component, nested ones included (CycloneDX allows a tree)."""
    stack = list(reversed(doc.get("components") or []))
    while stack:
        c = stack.pop()
        if not isinstance(c, dict):
            continue
        yield c
        stack.extend(reversed(c.get("components") or []))


def plan(doc, types=None, use_sbom_urls=True):
    """[(purl, dep, hashes)] for every component with a PURL.

    dep is a deplib Dep tuple, or None when the PURL itself is malformed.
    hashes is the digest list acquire() must enforce ([] = none applicable).
    """
    rows = []
    for c in walk_components(doc):
        purl = c.get("purl")
        if not purl:
            continue
        try:
            ptype = purllib.parse(purl)[0]
        except purllib.PurlError:
            rows.append((purl, None, []))
            continue
        if types and ptype not in types:
            continue
        dist, dist_hashes = None, []
        if use_sbom_urls:
            for ref in c.get("externalReferences") or ():
                if ref.get("type") == "distribution" and purllib.usable_url(ref.get("url")):
                    dist, dist_hashes = ref["url"], _hashes(ref.get("hashes"))
                    break
        derived = purllib.to_dep(purl, None, use_qualifier=False)[3]
        dist_is_derived = bool(dist) and dist == derived
        if dist_is_derived:
            dist = None            # the registry URL itself: no override needed
        dep = purllib.to_dep(purl, dist, use_qualifier=use_sbom_urls)
        url = dep[3]
        hashes = []                # a download_url won: no digest describes it
        if dist and url == dist:
            hashes = dist_hashes
        elif url and url == derived:
            if dist_is_derived:
                hashes += dist_hashes
            if dep[0] in _ARCHIVE_HASHED:
                hashes += _hashes(c.get("hashes"))
        rows.append((purl, dep, hashes))
    return rows


def load(path):
    if path == "-":
        doc = json.load(sys.stdin)
    else:
        with open(path) as f:
            doc = json.load(f)
    if not isinstance(doc, dict) or doc.get("bomFormat") != "CycloneDX":
        raise ValueError("not a CycloneDX JSON document (bomFormat != CycloneDX)")
    return doc


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Fetch the source archive of every package in a CycloneDX SBOM.")
    ap.add_argument("sbom", help="CycloneDX JSON file, or - for stdin")
    ap.add_argument("-o", "--out", required=True, help="output directory")
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--type", default="",
                    help="comma-separated PURL types to fetch (default: all)")
    ap.add_argument("--cache", default=os.path.join(
        os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"),
        "sbom-fetch"), help="raw download cache")
    ap.add_argument("--ignore-sbom-urls", action="store_true",
                    help="derive every URL from the PURL; never fetch a URL "
                         "the SBOM itself names")
    ap.add_argument("--report", default=None,
                    help="report path (default: <out>/REPORT.tsv)")
    ap.add_argument("--user-agent", default="sbom-fetch/1.0 (source archive)")
    args = ap.parse_args(argv)

    try:
        doc = load(args.sbom)
    except (OSError, ValueError) as e:
        log(f"cannot read {args.sbom}: {e}")
        return 2
    fetchlib.UA = args.user_agent
    types = {t.strip().lower() for t in args.type.split(",") if t.strip()}
    rows = plan(doc, types or None, use_sbom_urls=not args.ignore_sbom_urls)

    out = os.path.abspath(args.out)
    os.makedirs(out, exist_ok=True)
    os.makedirs(args.cache, exist_ok=True)

    # one fetch per dest; it must satisfy the digests of EVERY row naming that
    # dest, so two rows disagreeing about one archive fail it rather than
    # letting the first row's word stand for both
    uniq, existed = {}, set()
    for _purl, dep, hashes in rows:
        if not (dep and dep[4]):
            continue
        if dep[4] not in uniq:
            uniq[dep[4]] = (dep, [])
            if deplib.safe_dest(dep[4]) and os.path.isdir(os.path.join(out, dep[4])):
                existed.add(dep[4])
        merged = uniq[dep[4]][1]
        merged.extend(h for h in hashes if h not in merged)
    log(f"{len(rows)} component(s) with a purl -> {len(uniq)} archive(s) to fetch")

    status = {}
    with cf.ThreadPoolExecutor(max_workers=max(1, args.jobs)) as ex:
        futs = [ex.submit(fetchlib.acquire, dep, out, args.cache, hashes,
                          key_by_url=True)
                for dep, hashes in uniq.values()]
        for n, fut in enumerate(cf.as_completed(futs), 1):
            dest, st, url = fut.result()
            status[dest] = (st, url)
            if n % 200 == 0:
                log(f"  {n}/{len(uniq)}")

    report = args.report or os.path.join(out, "REPORT.tsv")
    failed = 0
    counts = {}
    with open(report + ".tmp", "w") as f:
        f.write("# purl\tecosystem\tname\tversion\tdir\tstatus\tverified\turl\n")
        for purl, dep, hashes in sorted(rows, key=lambda r: r[0]):
            if dep is None:
                st, ver, url, line = "bad-purl", "-", "", (purl, "-", "-", "-", "-")
            else:
                eco, name, version, url, dest, _strip = dep
                if not version:
                    st = "unpinned"
                elif not dest:
                    st = "unsupported"
                else:
                    st, url = status.get(dest, ("unsupported", url))
                    url = url or dep[3]
                if dest in existed and st.startswith("ok"):
                    ver = "existing"
                elif st.startswith("ok") and hashes:
                    ver = "yes"            # this row's own digests were checked
                else:
                    ver = "no-hash" if st.startswith("ok") else "-"
                line = (purl, eco, name, version or "-", dest or "-")
            if st.startswith("failed"):
                failed += 1
            counts[st.split(":")[0]] = counts.get(st.split(":")[0], 0) + 1
            f.write("\t".join(line + (st, ver, url or "-")) + "\n")
    os.replace(report + ".tmp", report)
    log("status: " + ", ".join(f"{k} {v}" for k, v in sorted(counts.items())))
    log(f"wrote {report}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
