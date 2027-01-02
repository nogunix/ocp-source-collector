# Pipeline reference

Script structure and execution steps for each phase. For artifact contents see [artifacts.md](artifacts.md), for release maintenance operations see [operations.md](operations.md).

## Script structure

`$CASKET_WORK/scripts/`

| File | Role |
|------|------|
| `lib.sh`                  | Common helpers (argument parsing, logger, path resolution) |
| `discover.sh`             | Phase A: Generate images.tsv / commits.tsv from `oc adm release info` |
| `fetch-git.sh`            | Phase A: Parallel download of tarballs from the GitHub archive API, deduped by (repo, commit) |
| `manifest.sh`             | Phase A: Generate MANIFEST.json (with SHA256, sizes) |
| `package.sh`              | Phase A: Output `.sqfs.xz` via mksquashfs (`--stage-only` for `package-minor.sh`) |
| `package-minor.sh`        | Phase A: Merge per-patch caskets into one per-minor casket (pooled `git/` + `deps/`, one `by-ocp/<patch>/` view per patch; fuse-overlayfs, no root) |
| `casket-fetch-zstreams.sh`| Phase A: Weekly discover/fetch/manifest of every z-stream newer than the live casket, no packaging; the next `casket-build.sh --phase a` absorbs them (#46, [operations](operations.md#weekly-phase-a-z-stream-fetch-casket-fetch-zstreams-46)) |
| `phase-a-rpm-package.sh`  | A-rpm: Consolidate `phase-a-rpm/srpms/` + `phase-a-rpm/rpmdb/` into a single `.sqfs.xz` |
| `phase-b-discover.sh`     | Phase B: Extract FBC `/configs` from redhat-operator-index + generate operators.tsv/bundles.tsv |
| `phase-b-fetch-bundles.sh`| Phase B: Pull each operator's default-channel head bundle, extract manifests/metadata, generate containers.tsv (retains rows even without `containerImage` annotation — prerequisite for csv_repo rescue) |
| `phase-b-fetch-source.sh` | Phase B: Read `vcs-ref` + `io.openshift.build.source-location` from each containerImage, fetch github tarball (v1) |
| `phase-b-resolve-v2.sh`   | Phase B v2: Rescue v1 misses using CSV `annotations.repository` / `spec.links[]` + per-repo ref strategies / tag/branch fallback, appending to `20-git/` |
| `lib-resolve.sh`          | Phase B: Pure functions for source resolution (`normalize_github` / `candidate_source_urls`). Side-effect-free, sourceable, regression-tested in `tests/` |
| `phase-b-package.sh`      | Phase B: Package catalog + bundles + git + meta into a single `.sqfs.xz` (meta/MANIFEST/INDEX prefer `git-v2.tsv`) |
| `phase-b-operand-discover.sh`     | B-operand: Pull layered product head bundles, enumerate CSV `spec.relatedImages` into `images.tsv` |
| `phase-b-operand-resolve-labels.py`| B-operand: Resolve operand images to upstream github source (`upstream-vcs-url`/`component-map`/`oci-source`/`source-location`/`url`) |
| `phase-b-operand-fetch-source.sh` | B-operand: Fetch operand github archives, deduped by (repo, ref\|tag) |
| `phase-b-operand-cargo-vendor.sh` | B-operand: Resolve `Cargo.lock` for Rust products (crates.io `.crate` + github archive for git deps) into `30-vendor/<comp>/<crate>-<ver>/`. Targets listed in `config/cargo-vendor.txt` (currently trustee-operator only). Downloads cached in `$CASKET_WORK/cargo-cache/`, shared across minors |
| `phase-b-operand-package.sh`      | B-operand: Stage and package a single product's operand source into `.sqfs.xz` (`--stage-only` for integration). Includes `30-vendor/` as `vendor/` if present |
| `phase-b-operand-combine.sh`      | B-operand: Consolidate 7 product stages for one minor via `cp -al`, then mksquashfs into an integrated casket (one subdir per product) |
| `build-source-index.py`   | All phases: Generate `git/INDEX.tsv` + `by-component/` + `by-repo/` reverse-lookup index from staged `meta/MANIFEST.json` (auto-run by package scripts after staging). Addresses the problem of deduped directory names hiding the actual repos |
| `repackage-add-index.sh`          | (ops) Retrofit index layer onto existing caskets: overlay `INDEX.tsv`/`by-component/`/`by-repo/` onto read-only mount via overlayfs, then re-mksquashfs (handles both single A/B and per-product layered B-operand layouts) |

A-rpm legacy VM files under `$CASKET_WORK/phase-a-rpm/vm/` (superseded by `scripts/phase-a-rpm-collect.sh` + `containers/srpm-collect/`, see [a-rpm-collection.md](a-rpm-collection.md)):

| File | Role |
|------|------|
| `bootstrap.sh`                    | Host side (Fedora): Start RHEL 9 cloud VM (cloud-init seed + virt-install) |
| `user-data` / `meta-data`         | cloud-init seed (create cloud-user, inject SSH key) |
| `scripts/01-extract-rpmdb.sh`     | In VM: `oc adm release info --rpmdb --rpmdb-image=rhel-coreos` for 7 versions |
| `scripts/02-fetch-srpms.sh`       | In VM: Union all versions → batch `dnf download --source` |
| `scripts/machineos-pullspecs.tsv` | 7 OCP versions → rhel-coreos image pullspec map (reference) |

### Pipeline (reproducible for any OCP version)

```bash
cd "$CASKET_WORK"
V=4.20.22       # any version

./scripts/discover.sh   -v "$V" -a x86_64
./scripts/fetch-git.sh  -v "$V" --jobs 6
./scripts/manifest.sh   -v "$V"
./scripts/package.sh    -v "$V" -o /mnt/hdd/casket-ocp
```

Options:
- `discover.sh -a {x86_64|aarch64|ppc64le|s390x|multi}` — architecture selection
- `fetch-git.sh --limit N` — fetch only N items for smoke testing
- `fetch-git.sh --jobs N` — parallelism (default 6)
- `package.sh -o <dir>` — output directory (default `/mnt/hdd/casket-ocp`)
- `package.sh --stage-only` — stop at the enriched `50-out/stage` (input for `package-minor.sh`)

#### Per-minor casket (`package-minor.sh`, issue #40 — what `casket-build.sh --phase a` runs)

Merges per-patch casket roots into `casket-<date>-ocp<minor>.sqfs.xz`, on top of an
existing per-minor casket if given. Layout and merge rules are in `scripts/lib-minor.sh`.

```bash
# first build, from the live per-patch mounts
./scripts/package-minor.sh -m 4.20 --add 4.20.27=/srv/sources-ocp4.20.27 --add 4.20.46=/srv/sources-ocp4.20.46
# a new z-stream on top of the live per-minor casket
./scripts/package.sh -v 4.20.50 --stage-only
./scripts/package-minor.sh -m 4.20 --base /srv/sources-ocp4.20 --add 4.20.50=ocp4.20.50/50-out/stage
# several z-streams at once (what casket-build.sh does with every patch between
# the live casket and the newest one): one mksquashfs for all of them. Each
# needs its stage first -- the weekly casket-fetch-zstreams.sh stops at
# 40-manifest/ and creates no 50-out/stage.
./scripts/package.sh -v 4.20.47 --stage-only
./scripts/package.sh -v 4.20.48 --stage-only
./scripts/package.sh -v 4.20.51 --stage-only
./scripts/package-minor.sh -m 4.20 --base /srv/sources-ocp4.20 \
    --add 4.20.47=ocp4.20.47/50-out/stage --add 4.20.48=ocp4.20.48/50-out/stage --add 4.20.51=ocp4.20.51/50-out/stage
```

The pool is a fuse-overlayfs view over the inputs, so the old archive is never extracted
(needs `fuse-overlayfs`; `CASKET_MINOR_ASSEMBLE=copy` copies instead, tests only). The
pool root has no `git/INDEX.tsv`; each `by-ocp/<patch>/` is laid out like a per-patch casket root.

### Batch multiple versions

Example: process the latest patch version from each stable-N channel sequentially:

```bash
cd "$CASKET_WORK"

# Get the latest patch version for each stable-N (from the update graph; the
# mirror's stable-N/release.txt pointer can lag -- see operational-pitfalls.md)
source scripts/lib.sh; source scripts/lib-fingerprint.sh
for v in 4.20 4.19 4.18 4.17 4.16 4.15 4.14; do
  fetch_patch "$v"
done

# Run the pipeline sequentially for the versions obtained above
for V in 4.19.31 4.18.41 4.17.53 4.16.55 4.15.59 4.14.58; do
  ./scripts/discover.sh   -v "$V" -a x86_64 \
  && ./scripts/fetch-git.sh  -v "$V" --jobs 6 \
  && ./scripts/manifest.sh   -v "$V" \
  && ./scripts/package.sh    -v "$V" -o /mnt/hdd/casket-ocp \
  || { echo "FAILED $V"; break; }
done
```

Measured: ~12 minutes for 7 versions (~2 min per version, as of 2026-05-27). The extracted layout significantly reduced size compared to the tarball-bundled version at ~18.7 GB.

### A-rpm pipeline (rhel-coreos SRPM collection)

A sub-phase that drills into the `rhel-coreos` image from the same release payload as Phase A, at the RPM level.

> **Since 2026-08 the standard procedure is container-based** (`scripts/phase-a-rpm-collect.sh`, no VM) plus an incremental overlay onto the live casket. See [a-rpm-collection.md](a-rpm-collection.md), which also covers the node-OS extensions and in-container streams. The VM workflow below is kept for reference only.

```bash
# 1. Start the RHEL 9 VM (Fedora host side, requires sudo)
cd "$CASKET_WORK"/phase-a-rpm/vm
./bootstrap.sh                           # → ssh cloud-user@<IP>

# 2. Transfer required files to the VM (from Fedora host)
VMIP=192.168.122.xxx                     # shown in bootstrap.sh's final output
scp ~/.docker/config.json cloud-user@$VMIP:~/pull-secret.json
scp -r scripts cloud-user@$VMIP:~/

# 3. In the VM: register subscription → extract → fetch (as cloud-user)
ssh cloud-user@$VMIP
sudo rhc connect --activation-key <KEY> --organization <ORG>   # or subscription-manager register
cd ~/scripts
./01-extract-rpmdb.sh                    # rpmdb for 7 versions (~3 min, including quay pulls)
./02-fetch-srpms.sh                      # batch SRPM download (~15-30 min)
exit

# 4. Collect results to Fedora host + package
rsync -a cloud-user@$VMIP:~/scripts/srpms/    $CASKET_WORK/phase-a-rpm/srpms/
rsync -a cloud-user@$VMIP:~/scripts/rpmdb-tsv/ $CASKET_WORK/phase-a-rpm/rpmdb/
rsync -a cloud-user@$VMIP:~/scripts/{wishlist.txt,missing*.txt,fetch*.log} \
                                              $CASKET_WORK/phase-a-rpm/logs/
./scripts/phase-a-rpm-package.sh -o /mnt/hdd/casket-ocp
```

Measured (7 versions, initial run):
- VM bootstrap: 5 min (qcow2 clone + cloud-init)
- 01-extract-rpmdb.sh: ~3 min (oc pulls rhel-coreos + rpmdb extraction)
- 02-fetch-srpms.sh: ~15 min (including initial dnf cache) — 70-80% hit rate
- EUS / E4S / fast-datapath retry: ~5 min (mostly resolved with `--releasever=9.X`)
- rsync + package: ~3 min

### Phase B pipeline (redhat-operators collection)

```bash
cd "$CASKET_WORK"
for V in 4.20 4.19 4.18 4.17 4.16 4.15 4.14; do
  ./scripts/phase-b-discover.sh      -v "$V" \
  && ./scripts/phase-b-fetch-bundles.sh -v "$V" --jobs 6 \
  && ./scripts/phase-b-fetch-source.sh  -v "$V" --jobs 6 \
  && ./scripts/phase-b-resolve-v2.sh    -v "$V" --jobs 8 \
  && ./scripts/phase-b-package.sh       -v "$V" -o /mnt/hdd/casket-ocp \
  || { echo "FAILED $V"; break; }
done
```

Phase B operates per OCP **minor** (unlike Phase A's per-patch granularity; the catalog tag is `v<minor>`). Measured: ~90 minutes for 7 versions (v1 portion; 5-20 min per version, label lookup and FBC extraction are the bottleneck). `phase-b-resolve-v2.sh` takes 20-30 seconds per version, `phase-b-package.sh` takes 30 seconds to 1 minute per version.

#### certified / community catalogs (added 2026-07-11, not served since 2027-01)

> Not mounted or indexed since issue #53: they are third-party catalogs, rebuilt on demand, never registry-tracked, and already lagged a minor behind. The `CATALOG` switch below still works for a one-off build; mount the artifact by hand if you need to read one.

The `CATALOG` environment variable switches the same 5 scripts to `certified-operator-index` / `community-operator-index` (default `redhat`):

```bash
CATALOG=certified ./scripts/phase-b-discover.sh -v 4.20   # pass CATALOG to subsequent scripts as well
```

- Work dirs are `phase-b-certified/<minor>/` / `phase-b-community/<minor>/`, artifacts are `casket-<date>-ocp<minor>-{certified,community}-operators.sqfs.xz` (redhat remains unlabeled as before).
- Measured (4.20): certified 185 operators → **800 MB** / community 300 operators (github source 217 dirs — higher resolution rate than redhat due to OSS origins) → **1.4 GB**.
- **Not included in auto-update** (operational decision 2026-07-11): community catalog digests change frequently, which would trigger excessive rebuilds. Build manually as needed.
- Community containers are spread across third-party registries (ghcr.io, personal quay repos, etc.), and dead endpoints can cause `oc image info` to hang for minutes, so `phase-b-fetch-source.sh` label queries use `timeout 60`.

#### Swapping to production mounts (when new operator caskets are rebuilt)

Registry-tracked operator caskets swap like any other unit (`sudo ./scripts/casket-swap.sh --phase b --unit <minor> --apply`, see [operations.md](operations.md)). Certified/community caskets are no longer mounted (issue #53).

### B-operand per-product cache (`CASKET_OPERAND_CACHE`)

`casket-build.sh --phase b-operand` builds ~190 products per minor, and any rotation of the redhat-operator-index digest used to re-run all of them (label lookups, extraction, submodule expansion, dependency collection: 3-9 h), although usually only a few packages moved their head bundle. With `CASKET_OPERAND_CACHE` set (in `~/.config/casket/build.env`), each product's finished `50-out/stage` is stored under a key and reused when the key is unchanged:

- **Key** (`scripts/lib-operand-cache.sh`): package, arch, the head bundle image (digest-pinned only -- a tag-only head is never cached), a sha256 over the stage-producing code (`phase-b-operand-{fetch-source,osc-extras,package}.sh`, the resolver, `lib-resolve.sh`, the submodule/dep/index collectors, and the body of `stage_enrich`), `CASKET_COLLECT_SUBMODULES` / `CASKET_COLLECT_DEPS`, whether a GitHub token was available, and `OPERAND_CACHE_SCHEMA` (bump it for an output change the code hash cannot see).
- **Flow**: discover still runs for every product (it is what yields the head, and it is cheap: seeded from Phase B's catalog extraction, bundle pulled only when the head moved). On a hit the cached stage is restored into `50-out/stage` and fetch-source / osc-extras / package are skipped; on a miss the product builds as before and its stage is stored. combine and package are unchanged -- they only see `50-out/stage`.
- **Atomicity**: an entry is assembled in `<cache>/<pkg>/.tmp-*` and renamed into place after its `ENTRY.tsv` marker is written; a `<key>/` dir without a matching `ENTRY.tsv` is a miss and gets replaced. Restores go through a sibling tmp dir too.
- **Granularity trade-off**: the cache holds the *finished* product stage, not individual stage outputs. `stage_enrich` runs over a whole product stage, so a per-step cache would need submodule/dep collection split per tree; caching the stage after enrich gets the full saving (every step is skipped on a hit) with a single key. The cost is that a changed head re-runs every step for that product, which is what happened before for all products anyway.
- **Not covered**: upstream changes for an unchanged bundle (a commit that became public, a dep newly fetchable). `casket-build.sh --refresh-operand-cache` (or `CASKET_OPERAND_CACHE_REFRESH=1`) skips lookups for one build and re-stores every product. A restored stage keeps the `MANIFEST.json` / `README.txt` timestamps of the build that produced it.
- **Storage**: keep the cache on the same filesystem as `$CASKET_WORK` so store/restore are hardlinks (no extra space per minor, and `reclaim` deleting `50-out/` leaves the cached copy intact). On another filesystem it falls back to full copies. Entries whose `.last-used` is older than `CASKET_OPERAND_CACHE_MAX_AGE_DAYS` (default 45) and in-flight dirs older than a day are pruned at the end of each b-operand build.

### Work directory layout

```
$CASKET_WORK/
├── README.md                      ← Overview and documentation index
├── CLAUDE.md  USAGE.md            ← Developer guide / user guide
├── scripts/                       ← Pipeline core (Phase A / A-rpm / B / B-operand) + lib-resolve.sh
├── tests/                         ← Network-free regression tests (run in CI)
├── .github/workflows/ci.yml       ← Lint + tests (the pipeline itself is not CI-tested)
├── docs/                          ← Design & planning documents
├── mcp/  opengrok/                ← MCP server / OpenGrok source browser
├── ocp<VERSION>/                  ← Phase A per-version intermediates (.gitignore)
│   ├── 00-discover/               release.json, release-commits.txt, images.tsv, commits.tsv
│   ├── 10-git/                    tarballs + fetch.log
│   ├── 40-manifest/               MANIFEST.json
│   └── 50-out/stage/              mksquashfs input tree
├── phase-a-rpm/                   ← A-rpm intermediates
│   ├── vm/                        cloud-init + virt-install bootstrap, in-VM scripts
│   ├── srpms/                     843 *.src.rpm (rsynced from VM)
│   ├── rpmdb/                     rpmdb tsv for 7 versions
│   ├── logs/                      wishlist / missing / fetch logs
│   └── 50-out/stage/              mksquashfs input tree
├── phase-b/<minor>/               ← Phase B intermediates (per minor)
│   ├── 00-discover/               configs/ (FBC), operators.tsv, bundles.tsv, containers.tsv, labels.tsv, git.tsv, containers-v2.tsv, git-v2.tsv
│   ├── 10-bundles/<op>/<head>/    extracted bundle: manifests/, metadata/
│   ├── 20-git/                    github tarballs (v1 + v2 appended, fetch.log + fetch-v2.log)
│   └── 50-out/stage/              mksquashfs input tree
└── phase-b-operand/<pkg>/<minor>/ ← B-operand intermediates (per product × minor)
    ├── 00-discover/               head bundle, images.tsv (operand list)
    ├── 20-git/                    operand github tarballs + fetch logs
    ├── 30-vendor/<comp>/          extracted Rust dependency sources (Cargo.lock resolved, target products only)
    └── 50-out/stage/              pre-integration stage (phase-b-operand-combine.sh consolidates)

$CASKET_OPERAND_CACHE/<pkg>/<key>/ ← optional per-product stage cache (see above)
    ├── ENTRY.tsv                  completion marker + key inputs
    └── stage/                     hardlinked copy of 50-out/stage
```

Intermediates (`ocp<VERSION>/`, `phase-a-rpm/srpms`, `phase-a-rpm/50-out`) can be deleted after the final `.sqfs.xz` is generated. `phase-a-rpm/rpmdb/` and `phase-a-rpm/logs/` are worth keeping for diffing on the next update.
