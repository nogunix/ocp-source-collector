"""CycloneDX SBOM for a casket's dependency graph (meta/sbom.cdx.json).

meta/DEPS.tsv is casket-specific: casket-mcp reads it, nothing else does. The
same rows as a CycloneDX 1.5 document with PURL-normalized components let an
offline scanner (OSV-Scanner, Grype, Dependency-Track) read a mounted casket
directly:

    osv-scanner --sbom /srv/sources-ocp-4.20.22/meta/sbom.cdx.json

Shape (modeled on hermeto's CycloneDX output):
  metadata.component   the casket itself
  components[]         one `application` per source tree under git/, plus
                       one `library` per unique PURL across every tree
  dependencies[]       tree -> the libraries its lockfiles name

Every lockfile row is listed whether or not its source landed in deps/: the
SBOM says what SHIPS, and casket:status says what the casket holds for it.

Pure: build_sbom() takes rows, returns a dict -- no fs, no clock unless asked.
"""
import uuid
from urllib.parse import quote

SPEC_VERSION = "1.5"
_NS = uuid.UUID("6f1c3c2e-5d0e-4b8a-9d1f-0c2a7c1b9e42")   # serialNumber namespace

_PURL_TYPE = {"go": "golang", "crates": "cargo", "npm": "npm", "pypi": "pypi"}


def _enc(s):
    return quote(s, safe="")


def purl(eco, name, version):
    """Package URL for one Dep row (https://github.com/package-url/purl-spec).

    golang  pkg:golang/github.com/Azure/go-autorest@v14.2.0+incompatible
            module path segments become namespace/name, case preserved
    npm     pkg:npm/%40babel/core@7.24.0   (the scope's '@' is encoded)
    pypi    pkg:pypi/ruamel-yaml@0.18.6    (PEP 503 normalized name)
    cargo   pkg:cargo/rustls@0.23.40
    """
    ptype = _PURL_TYPE.get(eco, eco)
    if ptype == "pypi":
        name = "-".join(p for p in name.lower().replace("_", "-").replace(".", "-")
                        .split("-") if p)
    path = "/".join(_enc(seg) for seg in name.split("/") if seg)
    out = f"pkg:{ptype}/{path}"
    if version and version != "-":
        out += "@" + _enc(version)
    return out


def build_sbom(casket_name, trees, rows, status, timestamp=None, tool_version="1.0"):
    """CycloneDX document for one casket.

    trees      every source tree name under git/ (even ones with no deps)
    rows       (component, manifest, dep) with dep = deplib Dep tuple
    status     {dest: status} from the fetch step (see row_status())
    timestamp  ISO-8601 string, or None to omit (keeps the output byte-stable
               for identical input)
    """
    libs = {}         # purl -> component dict (properties merged)
    edges = {}        # tree bom-ref -> set(purl)
    for comp, manifest, dep in rows:
        eco, name, version, url, dest, _strip = dep
        ref = purl(eco, name, version)
        st = row_status(dep, status)
        lib = libs.get(ref)
        if lib is None:
            lib = libs[ref] = {
                "type": "library", "bom-ref": ref, "name": name, "purl": ref,
                "_props": set(),
            }
            if version and version != "-":
                lib["version"] = version
        if url.startswith("http") and "externalReferences" not in lib:
            # whichever tree has the fetchable row; a vendored row has no URL
            lib["externalReferences"] = [{"type": "distribution", "url": url}]
        lib["_props"].add(("casket:status", st))
        if dest:
            lib["_props"].add(("casket:dir", f"deps/{dest}"))
        lib["_props"].add(("casket:found-in", f"git/{comp}/{manifest}"))
        edges.setdefault(f"tree:{comp}", set()).add(ref)

    components = [{"type": "application", "bom-ref": f"tree:{t}", "name": t,
                   "properties": [{"name": "casket:path", "value": f"git/{t}"}]}
                  for t in sorted(set(trees) | {r[0] for r in rows})]
    for ref in sorted(libs):
        lib = libs[ref]
        props = sorted(lib.pop("_props"))
        lib["properties"] = [{"name": k, "value": v} for k, v in props]
        components.append(lib)

    dependencies = [{"ref": c["bom-ref"], "dependsOn": sorted(edges.get(c["bom-ref"], ()))}
                    for c in components if c["type"] == "application"]

    serial = uuid.uuid5(_NS, casket_name + "\0" + "\0".join(sorted(libs))
                        + "\0" + "\0".join(sorted(edges)))
    metadata = {
        "tools": {"components": [{"type": "application", "name": "ocp-source-collector",
                                  "version": tool_version}]},
        "component": {"type": "application", "bom-ref": f"casket:{casket_name}",
                      "name": casket_name},
    }
    if timestamp:
        metadata["timestamp"] = timestamp
    return {
        "bomFormat": "CycloneDX",
        "specVersion": SPEC_VERSION,
        "serialNumber": f"urn:uuid:{serial}",
        "version": 1,
        "metadata": metadata,
        "components": components,
        "dependencies": [{"ref": f"casket:{casket_name}",
                          "dependsOn": [c["bom-ref"] for c in components
                                        if c["type"] == "application"]}] + dependencies,
    }


def row_status(dep, status):
    """The DEPS.tsv status of one Dep row: in-tree, fetched, or why not."""
    if dep[3] == "vendored":          # deplib.VENDORED (kept import-free)
        return "vendored"
    return status.get(dep[4], "unresolved")
