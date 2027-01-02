#!/usr/bin/env python3
"""One-off probe for issue #53: do external image SBOMs beat today's discovery?

  sbom-probe.py [--sample 30] -o out.tsv LABEL=PATH [LABEL=PATH ...]

PATH is an existing discovery output: a Phase A 00-discover/ dir
(images.tsv + commits.tsv) or a B / B-operand labels.tsv. For each sampled
image it reads the cosign-style attachments `sha256-<hex>.sbom` and `.att`
on the image digest and on its linux/amd64 child, and reports the PURL types
the SBOM lists and whether the SBOM/attestation names today's commit.
`rescued` in the summary = rows with no exact commit today (tag / branch /
none) where the SBOM or attestation names a git commit.

Read-only. Needs skopeo; auth from $AUTHFILE (default ~/.docker/config.json).
"""
import argparse
import base64
import collections
import concurrent.futures as cf
import json
import os
import random
import re
import subprocess
import sys
import tempfile

HEX40 = re.compile(r"^[0-9a-f]{40}$")
GIT_AT = re.compile(r"(https?://[^\s@\"']+?)(?:\.git)?(?:@|%40)([0-9a-f]{40})\b")
COLS = ("label", "component", "image", "repo", "ref", "sbom", "purl_types",
        "sbom_commit", "att", "att_commit", "commits", "error")
AUTH = os.environ.get("AUTHFILE", os.path.expanduser("~/.docker/config.json"))


def rows_of(path):
    with open(path, encoding="utf-8") as f:
        return [ln.rstrip("\n").split("\t") for ln in f if ln.strip() and not ln.startswith("#")]


def read_spec(spec):
    """LABEL=PATH -> [(label, component, image, repo, ref)]."""
    label, _, path = spec.partition("=")
    if os.path.isdir(path):                                   # Phase A
        commits = {r[0]: r[1:3] for r in rows_of(f"{path}/commits.tsv") if len(r) >= 3}
        return [(label, r[0], r[1] if "@" in r[1] else f"{r[1]}@{r[2]}", *commits.get(r[0], ("", "")))
                for r in rows_of(f"{path}/images.tsv") if len(r) >= 3]
    if os.path.isfile(path):
        return [(label, r[0], r[1], r[2], r[3]) if len(r) >= 6           # B-operand
                else (label, r[0].split("@")[0].rsplit("/", 1)[-1], r[0], r[1], r[2])  # B
                for r in rows_of(path) if len(r) >= 3]
    raise ValueError(f"expected LABEL=PATH to a discover dir or labels.tsv: {spec!r}")


def skopeo(*args):
    auth = ["--authfile", AUTH] if os.path.exists(AUTH) else []
    # --insecure-policy: registry.redhat.io's .sbom/.att tags are unsigned, so a
    # signature-requiring policy.json rejects `copy`. We only parse them as JSON.
    p = subprocess.run(["skopeo", "--insecure-policy", args[0], *auth, *args[1:]],
                       capture_output=True, timeout=300)
    if p.returncode:
        err = p.stderr.decode(errors="replace").strip()
        if "manifest unknown" in err or "not found" in err:
            return None
        raise RuntimeError(err.splitlines()[-1] if err else "skopeo failed")
    return p.stdout


def attachment(ref):
    """JSON docs stored as the layers of an attachment tag, [] if absent."""
    if skopeo("inspect", "--raw", f"docker://{ref}") is None:
        return []
    with tempfile.TemporaryDirectory() as tmp:
        skopeo("copy", "--quiet", f"docker://{ref}", f"dir:{tmp}")
        docs = []
        for layer in json.load(open(f"{tmp}/manifest.json"))["layers"]:
            data = open(f"{tmp}/{layer['digest'].split(':')[1]}", "rb").read()
            for line in data.splitlines() or [data]:               # .att: one DSSE per line
                try:
                    docs.append(unwrap(json.loads(line)))
                except ValueError:
                    pass
        return docs


def unwrap(doc):
    """DSSE envelope / in-toto statement -> its predicate; anything else as is."""
    if isinstance(doc, dict) and "payload" in doc:
        doc = json.loads(base64.b64decode(doc["payload"]))
    return doc.get("predicate", doc) if isinstance(doc, dict) else doc


def strings_and_dicts(obj):
    stack = [obj]
    while stack:
        o = stack.pop()
        if isinstance(o, (dict, list)):
            if isinstance(o, dict):
                yield o
            stack.extend(o.values() if isinstance(o, dict) else o)
        elif isinstance(o, str):
            yield o


def norm(url):
    return re.sub(r"^(git\+)?(https?://)?", "", url.lower()).rstrip("/").removesuffix(".git")


def facts(docs):
    """(is_sbom, purl type counter, {(repo, commit)}) over a list of docs."""
    types, commits, is_sbom = collections.Counter(), set(), False
    for doc in docs:
        is_sbom |= isinstance(doc, dict) and ("bomFormat" in doc or "spdxVersion" in doc)
        for o in strings_and_dicts(doc):
            if isinstance(o, str):
                commits |= {(norm(u), c) for u, c in GIT_AT.findall(o)}
                continue
            purl = o.get("purl") or (o.get("referenceLocator") if o.get("referenceType") == "purl" else None)
            if isinstance(purl, str) and purl.startswith("pkg:"):
                types[purl[4:].split("/")[0]] += 1
            sha = (o.get("digest") or {}).get("sha1") if isinstance(o.get("digest"), dict) else None
            if isinstance(o.get("uri"), str) and isinstance(sha, str) and HEX40.match(sha):
                commits.add((norm(o["uri"].split("@")[0]), sha))
    return is_sbom, types, commits


def named(ref, repo, commits):
    if not HEX40.match(ref.lower()):
        return "n/a"
    return "yes" if any(c == ref.lower() and r == norm(repo) for r, c in commits) else "no"


def probe(row):
    label, comp, image, repo, ref = row
    res = dict(zip(COLS, (*row, "none", "", "", "no", "", "0", "")))
    try:
        name, _, digest = image.partition("@")
        digests = [digest]
        man = json.loads(skopeo("inspect", "--raw", f"docker://{image}") or b"{}")
        digests += [m["digest"] for m in man.get("manifests", [])
                    if m.get("platform", {}).get("architecture") == "amd64"]
        sbom, att = [], []
        for d in filter(None, digests):
            sbom += attachment(f"{name}:{d.replace(':', '-')}.sbom")
            att += attachment(f"{name}:{d.replace(':', '-')}.att")
        is_sbom, types, s_commits = facts(sbom)
        _, _, a_commits = facts(att)
        res.update(sbom="yes" if is_sbom else "none",
                   purl_types=",".join(f"{t}:{n}" for t, n in types.most_common()),
                   sbom_commit=named(ref, repo, s_commits), att="yes" if att else "no",
                   att_commit=named(ref, repo, a_commits), commits=str(len(s_commits | a_commits)))
    except Exception as e:  # noqa: BLE001 -- one bad image must not stop the run
        res["error"] = f"{type(e).__name__}: {e}"[:200]
    return res


def summary(results):
    for label in sorted({r["label"] for r in results}):
        rs = [r for r in results if r["label"] == label]
        count = lambda f: sum(1 for r in rs if f(r))  # noqa: E731
        inexact = [r for r in rs if not HEX40.match(r["ref"].lower())]
        yield (f"{label}: n={len(rs)} sbom={count(lambda r: r['sbom'] == 'yes')}"
               f" att={count(lambda r: r['att'] == 'yes')}"
               f" deps={count(lambda r: re.search(r'(golang|npm|cargo|pypi):', r['purl_types']))}"
               f" commit_match={count(lambda r: 'yes' in (r['sbom_commit'], r['att_commit']))}"
               f"/{len(rs) - len(inexact)}"
               f" rescued={sum(1 for r in inexact if r['commits'] != '0')}/{len(inexact)}"
               f" errors={count(lambda r: r['error'])}")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("specs", nargs="+", metavar="LABEL=PATH")
    ap.add_argument("-o", "--out", required=True)
    ap.add_argument("--sample", type=int, default=30, help="images per LABEL (0 = all)")
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args(argv)
    rows = []
    for spec in a.specs:
        uniq = list({r[2]: r for r in read_spec(spec)}.values())
        rows += random.Random(53).sample(uniq, min(a.sample, len(uniq))) if a.sample else uniq
    with cf.ThreadPoolExecutor(a.jobs) as ex:
        results = list(ex.map(probe, rows))
    with open(a.out, "w", encoding="utf-8") as f:
        f.write("\t".join(COLS) + "\n")
        f.writelines("\t".join(str(r[c]) for c in COLS) + "\n" for r in results)
    print("\n".join(summary(results)))


if __name__ == "__main__":
    sys.exit(main())
