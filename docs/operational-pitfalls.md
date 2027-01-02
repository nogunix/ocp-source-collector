# Operational pitfalls

Hard-won lessons from building and operating the casket fleet. Each section
documents a specific trap, its symptoms, and the fix or guard now in place.
Moved here from CLAUDE.md to keep the top-level file concise.

## Dependency collection

### Cross-filesystem hardlink trap ($CASKET_DEP_STORE)

Sizes are real: one operators casket = ~24G of extracted deps, but squashfs xz
hits ~10x on this content (717M → 69M measured), so ~+2-3G per casket.
`$CASKET_DEP_STORE` + its sibling `-cache` live on the HDD for that reason
(production: `/mnt/hdd/casket-dep-store`), and the overlay upper dir MUST be
on the same filesystem or the hardlinks degrade to full copies into tmpfs.
**That HDD path is the production setting, NOT the code default** — this
file used to claim it was, and that cost 160G. `collect-deps.py` falls back
to `$CASKET_WORK/dep-store`, i.e. into the repo on the root fs, whenever the
var is unset. A systemd unit or a `systemd-run` job starts from a minimal
environment and so misses it every time: the 2026-07-31 weekly auto-update
did exactly that, took root from 495G to 264G free and re-downloaded every
archive `/mnt/hdd/casket-dep-store` already held. The unit now sets it
(`systemd/casket-auto-update.service`, same as it already did for PATH) and
the fallback warns loudly. Moving a stray store off the root fs does NOT
free the space, because collect-deps hardlinks store → stage: the stage's
link keeps the data alive until the work dirs themselves are deleted.

`$CASKET_SUBMODULE_STORE` is the same trap: staging is store→stage hardlinks,
so a store on a different fs from the stage degrades to full copies.

`$CASKET_GIT_STORE` (git source tarballs, optional) sidesteps it: when the
store is on another filesystem the per-minor `10-git/` / `20-git/` entry is a
**symlink** into the store rather than a copy. Deleting the store therefore
leaves dangling links; the next fetch notices (the verify step follows the
link), removes them and re-downloads. See "Storage tiers" in
[operations.md](operations.md#storage-tiers).

### Manifest matching quirks

Real repos do not use textbook filenames: openshift/ironic pins in
`python-requirements.okd`, agent-installer-ui locks with a **berry** yarn.lock
(`resolution: "pkg@npm:1.2.3"`, no URL at all — the tarball URL has to be
rebuilt from the registry layout). Manifest matching is fnmatch, not fixed names.

proxy.golang.org 404s without the module-path case encoding (`Azure` →
`!azure`), for both the module path and the version.

go.sum lists every version in the module *graph*; Go's MVS compiles exactly one
per module path. Keeping them all pulled 1.9G of unused azure-sdk-for-go
(v46/v57/v67/v68) into a single operator casket, so `resolve_go_sum` keeps the
max per path. (Across trees the union barely shrinks — different components
legitimately select different versions.)

Unpinned requirements (`>=`, or bare names) have no single right answer offline.
They are NOT silently dropped: the manifest is named in DEPS-uncovered.txt.

Vendored trees fetch nothing but are NOT absent: until 2026-12 `scan_tree`
skipped any Go/Rust tree with a `vendor/` dir, which left ~145 of Phase A's 150
Go trees out of DEPS.tsv entirely — invisible to `find_dependency_users`, the
exact tool used for CVE impact. They are now listed with `status=vendored`
(Go from `vendor/modules.txt`, which is the *selected* version per module, not
go.sum's whole graph; a replace onto a local path is skipped). Caskets built
before that still lack those rows until re-run through `repackage-add-deps.sh`.

Lockfile coverage (`deplib.MANIFESTS`): Cargo.lock, go.sum, package-lock.json,
npm-shrinkwrap.json, yarn.lock (classic + berry), pnpm-lock.yaml (v5/v6/v9:
the key format differs per version, and v9 repeats peer variants under
`snapshots:`, which is ignored), poetry.lock, uv.lock (uses the sdist URL uv
recorded), Pipfile.lock (`default` only — `develop` does not ship), and
`*requirements*`. Edge cases were cross-checked against hermeto's package
managers; hermeto itself is not a drop-in (it needs `.git` and fails fast on an
unpinned manifest, where this pipeline must be best-effort). poetry/uv/Pipfile
git sources fetch the github archive at the pinned commit; `directory`/`path`/
`editable` sources are in-tree and skipped.

`meta/sbom.cdx.json` (CycloneDX 1.5) is written from the same rows as DEPS.tsv:
one `application` per tree, one `library` per PURL, every lockfile row whether
its source landed or not (`casket:status` says which). It carries no timestamp
unless `SOURCE_DATE_EPOCH` is set, so identical input gives identical bytes.

### One malformed lockfile must never abort a casket

`scan_tree` yields a resolver exception instead of raising it and
`collect-deps.py` guards each tree, so a bad manifest costs only its own deps
and is named in DEPS-uncovered.txt. This was learned the expensive way: a
`"resolved": false` (legal in npm lockfile v1) in one community operator
crashed seven caskets, ~7h of rebuild.


## Submodule collection

### GitHub archive ships empty submodule dirs

A GitHub `/archive/<sha>.tar.gz` is `git archive` output, and `git archive`
writes a gitlink as an **empty directory**. Nothing in the tarball carries the
submodule's content *or its pinned commit*, so every tree that uses submodules
reached the caskets as build glue with the code missing. Reported as "ZTWIM's
operator implementation is inaccessible", and ZTWIM is the worst shape of it:
`openshift/zero-trust-workload-identity-manager-release` is **nothing but**
8 Containerfiles, a Makefile and 5 empty submodules, so the CRDs
(`api/v1alpha1/*_types.go`, `bundle/manifests/*.yaml`) and the controllers
(`pkg/controller/*/`) were absent from all 5 minors that claimed to carry it.
It is not a ZTWIM bug and not an OpenGrok bug: a fleet scan found **1052 trees
with `.gitmodules` and all 2543 of their submodule dirs empty**, across
`4.14-4.22` operators (59-73 each) and layered (`cluster-observability-operator`
44 each) — including `openshift/cert-manager-operator`,
`rhobs/observability-operator`, `openshift/monitoring-plugin`,
`openshift/thanos`, `korrel8r/korrel8r`. Only **153 distinct submodule repos**
and 9 non-GitHub refs, so it is cheap to close.

`scripts/collect-submodules.py` (+ pure resolvers in `scripts/submodulelib.py`,
tests in `tests/test_submodules.py`) runs on the STAGE tree just before
`collect-deps.py` — so one implementation serves Phase A, B, certified,
community and B-operand, and the filled-in trees then get their own deps
collected too. It fills each empty dir and writes `meta/SUBMODULES.tsv`
(component | path | repo | ref | exact | status) plus
`meta/SUBMODULES-uncovered.txt`. `CASKET_COLLECT_SUBMODULES=0` skips it; it
never fails the build.

### Pinned commit recovery via GitHub API

- The pinned commit is **only** in the parent's tree object, as a **mode
  160000** entry: `api.github.com/repos/<slug>/git/trees/<sha>?recursive=1`.
  The *contents* API is useless for this — it reports a submodule as type
  `"file"` with the submodule's own sha in a field that looks like a blob.
- That means one API call per parent tree, and **unauthenticated GitHub allows
  60/hour** while a single operators casket needs ~70. Without
  `GITHUB_TOKEN`/`GH_TOKEN` almost everything silently degrades to the
  `.gitmodules` **branch head**, which is whatever is there today and not what
  was built. Those rows are fetched anyway but recorded `exact=0` and logged
  APPROX — the same exact/approx split `phase-b-operand-fetch-source.sh`
  already uses. The script warns loudly when the token is missing, and
  `casket-auto-update.sh` falls back to `gh auth token` so the unattended run
  needs no token file (a user unit runs as the invoking user, so
  `~/.config/gh` is readable); an exported `GITHUB_TOKEN` still wins.
- URL forms in the fleet are 3: `https://github.com/o/r(.git)` (2507),
  scp-style `git@github.com:o/r.git` (27), and `https://gitlab.com/...` (9).
  The gitlab ones are named in SUBMODULES-uncovered.txt, never dropped.
  Relative URLs (`../peer.git`) resolve against the *superproject's remote*,
  so `../../other/peer.git` legitimately crosses to another owner.
- Never overwrite a submodule dir that already has content — some trees do
  ship a populated one, and the archive is the authority there.

### Filled submodule trees are invisible to the index

(2026-09-07) `git/INDEX.tsv`, `by-component/` and `by-repo/` name only the
top-level dir, which for these trees is the wrapper (`<name>-release`). A
JANUS source-trace run concluded "the Red Hat ZTWIM operator is not in the
casket" off `resolve_component`, having found only the wrapper's
`openshift/spiffe-spire` submodule — while the operator's `api/`,
`pkg/controller/` and `bundle/manifests/` sat one level down in the same
tree, in all of 4.18-4.22. `mcp/backends.py` now reads `meta/SUBMODULES.tsv`
alongside the indexes in `resolve_repo`/`resolve_component`/`list_components`
(tests: `tests/test_mcp_resolve.py`): rows whose dir is not on the mount are
dropped, one `(repo, ref)` reachable under several sibling wrappers collapses
to one hit, and `exact=1` outranks a branch-head row. The **permalink** is the
other half of the trap — INDEX.tsv's repo/ref for a submodule path points at
the wrapper, which does not contain the file; use the SUBMODULES.tsv row's own
repo/ref. Neither the caskets nor OpenGrok changed, only the resolution.

**OpenGrok staging lifts wrapper submodules (2026-09-28).** OpenGrok always
indexed the filled submodules, but under the wrapper: ZTWIM's operator was at
`layered-4.20/openshift-zero-trust-workload-identity-manager/zero-trust-workload-identity-manager/zero-trust-workload-identity-manager/`,
and with two wrapper builds in the product every submodule was indexed twice.
`opengrok/scripts/promote-submodules.py` (called from stage-sources.sh for the
repos in `config/opengrok-promote-submodules.txt`) links each filled
submodule at the product level once per (repo, ref). It stages the wrapper as a
directory without its submodule dirs. When two builds pin different commits,
the plain name goes to the build whose `INDEX.tsv` component list contains that
name, and the other gets `-<ref>`. The tree's own name cannot decide this:
cert-manager-operator's build sits in `jetstack-cert-manager-<sha>`. Only true
wrappers are listed. A normal repo that happens to carry a submodule keeps it in
place.

**A hand-run build without a GitHub token ships branch-head submodules
(2026-09-28).** `casket-auto-update.sh` has always borrowed `gh auth token`.
The 09-26 manual `casket-build.sh --apply` of all b-operand minors did not, and
it logged `WARNING: no GITHUB_TOKEN/GH_TOKEN` per product and carried on.
4.16-4.22 went live with 32-51 `exact=0` submodules per minor. ZTWIM's operator
was among them: `release-1.1` head instead of the pinned `d4b265f2`, which
`gh api repos/openshift/zero-trust-workload-identity-manager-release/git/trees/612309a974bd`
returns fine with a token. `ensure_github_token` in lib.sh is now shared by both
entry points, and `casket-build.sh --apply` refuses a/b/b-operand without a token
unless `--allow-no-token` is given.

**The same hand run also missed the unit's stores (2026-09-28).**
`casket-auto-update.service` set `CASKET_DEP_STORE` and `CASKET_SUBMODULE_STORE`
with `Environment=` lines, which only the unit sees. The 09-26 hand run fell back
to `dep-store/` inside the repo and wrote 147G + 34G of cache to the root fs. It
also re-downloaded everything `/mnt/hdd/casket-dep-store` held: the 07-31
incident again, through a different entry point. The casket contents were
unaffected (4.20 unique deps 30,771 vs 30,806). Both stores now live in
`~/.config/casket/build.env`. The unit loads it with a required
`EnvironmentFile=`, `casket-build.sh` loads it through `load_build_env`, and
`--apply` stops while either is unset. The general lesson: anything the unit
sets for the build belongs in that shared file, not in the unit.

### Certified/community catalogs were NOT backfilled (decision 2026-09-07)

They are the 18 caskets built before submodule collection existed, and the
obvious follow-up — run `repackage-add-submodules.sh` over them — was started
and abandoned after the first artifact came back `filled 0/0`. Certified cannot
be filled at all: the parent commits are konflux-internal (`git/trees` 422) so
nothing pins, and their `.gitmodules` carry no `branch` for `plan_submodules`
to fall back to; what is missing is mostly Hugo doc themes (`asmacdo/docsy` x89
fleet-wide, `h-enk/doks` x45, `citrix/devdocs-theme`). Community does fill —
WMCO writes `branch = release-<minor>` — but its submodules are
`openshift/{kubernetes, ovn-kubernetes, cloud-provider-aws,
cloud-provider-azure, containernetworking-plugins}`, which the same minor's
**payload** casket already carries at the exact release commit, so the backfill
would add ~1.5G per casket of larger, less accurate duplicates (the same
reasoning that rejected symlinking Phase A into b-operand). Cost would have
been ~5-10h of repack, ~82G, and 18 production mount swaps.

`scripts/report-submodule-gaps.py` records the gap instead: 858 empty dirs
across 79 mounts, 181 of which name a repo another casket carries, written to
`docs/submodule-gaps.{md,tsv}` with an `elsewhere` column
(`<mount>:by-repo/<alias>`) so a tracer is sent to the right casket rather
than concluding the code was never collected. It is read-only and takes ~5
min over the fleet; re-run it after a rebuild. Tests:
`tests/test_submodule_gaps.py`. Note the gap is not catalog-only — Phase A
patch mounts show 2-4 empty dirs each (`driver-toolkit` →
`openshift-psap/kmods-via-containers`, `cluster-node-tuning-operator` →
`redhat-performance/tuned`), and the operators caskets still carry 6-9 each:
the stable 422 class that no API call can recover.

### Backfill sizing and rollout numbers

Backfill into already-built caskets without re-fetching component source:
`scripts/repackage-add-submodules.sh -m <mount> -o <out.sqfs.xz>` overlays the
fetched trees on the read-only mount and re-runs mksquashfs (same trick as
repackage-add-deps.sh). Overlayfs **merges** a plain upper dir with its lower
counterpart, which is exactly why the files land inside the existing empty
dirs with no whiteout needed.

A one-off driver (`scripts/backfill-submodules-operators.sh`, removed
2026-10-02; see git history) did the first rollout. **Backfilled 2026-08-19**: the five Phase B operators caskets
(`b-4.18`-`b-4.22`) as `casket-20260819-ocp<minor>-operators.sqfs.xz`.
Those artifacts have since been superseded — submodule collection now runs in
the normal pipeline, so the 2026-08-28/29 auto-update built it in from the
start, and that is what went live on 09-01. The backfill numbers are still the
ones to reason about when sizing a repack: 327/327 submodule dirs filled, 269
exact / 58 APPROX, ~16 min per casket (the repack, not the fetching,
dominates) and **+233-258 MB compressed each** — the whole fix costs about a
tenth of what the deps layer did. Nested rounds mattered: 44 of the 327 came
from depth 2-3 (`jaeger/idl/opentelemetry-proto`,
`cloud-api-adaptor/podvm-payload/kata-containers`), all exact, and no depth-4
chain exists in this set.

Two things this rollout settled:
- The APPROX rows are **not** a token or API problem. `git/trees/<sha>` answers
  **422 "Invalid object requested. SHA must identify a commit or a tree."**
  (and 404 without `recursive=1`) for `openshift/loki`,
  `openshift/ocp-release-operator-sdk`, `apache/camel-k` — the labelled commit
  simply is not on public github, the same konflux-internal-SHA class as the
  b-operand gap above. No API call can recover it; the branch head is the only
  answer and `exact=0` is the honest record. It is a stable ~11-12 per casket.
- **4.21 was never affected, and not because it was fixed.** Its INDEX row
  resolves to `openshift/zero-trust-workload-identity-manager` *directly* with
  an empty ref (dir `...-head`, a branch-head fetch), not to the `-release`
  wrapper the other four use, so the operator code was already at the top
  level. Verifying with a path pattern that assumes the `-release` layout
  reports a false zero for it — check which repo the minor actually resolved
  to before concluding a casket is empty.


## OpenGrok

### keep-patches cap and the variant-key trap

(2026-07-29) `config/opengrok-minors.txt` carries a `keep-patches: N` cap that
`stage-sources.sh` applies to the patch-scoped projects (`ocp-*`,
`srpms-*`); **production runs `keep-patches: 1`** — only the newest
z-stream of each indexed minor is in OpenGrok. Phase A keeps every z-stream —
then as one additive mount per patch, since #40 as `by-ocp/<patch>/` views in
one per-minor casket — so nothing was bounding the OpenGrok project list. Measured cost of one
`ocp-<patch>` project: 19G index + 14G xref = **~33G of SSD**, against 2.6G
of HDD for the casket itself; at ~1-2 z-streams/month across 3 indexed minors
that was ~100-200G of SSD per month against 648G free. Capped-out patches stay
mounted and stay searchable via ripgrep/casket-mcp — only the index skips them,
so patch-to-patch diffing within one minor now goes through casket-mcp instead
of the web UI. Dropping a patch orphans its `/srv/opengrok-data/{index,xref}/
<proj>`; `stage-sources.sh` reports those and deletes them via a
reviewed prune plan (`--plan-out` / `--apply-plan`, opengrok/README.md). Pure logic in `opengrok/scripts/lib-stage.sh`, tests in
`tests/test_stage.sh` (the trap: `sort -V`, not lexical — 4.22.10 outranks
4.22.5, and a lexical sort would drop the newest z-stream).

**(2026-08-13) The cap key is `<minor><-variant>`, not the bare minor.** a-rpm
publishes the node-OS extensions layer as its own tree,
`by-ocp/<patch>-extensions/`, so `stage-sources.sh` sees two versions that
share a minor and are *not* z-streams of each other: `4.20.32` is the
568-package default-install set, `4.20.32-extensions` the 67-package layer on
top. Grouped under the bare minor they compete, and `sort -V` ranks
`4.20.32-extensions` **above** `4.20.32` — so production's `keep-patches: 1`
kept the extensions tree and silently dropped the base one. kata would have
been indexed at the price of every default-installed package. Each track now
keeps its own newest N (`track_of` exposes the same key for the skip log,
which until then printed a minor that was not what the decision was made on).
Any future variant (`-el10`) inherits this for free.


**Minor-named projects (2027-01, #53)**: even capped, a patch-named project
(`ocp-4.22.26` -> `ocp-4.22.27`) meant every z-stream bump built a fresh ~33G
index and orphaned the old one. Under `keep-patches: 1` the project is now
`ocp-<minor>` / `srpms-<minor>[-variant]` (patch recorded in
`<proj>/_version.txt`; `lib-stage.sh project_name`), so a bump re-points the
same project and OpenGrok re-indexes in place. Any other cap keeps
`ocp-<patch>` names: naming only the newest after the minor would rename the
previous newest on every bump, a full index on top of the in-place one. The
first restage after the switch orphans every old patch-named project once;
clear them with the usual prune plan. Until a bump's re-index finishes, the
index still describes the previous patch while the files are the new one;
casket-mcp marks OpenGrok hits whose line no longer matches the file
`stale: true` and reports each hit's patch as `version`.

### Never rm -rf the staging tree while the container is up

(2026-07-30) `/srv/opengrok-src` is bind-mounted into `casket-ocp-grok`, and a
bind mount resolves to an **inode**, not a path — `rm -rf $STAGE_DIR && mkdir`
leaves the container looking at the deleted inode, `/opengrok/src` reads as
empty inside, every project disappears from the webapp and **every**
`/xref/...` 404s, including fully-indexed projects nobody touched.
`stage-sources.sh` now clears the children and keeps the directory. **(2026-12)
It no longer clears anything in place either:** it builds a new generation
under `/srv/opengrok-src.gen/` and atomically re-points per-project symlinks,
so the root keeps its inode and the container never sees a partial tree (see
opengrok/README.md, "Staging generations"). Do not "simplify" that into making
`/srv/opengrok-src` itself the swapped symlink: podman resolves a symlinked
bind source once, and OpenGrok canonicalises its source root, so the container
would stay pinned to the generation current at its creation. The index
under `/srv/opengrok-data` is never affected, which is what makes this so easy
to misdiagnose as "not indexed yet" (it was, for an hour). Tell them apart with
`podman exec casket-ocp-grok ls /opengrok/src | wc -l` against the host count;
`/xref/` answering 200 while `/xref/<known-indexed-project>/` 404s means an
empty project list, not a missing index. Recovery is a container recreate:
`SKIP_STAGE=1 WORKERS=4 opengrok/scripts/run-opengrok.sh` — run it under
`systemd-run`, because the script does `podman rm -f` before `podman run` and
losing the shell in between leaves no container at all.

**(2026-08-13) That means `systemd-run --user`, never `sudo systemd-run`.**
SELinux is Enforcing here and a system unit runs as `init_t`, which may not
execute a script labelled `user_home_t` — anything under `/home` dies at
`status=203/EXEC` with `avc: denied { execute }` before a single line runs.
The same applies to `--property=StandardOutput=file:` pointing anywhere under
`/tmp` (`209/STDOUT`, `user_tmp_t`); let it go to the journal instead. The
working form for a root-needing script is to keep the unit in the user manager
and put sudo *inside* it:

    systemd-run --user --unit=casket-stage --collect \
      /usr/bin/sudo -n /home/<user>/ocp-source-collector/opengrok/scripts/stage-sources.sh

Read its output from the **system** journal, not `journalctl --user` — sudo
re-execs as root, so the lines land with `_UID=0`. `run-opengrok.sh` itself
needs no sudo (podman here is rootless, owned by the invoking user), so for
that one a plain `systemd-run --user` is enough. Both failure modes abort
*before* the script starts, so a botched invocation is harmless — but it looks
exactly like the script failing.

**(2026-09-15) The same rule governs *installed* system units, not just
`systemd-run` — and it cost a two-day outage.** `casket-mounts.service` lives
in `/etc/systemd/system/` and named its script directly
(`ExecStart=/home/<user>/ocp-source-collector/scripts/casket-mounts.sh
--apply`). It had been running fine through the 2026-09-11 boot, so nobody
connected it to the 2026-08-13 note above. Which label let `init_t` exec it
until then is not recoverable after the fact — what is certain is that a
throwaway `podman run -v ~/ocp-source-collector:…:Z` relabelled the whole tree
to `container_file_t:s0:c405,c705` (no `:Z` appears anywhere in this repo's own
scripts, and no surviving container carries that MCS pair), and that from the
next boot the unit failed `203/EXEC` every time. The blast radius is much wider than
the unit: **0 of 87 squashfs mounted**, so `/srv/sources-*` were all empty,
`casket-mcp` answered on :8765 while serving nothing, and `opengrok.service`
spun in `activating (start-pre)` for 1356 restarts because its `ExecStartPre`
polls `casket-mounts.service` — taking `:8080` `/xref/` down with it.

**`restorecon` alone does NOT fix this, and the second failure looks identical.**
`restorecon -RF` restores the policy default `user_home_t`, which `init_t` also
may not execute, so the service fails with the same `203/EXEC`. Do not read
that as "the relabel didn't take" — check the AVC's `tcontext`, which changes
from `container_file_t` to `user_home_t`. The actual fix needs no SELinux policy
change at all: `init_t` *may* read `user_home_t`, so exec `bin_t` and pass the
script as an argument —

    ExecStart=/usr/bin/bash /home/<user>/ocp-source-collector/scripts/casket-mounts.sh --apply

Patch it in **both** `systemd/casket-mounts.service` and the sed in
`scripts/install-mounts-service.sh`: the installer rewrites `ExecStart` wholesale,
so fixing only the installed unit is silently reverted by the next reinstall.
`tests/test_config_syntax.sh` now fails the build if a system unit in `systemd/`
execs anything outside `/usr`, `/bin` or `/sbin`, or if the installer drops the
interpreter. User units are exempt — they run in the user's own domain, not
`init_t`, which is why `casket-auto-update.service` may name its `%h` script
directly.

### Symlink cycles hang the indexer silently, forever

(2026-08-08) OpenGrok's post-index cleanup — `IndexDatabase.finishWriting`
→ `PendingFileCompleter.completeDeletions` → `tryDeleteParents` →
`findFilelessChildren` — walks with plain `java.io.File`: `isFile()` follows
symlinks, anything else is recursed into, and there is **no cycle check and no
depth limit**. It logs nothing while doing this. Presentation: one
`opengrok-reindex-project` left running, one thread at ~94% CPU, no new xref
files for hours, `Sync starting` with no `Sync done`. It looks exactly like a
slow index and it never completes — the job has to be killed by hand (kill the
indexer JVM by explicit PID; `pkill -f` matches your own shell here). Note this
only fires on a **re-index that has deletions**: `tryDeleteParents` runs over
the parents of deleted xref files, so a first-time full index never trips it.

Diagnosis that actually separates hung from slow, in order: thread CPU vs
process CPU from `jstack` (`cpu=` per thread) tells you whether one thread is
burning everything; GC thread CPU rules out a heap death-spiral (here G1 Conc
was ~32s against 2h47m in the walker, so GC was innocent despite a 97%-full
8G heap); then sample the recursion depth twice — real source trees bottom out
around 25, and 51 → 52 over several minutes means unbounded descent, not work.

The 4.22 culprit was **fwupd-2.0.19's mock sysfs fixture** (`src/tests/sys/`):
`sys/class/<cls>/<dev>` → `../../devices/.../<dev>`, whose `subsystem` link
points back at `../../../class/<cls>`. Visited dirs per depth grew 1.72x per
level (396 → 10151 between depth 15 and 21); at the depth 52 the JVM had
reached, that level alone is ~4.7e11 directory visits. criu's `compel → .` is
a real self-referential link in the same casket but is **not** the cause —
the indexer rejects it, so it never reaches xref. Only 4.22 was affected;
4.18/4.20 carry older fwupd without the fixture.

**fwupd was not the only one.** A full scan of all 18 staged projects the same
day found **54 cycles across 12 of them**, every one a landmine waiting for a
re-index with deletions in that subtree: `testdata → .` in systemd (all three
`srpms-*`), `compel/include/uapi/compel → .` in criu, hypershift vendoring
itself at `hack/workspace/hypershift` (three `ocp-*` plus `layered-*/mce`),
flux's and kn-plugin-func's deliberate symlink test fixtures, and
sriov-network-operator's `.gopath` GOPATH shim. Do not assume a project that
has indexed cleanly for months is clear — it only means nothing has been
deleted under its cycle yet.

Two guards, because the ignore list alone is whack-a-mole:
`config/opengrok-ignore.txt` is fed to the indexer as `-i <pattern>` by
`run-opengrok.sh` — 7 patterns cover all 54, verified by replaying
`Filter.addPattern`'s semantics over the scan output (a match on the link *or
any ancestor* is enough, since the indexer then never descends). Prefer the
glob form anchored on the component name (`d:*/systemd-*/test/testdata`) over
a bare suffix: it is version-proof across z-stream bumps and cannot collide
with an unrelated project's `test/testdata`. And
`opengrok/scripts/find-symlink-cycles.py` scans the staged tree for cycles at
the end of every `stage-sources.sh` run (ancestor-inode match, plus a global
visited set — without it the scan hangs exactly like the indexer it protects;
~15 min over the full tree, `SKIP_CYCLE_CHECK=1` to skip; tests in
`tests/test_stage.sh`). It reports, it does not edit the ignore list — which
source stops being browsable is a judgement call. Removing an already-poisoned
project's xref subtree by hand is part of the fix: the ignore stops the
indexer entering the tree, but a cleanup walk over xref that is already cyclic
hangs the same way.

Two numbers worth having straight: a **re-sync of all 18 projects after a
source change takes ~6 minutes**, not the ~10h quoted elsewhere (that is
a from-scratch build of the whole index). And the indexer logs
`markProjectIndexed ... 401 Unauthorized` on every run; searches still work as
long as `configuration.xml` was saved, but that is the same warning behind the
silent 0-hit failure, so after any restart verify a real query returns hits
rather than trusting an xref 200.

### --disableRepository only governs detection, and the persisted config outlives it

(2026-09-12) The search page listed four unreachable CVS repositories —
`srpms-4.20.32-extensions` and `srpms-4.22.8-extensions`, each with
`telnet/CVS` and `libtelnet/CVS`, all showing N/A for parent branch and
current version. They are real: the RHEL telnet SRPM extracts a 1998 checkout
of netkit-telnet with its CVS metadata intact (`Root =
:ext:jbj@devserv:/mnt/devel/CVS`, a Red Hat internal host long gone), and
OpenGrok registers any `CVS/` directory as a repository. telnet reaches the
node only through the extensions layer, which is why neither base `srpms-*`
project shows it.

Adding `--disableRepository CVS` to `INDEXER_OPT` is necessary but **does
nothing on a host that already has them**. Two separate facts:
- The flag stops the indexer *detecting* a repository. It does not remove one
  the webapp already knows about, and `opengrok-reindex-project` (the
  per-project sync `start.py` actually runs) never re-scans the repository list
  nor writes `disabledRepositories` back to the webapp. The indexer's own log
  says `Done invalidating repositories (0 valid, 0 working)` while the webapp
  keeps serving all four — the two configurations are simply different.
- `configuration.xml` lives in `ETC_VOLUME`, so the bare-config generation that
  *would* apply the flag (`create_bare_config`, which passes `INDEXER_OPT`
  alongside `-S -W <config>`) only ever runs when that file is absent. A
  container recreate does not re-run it. **So the committed flag is the whole
  fix on a fresh host, and no fix at all on this one.**

The cheap repair is one REST call against the running webapp (token in
`/srv/opengrok-etc/webapp_api_token`), then persisting the result the same way
`start.py`'s `save_config()` does — `GET /api/v1/configuration` written to the
file. No reindex, no restart, so the 0-hit startup race is never in play:

    T=$(sudo cat /srv/opengrok-etc/webapp_api_token)
    curl -X PUT -H "Authorization: Bearer $T" -H 'Content-Type: application/json' \
      -d '["GitRepository","PerforceRepository","CVSRepository"]' \
      http://localhost:8080/api/v1/configuration/disabledRepositories
    curl -H "Authorization: Bearer $T" http://localhost:8080/api/v1/configuration \
      > /tmp/c.xml    # verify, then install over /srv/opengrok-etc/configuration.xml

Setting `disabledRepositories` alone is enough — applying the configuration
re-validates the repository list, the disabled type fails to instantiate
(`Failed to instantiate internal repository data for CVS in ...`) and the
entries drop out. `PUT .../configuration/repositories` with `[]` is not needed.
Verify before installing the file: well-formed XML, `CVSRepository` present,
the offending paths gone, and the **same Project count as the file it replaces**
(21 here) — a config that silently loses projects is the 0-hit failure by
another road. Back the old one up (`configuration.xml.bak-<date>`); the next
sync's `save_config()` rewrites the file from webapp memory, which now agrees.
The source stays fully searchable throughout — `full:telnet` still returned 348
hits in `srpms-4.22.8-extensions` after the change; only the repository
registration went away.

### Hand-run per-project reindexes: stale search, and a swapped casket stays invisible

Two lessons from re-indexing the `layered-*` projects in place with the same
`opengrok-reindex-project ... -P <project>` command `start.py` runs, instead
of re-running `run-opengrok.sh`. **After changing staging or swapping a casket,
use the documented update: `SKIP_STAGE=1 INDEXER_JAVA_OPTS=-Xmx2g
CATALINA_OPTS=-Xmx32g ./scripts/run-opengrok.sh` (opengrok/README.md).**

**The container never sees a casket swapped after it started (2026-09-27).**
`run-opengrok.sh` bind-mounts each `/srv/sources-*` into the container, and the
propagation is `rprivate`. When `casket-swap.sh` unmounts the old squashfs and
mounts the new one at the same path, the host sees the new casket. The
container keeps the old one, and the old loop device stays busy. After all 9
b-operand minors were rebuilt, an in-place reindex of `layered-4.18/4.20/4.22`
"finished with success" in 20-25 min each. But it had indexed the **old**
casket content. The 11-16 trees per minor whose names changed were dangling
inside the container and were never indexed. For example, the container still
listed `machine-deletion-remediation-rhel9-operator-vrelease` while the host
had `-v0.5.0`. Check with `podman exec casket-ocp-grok ls <mount>/<product>/git/`
against the host. Recreating the container was the only fix then. **(2026-12)
`run-opengrok.sh` now binds the casket parent `/srv` once with `ro,rslave`, so
host-side mounts and swaps propagate into the running container.** This needs
`/srv` on a shared host mount (`findmnt -o TARGET,PROPAGATION -T /srv`). A
container created with `OPENGROK_MOUNT_MODE=per-mount`, or before this change,
still has the old `rprivate` binds and still needs a recreate. Check which one
you have with `podman inspect casket-ocp-grok --format '{{json .Mounts}}'`
(look for `"Propagation":"rslave"` on `/srv`).

**The recommended `-Xmx2g` is too small for a layered project with heavy churn
(2026-09-27).** That recreate's startup sync logged `Sync done`. But all three
`layered-*` indexers had died with `OutOfMemoryError: Java heap space` in
Lucene's `HitQueue`/merge threads (`Indexer command for project layered-4.18
failed (return code 1)`). `Sync done` does not mean every project succeeded.
The index stayed at its last commit: layered-4.18 still served the removed
`-vrelease` tree and none of `-v0.5.0`, although xref for the new tree had
already been written. Re-running those projects one at a time inside the
container with `opengrok-reindex-project -J=-Xmx8g ... -P <project>` is what
worked. Earlier single-project runs at the container's own `-Xmx8g` never hit
this. Grep the sync output for `failed (return code` after every recreate.
`layered-4.18` fails even a no-change sync at `-Xmx2g`: the restart after that
reindex OOMed it again. Its index was left intact, but at that heap no startup
sync will ever pick up a change to it. Resolved on 09-27 by moving to
`INDEXER_JAVA_OPTS=-Xmx8g WORKERS=3 CATALINA_OPTS=-Xmx24g`: 3 x 8 + 24 = 48G
of 60G, even when all three layered projects sync at once. These are now
run-opengrok.sh's defaults and the README's recommended command. The first
recreate with them synced all 21 projects in 51 min with no failed project, and
host RAM peaked at 35G used.

After a hand-run reindex, the webapp can still serve the previous index. That
happened to layered-4.18 on 09-27 and to layered-4.20/4.22 on 09-25. Restart
the unit with `systemctl --user restart opengrok.service`: the webapp reopens
every index and the startup sync has nothing left to do.

**Search kept the old paths after a staging-only change (2026-09-25).** After
the `_not-collected/` / `_sidecar-only/` regroup (caskets unchanged), all three
projects logged `Indexer finished with success` and xref showed the new layout.
Search on `layered-4.20/4.22` still returned every stub at its old path, and
`Couldn't read summary from ...` filled the webapp log. It was "fixed" with
`PUT /api/v1/projects/<p>/indexed`. **Do not repeat that.** The README forbids
it: the endpoint forces a full suggester rebuild, which has ended in
`OutOfMemoryError` on this host. Five such calls on 09-25/27 happened to pass
without incident. That is luck, not evidence it is safe.

To verify either case, search for a phrase that only the moved or renamed files
contain, and check the returned paths as well as the count. The count was 29
before and after the regroup, because the same stubs matched under the old
paths. Also compare the staged trees against `/srv/opengrok-data/xref/<project>/`:
a tree without an xref directory was not indexed.


## B-operand source coverage

### Empty git/ causes and resolution strategies

(2026-07-30) Reported as "OpenGrok isn't indexing
layered-4.18/service-registry-operator"; it was never an indexing bug. 97 of
146 layered-4.18 products (97/149 in 4.20, 89/138 in 4.22) had an **empty
`git/`**, and `stage-sources.sh` created the project dir anyway, so
`/xref/<proj>/<name>/` 404'd. Three distinct causes, and only the first is
"no source exists":
- 39 products: no source-ish label on any image (`z:none`) — ISV images.
- 49: resolved to `openshift/*` but the labelled commit 404s on public github
  (internal konflux SHA). **Do not assume Phase A covers these** — of the 82
  unfetchable repos only **17** are in the payload; metallb, sriov-\*, velero,
  ViaQ/\*, migtools/\* are layered-only.
- 9: same, on non-openshift repos (migtools, open-telemetry, ViaQ).

Fixes: `stage-sources.sh` writes a `SOURCE-NOT-COLLECTED.txt` naming the
per-component reason (and the `ocp-<minor>` project when the payload happens to
have that repo) instead of an empty dir — symlinking the Phase A copies in was
rejected at ~20G of SSD per minor for 1.6G of shared infra source.
Since 2026-09-25 those notes live in `layered-<minor>/_not-collected/<product>.txt`.
Products that only carry payload-repo sidecars are grouped under
`_sidecar-only/` (lib-stage.sh `payload_only`). Mixed in at the top, the 29
stubs and 25 sidecar-only products made 4.20's listing unreadable, and
`cephcsi-operator/ose-kube-rbac-proxy` read as the product's own source. The
sidecars are regrouped, never dropped: 0 of 25 carried the payload commit.
`phase-b-operand-fetch-source.sh` now walks `candidate_source_urls` instead of
just sha→`v<ver>` (probe: 156/156 unfetchable 4.18 repos get *something*), but
155 of those 156 only answer on a **branch head**, so every non-exact hit is
logged `APPROX` and recorded in `meta/git-fetched.tsv` (`exact=0`) with
MANIFEST totals split `source_exact`/`source_approx`/`source_fetch_failed`.
A resolved count alone is not coverage. New in `lib-resolve.sh`: the ".0
release of that MAJ.MIN" tag (KMM 2.6→v2.6.0, otel 0.152.1→v0.152.0),
`release-<product-minor>` branches (MTC 1.8.15→release-1.8), Apicurio's
`<ver>.Final`. New in the resolver: `INFRA_REPOS` rejects
`konflux-ci/mintmaker` — all four KMM images label the build bot as their
source, and rule (c) was happily accepting it (method `z:infra-label`, never a
silent drop); `tag-csv` mode takes the version from the operator's CSV for
images carrying no version label at all (apicurio). 22 z:none components
mapped, each verified by probing the chain; products whose only hit was
main/master (amq-broker, strimzi, noobaa, 3scale, Quay, Kuadrant
sub-components) are left unmapped **on purpose** and the reason is in the code.

**Deployed 2026-08-01**: all 9 minors rebuilt and swapped live. Products with
real source per minor: 4.18 **49 → 121**/146, 4.20 52 → 120/149, 4.22 49 →
111/140. For 4.18's 1355 operand images, 769 resolve and **767 now have a
tree** (457 exact, 310 approximate, 2 unfetchable) where before nearly every
rescued row failed to download. The rebuild averaged ~1.5h/minor, not the
~8h/minor first guessed from an early sample — most of a minor is SKIPs of
already-fetched tarballs. Remaining gaps are the honest ones: 25 products in
4.18 still have no public source at all.

### Phase B resolution overhaul (2026-06-09)

The "empty `ref` but valid `csv_repo`" NO_SOURCE cases were three independent
bugs, now fixed — 4.18 jumps from 34 → 110 unique source dirs. See
`docs/archive/phase-b-uncollected-plan.md`:
- `phase-b-fetch-bundles.sh` no longer drops operators whose CSV lacks a
  `containerImage` annotation (was excluding ~30/122 incl.
  serverless/pipelines/compliance).
- `phase-b-resolve-v2.sh` adds per-repo ref strategies (gitops `v<MAJ.MIN>.0`,
  maistra `maistra-<ver>-dev`, serverless `release-<product-minor>`, compliance
  branch) and fixes the empty-ref bug (NOT xargs — `IFS=$'\t' read` collapses
  consecutive tabs, blanking fname; guarded with a `_NONE_` sentinel).
- `phase-b-package.sh` prefers `git-v2.tsv` for meta/MANIFEST/INDEX so
  by-component/by-repo cover the rescued operators.
- Pure resolution logic extracted to `scripts/lib-resolve.sh` with regression
  tests (`tests/`, run in CI), and `dl_one` walks `candidate_source_urls` from
  there (`phase-b-resolve-v2.sh:210`).

Structural limit (unchanged): per-minor non-github CSV repos
(`access.redhat.com/containers/...`, `www.redhat.com`) can't be rescued. Two
remaining hard cases need version mapping: pipelines (product v1.22 ↔ tektoncd
v0.79) and compliance (RH ahead of public tags).

### Non-version `version` labels and duplicate trees (2026-09-26)

Two separate faults showed up in the tree names on the OpenGrok layered listing.

- **`-vrelease` / `-v.`**: some images set the `version` label to `release`
  (machine-deletion-remediation, multicluster-globalhub-*, korrel8r) or to `.`
  (web-terminal-tooling, 4.19 and later). `parse_version_tag` passed those
  through. For `tag-csv` components the bad value also took precedence over the
  CSV version. So machine-deletion-remediation got the tarball
  `...-vrelease.tar.gz` and a fetch of the **main branch head**, although tag
  `v0.5.0` (the CSV version) exists. A value with no digit is now treated as no
  version. A re-fetch of 4.20 now gets `archive/refs/tags/v0.5.0`.
- **The same source twice under two names**: a tarball is named after the first
  component that claims its (repo, ref). The order comes from `labels.tsv`,
  which `xargs -P` writes, so it changes between runs. `20-git/` keeps old
  tarballs, and packaging extracted `20-git/*.tar.gz`. So every name a (repo, ref)
  had in any earlier run was shipped. There were 45 to 60 such copies per minor
  (4.20: 60 of 596 trees), all with the same ref as a listed tree and none in
  `INDEX.tsv` — for example `acm-prometheus-a96c78babc3d` next to
  `acm-prometheus-config-reloader-a96c78babc3d`. Packaging now extracts only the
  tarballs that `git.tsv` names. Live caskets drop the copies at their next
  rebuild. The names themselves can still change between runs; this fix stops
  the duplication only.
- **Branch heads recorded as `exact=1` (2026-09-28)**: some images put a branch
  name in `vcs-ref`, such as rh-openjdk's `ubi9`, coco's `main`, and
  hostpath-provisioner's `release-v0.x`. `archive/<ref>.tar.gz` then serves that
  branch's head. Three places decided "exact" without checking that the ref is a
  commit: `url_kind` treated every `archive/<x>` as `sha`, while
  `record_existing` and `archive-provenance.py` only checked that the archive
  top dir ends with the ref (`redhat-openjdk-containers-ubi9` ends with `ubi9`).
  So `git-fetched.tsv` reported 13 to 14 branch-head trees per b-operand minor
  as the exact commit, and casket-mcp's permalink presented them as
  `exact: true`. All three places now share one rule
  (`archive_top_is_exact` / `is_exact`): the ref must be 7 to 40 hex characters,
  and the archive's top-dir tail must be a full sha starting with it. A
  non-sha `archive/<name>` is now kind `ref`.


### ocp-build-data as the last-resort repo source (2026-12)

When neither the labels nor the CSV `repository` name a public repo, both
resolvers now consult ART's `openshift-eng/ocp-build-data` (branch
`openshift-<minor>`, cached by `scripts/ocp-build-data.py` under
`$CASKET_OBD_STORE`, default `$CASKET_WORK/cache/ocp-build-data`, refreshed
weekly). The join key is `delivery.delivery_repo_names` = the registry path of
the image (`registry.redhat.io/openshift4/ose-local-storage-rhel9-operator@…`
→ `openshift4/ose-local-storage-rhel9-operator`); the value is
`content.source.git.web` (an `openshift-priv` URL is mapped back to
`openshift/`).

- **Scope is ART-built images only.** 4.20 has 257 image definitions, 15 of
  them OLM bundle operators (local-storage, nmstate, ptp, …). CNV / ACM / ODF /
  RHOAI and the other layered products are built outside ART and are not
  there, so b-operand's z:none count for them does not move.
- **Repo identity only, never the ref.** The labelled commit (if any) is still
  tried first and the chain still falls back to tags and `release-<minor>`;
  `git-fetched.tsv`'s `exact` stays the authority. Provenance: Phase B
  `git-v2.tsv` col 9 `src_from` (`label|csv|ocp-build-data`, totals in
  MANIFEST `source_from`); b-operand method `g:ocp-build-data` (`f:` was taken
  by `f:caa-versions-pin`).
- **Never fatal.** Unreachable → the stale map is kept, or the fallback is off
  for that build. `CASKET_OCP_BUILD_DATA=0` disables it. The operand cache's
  code fingerprint covers `ocp-build-data.py`, but not the map's content: a
  product restored from cache does not pick up a newly mapped image until
  `--refresh-operand-cache`.
- `opm render` was evaluated as a replacement for the `oc image extract
  --path /configs/` + jq FBC parsing and not adopted: the jq path still covers
  every schema the catalogs use. Revisit if `olm.deprecations` / complex
  `skipRange` graphs start costing parser maintenance.


## Upstream link check

### The checker must walk the pipeline's own fallback chain (2026-09-23)

`upstream-link-check` answers one question: could the pipeline **re-fetch**
this source today? It went wrong in four layers, each hiding the next.

**1. The Actions job never had a manifest.** The workflow read
`state/upstream-sources.tsv`, but `state/` has been excluded from the public
repo since 2026-09-12 (host-local production state), so every Saturday run
exited 2 ("manifest missing"). The file existed on casket-host all along, just
never committed. The check now runs there (`upstream-link-check.timer`, Wed
09:00) and the workflow skips with a notice when the manifest is absent.

**2. The local manifest was two months stale.** 3,604 rows from 07-19 against
5,004 once regenerated: the B-operand caskets had roughly doubled in the
meantime. `scripts/upstream-link-check.sh` now regenerates it from `/srv` on
every run. The exporter refuses to overwrite it with a header-only file when
nothing is mounted, because the checker would report "0 rows, all ok".

**3. The checker judged rows by a different chain than the pipeline used.**
The first full run reported **985 NEW** of 1,388 bad rows, and none of them
was rot. **0 of the 985 were in the 07-19 manifest**; all came from caskets
added since. B / B-operand rows record the image's `vcs-ref`, which is often
a Konflux-internal commit that 404s on public GitHub (one sha,
`a467c5c3…`, appears against three unrelated repos). The fetchers then fall
back through `candidate_source_urls()` (tags, `release-*`, main/master), but
the checker only tried sha → `v<ver>` → `<ver>`. The exporter now writes each
row's chain into a 6th manifest column by calling `lib-resolve.sh` itself,
not a Python copy. For B-operand it cuts the chain after the candidate that
actually won (`meta/git-fetched.tsv`). If that branch disappears and only
main still answers, the pipeline would fetch different content, and the
check must flag it. Bad rows dropped from 1,388 to 77.

Before accepting a large baseline, split the NEW rows by whether they existed
in the previous manifest. An analysis run against the stale 07-19 manifest
concluded "B-operand: 0 failures", while the current one had 816. Always
check which manifest a number came from.

**4. The remaining 77 were a real pipeline gap.** All 77 rows belong to 13
repos whose default branch is neither main nor master: OADP's `oadp-dev`,
Infinidat's `develop`, redhat-openjdk-containers' `ubi10`, and archived
syndesis' `1.15.x`. The caskets held their content only because an older
fetch took the default branch. **`record_existing` never walks the chain**
for a tarball already on disk (it just logs `SKIP`), so rebuilds kept passing
while a from-scratch fetch would have failed. `candidate_source_urls()` now
ends with `archive/HEAD.tar.gz`, classified as a branch (exact=0 /
`branch:HEAD`), never a sha. After that: 7,409 / 7,409 re-fetchable and an
empty baseline.

Smaller traps found on the way:
- **A GitHub archive's top dir cannot tell `v1.2.3` from `1.2.3`.** Both unpack
  to `<repo>-1.2.3`. Cutting the chain at the first match kept `v1.10.3` alone
  for kata-containers, which only has the bare tag, so the row read as a 404.
  Keep every candidate with that suffix.
- **`INDEX.tsv`'s ref is the label sha, not what was fetched.** About half of
  B-operand tarballs are `exact=0` (a branch or tag stands in for that sha),
  and Phase B is worse: **27 of 139** 4.18 redhat tarballs are exact. Two
  consequences:
  - casket-mcp's `permalink` linked to that sha with `exact: true`, which is a
    404 when the sha is Konflux-internal. It now reads `meta/git-fetched.tsv`
    and, for `exact=0`, links the fetched tag/branch with `exact: false` and
    the label sha as `built_from`. The archive top dir cannot tell `v1.2.3`
    from `1.2.3`, so it returns `alt_url` too.
  - Phase B caskets carried no fetch record at all. `phase-b-package.sh` now
    writes `meta/git-fetched.tsv` via `scripts/archive-provenance.py`, reading
    each tarball's top dir, so the link check can cut Phase B chains at the
    winner as well. Caskets built before 2026-09-23 lack the file until they
    are rebuilt: their rows get the full chain and their permalinks keep the
    label sha.
- **One transient probe failure failed the whole unit.** A Phase A row read bad
  once and returned 200 on the next probe. A non-404 answer (timeout, 429, 5xx) is
  now retried once, and a 404 is final.
- **`IFS=$'\t' read` collapses empty fields** (same trap as the Phase B
  overhaul). The bash bridge sends empty ref/version as `-`.

## Build and storage

### Accumulated stages fill the root fs (ENOSPC)

(2026-08-09) `casket-build.sh` now deletes each unit's `50-out/` after
registering the artifact. It never used to, and on 2026-08-09 the **286
accumulated stages came to ~666G and filled the root fs** — 320K free. Seven
b-operand minors then failed with ENOSPC in seconds each, and the trailing
`run-opengrok.sh` died mid-restage (`ln: … No space left on device`), leaving
OpenGrok with 17 of 18 projects and one of them 82/366 complete. Three things
compounded, and the first is the one that made an old habit suddenly fatal:

- **deps collection (2026-07-26) took a stage from a few GB to ~33G.**
  `$CASKET_DEP_STORE` is on the HDD while the work tree is on root, so
  collect-deps' store→stage hardlinks **cannot span the two filesystems** and
  degrade to full copies. Every stage carries its own complete copy of that
  minor's deps. (This is the same cross-fs trap as the dep-store section
  above, from the other direction: there the store landed on the wrong fs,
  here the stage does.)
- b-operand stages **one per product per minor** — ~190 dirs for a single minor.
- Each Phase A z-stream adds a whole new `ocp<patch>/` work dir (only its
  `50-out/` is reclaimed once the per-minor casket is registered); the weekly
  auto-update piles them up by count too.

**b-operand has a second stage that is easy to miss, and it is a hardlink
farm.** `phase-b-operand-combine.sh` assembles
`phase-b-operand/_layered/<minor>/stage` with `cp -al` — hardlinks into each
product's `50-out/stage`. It is *not* named `50-out`, so a `find -name 50-out`
sweep walks straight past it, and while the per-product stages still exist it
shows up as costing almost nothing. Delete the `50-out` dirs and the `_layered`
links silently become the **sole owners** of that data: the space is never
returned. Measured 2026-08-09: three minors' `_layered` held **409G** (4.14
123G, 4.15 132G, 4.16 154G) after their `50-out` dirs had been reclaimed —
the first cut of this fix freed only 162 per-product dirs and got 161G less
back than expected, which is how it was found. `combine.sh` `rm -rf`s only the
minor it is about to rebuild, so every other minor's copy persists forever.
`casket-build.sh` therefore passes `_layered/<minor>` to `reclaim` in the same
call as the per-product glob.

Only staging output is removed. `00-discover/`, `10-git/`, `20-git/` and
`40-manifest/` stay, so a rebuild re-stages from tarballs already on disk and
**re-downloads nothing** — the whole b-operand tarball corpus is only ~18G, so
keeping it is cheap and re-fetching it is not. The guard deciding what may be
`rm -rf`'d lives in `scripts/lib-reclaim.sh` with tests in
`tests/test_reclaim.sh`; the trap it encodes is that in a bash `[[ ]]` pattern
**`*` matches slashes**, so `"$root"/*/50-out` alone happily accepts
`$root/../../elsewhere/50-out` — hence the separate `..` check.
`--keep-stage` / `CASKET_KEEP_STAGE=1` opts out when inspecting a build.

Cleaning up by hand after an older run: `find $CASKET_WORK -type d -name 50-out`
then remove, but **check no build is running first**
(`pgrep -f 'casket-build.sh|collect-deps.py|mksquashfs'`) — deleting a live
stage corrupts the in-flight build.

### Thin b-operand casket does not announce itself

(2026-08-24) `phase-b-operand-combine.sh` validates only
`[[ ${#included[@]} -gt 0 ]]`, and `casket-build.sh`'s per-product loop
deliberately skips any product whose discover/fetch-source/package step failed —
that skip is right (a package can be absent from an older minor's catalog) but
it means a disk-full or a transient registry outage produces a **thinner casket
that still builds, still registers as staged, and still looks fine**. The
2026-08-09 ENOSPC event is exactly the shape that would do it.
`scripts/check-layered-completeness.sh` is the gate: it reads
`Products included:` out of each artifact's own `README.txt` (via
`unsquashfs -cat`, one small file rather than a listing of a 13G image) and
diffs the staged artifact against the live one it would replace. Run it before
every b-operand swap. Measured 2026-08-24 across all 9 minors:
124/126/162/138/146/143/149/142/141 products, zero lost, 4.22 +1 new. A raw
count against the 191-entry catalog is NOT the check — the catalog is an upper
bound and legitimate per-minor skips vary from 29 to 67.

### Artifact name date mismatch across UTC midnight

(2026-08-21) `casket-build.sh` used to re-derive each packaging script's
date-stamped output name with a second `date -u`. Both sides were UTC, so this
is *not* the local-vs-UTC bug `package.sh` already carries a comment about — it
is the same expression evaluated hours apart. A build long enough to straddle a
UTC midnight makes them disagree and `register` dies with "expected artifact not
found" on a casket that built perfectly: b-operand 4.19 on 2026-08-16 built for
8h50m, produced `casket-20260815-layered-ocp4.19.sqfs.xz`, was looked for as
`...20260816...`, and 13G sat unregistered until 08-21. b-operand runs 3-9h per
minor, so this is reachable any week. Packaging scripts now take
`--artifact-out FILE` and call `record_artifact`; `casket-build.sh` reads it
back with `artifact_path_from`, falling back to its own guess so a manual run
without the flag behaves as before. Both helpers are in `lib.sh`, tests in
`tests/test_artifact_path.sh`. The trap worth remembering: `read` returns
non-zero at EOF without a trailing newline **but has already filled the
variable**, so `|| p=""` there re-creates the very bug the helper prevents.

### Same-day rebuild overwrote the live casket

(2026-12-30, found in review) Output names carry only the UTC date, so a second
b / b-operand / a-rpm build of a unit on the same day got the live casket's
path, and `casket_mkfs` ran `rm -f` on it before writing. The live and the new
registry entry then shared one `artifact_path`. Once the swap retired the old
entry, `casket-cleanup.sh` would delete that file 14 days later: the casket
that had become live. `package-minor.sh` (phase a) already refused this; now
`phase-b-package.sh`, `phase-b-operand-combine.sh` and `phase-a-rpm-package.sh`
also refuse an existing output (`refuse_existing_output` in `lib.sh`), and
`casket-build.sh` checks the same name before the hours of discover/fetch.
**Never move the existing file aside** to get past it: a registry entry
probably points at it, so build with `--outdir DIR` or wait for the next UTC
day. `casket_mkfs` now writes to `<out>.partial` and renames only on success,
so a failed or killed build (ENOSPC) never leaves a truncated file that would
block the retry. As a second guard, `casket-cleanup.sh` never deletes a path that a staged or
live entry still references: the dry-run skips it, and `--apply-plan` refuses
the plan. Tests: `tests/test_package_same_day.sh`, `tests/test_cleanup_and_lock.sh`.

The same review found that `casket-mounts.sh` hid a failed `registry.py list`
behind `2>/dev/null`. `static-mounts.tsv` alone kept the desired state
non-empty, so an unreadable registry at boot would unmount every
registry-managed casket. A failed registry read is now fatal before any mount
action. A *missing* `registry.json` reads as empty and exits 0, and is normal on
a view-only host, so then the static rows are still mounted but nothing is
unmounted (`tests/test_casket_mounts_registry.sh`).

### Phase A patch source: the update graph, not the mirror pointer

(2026-11-08) `fetch_patch` (`scripts/lib-fingerprint.sh`) used to read the
mirror's `clients/ocp/stable-<minor>/release.txt`. That file is a pointer
*derived* from the channel, and it went stale without any error: on
2026-11-08 `stable-4.22/release.txt` still said 4.22.18 (created 2026-10-08)
while the `stable-4.22` channel already carried 4.22.19-4.22.22 with upgrade
edges, and 4.20 / 4.21 lagged the same way (4.20.42 vs 4.20.46, 4.21.37 vs
4.21.42). OCP 5.0 had no `stable-5.0/` directory at all (404 under both
`openshift-v4/` and `openshift-v5/`), so it would never have been seen. The
`exact` freshness mode trusted that value, so `a` reported `fresh` and
auto-update built patches that were already old.

`fetch_patch` now asks the update graph
(`api.openshift.com/api/upgrades_info/v1/graph?channel=stable-<minor>`) and
takes the highest GA `<minor>.z` node, falling back to the mirror only when
the graph returns nothing. Two traps in the graph read, both covered by
`tests/test_fingerprint.sh`: a `stable-<minor>` channel also lists the
previous minor's patches (they are upgrade sources), so filter by the
`<minor>.` prefix; and compare numerically (4.22.22 > 4.22.9). The first check
after the switch flagged 4.17-4.22 STALE at once. That is a backlog the stale
pointer had hidden, not noise.

### Freshness check: exact vs drifting modes

(2026-08-11) `b`/`b-operand` are fingerprinted by the redhat-operator-index
manifest digest, and upstream rebuilds that roughly daily, so plain equality
reported STALE essentially forever: on 2026-08-10 it flagged 18 rows, and
**seven of the nine minors it called stale had been built that same day** —
4.14–4.17 went `fresh` → `STALE` within one hour with no build in between. A
check that is always red cannot tell you anything on the day something is
actually wrong.

Two verdict modes now, in `scripts/lib-freshness.sh` (tests:
`tests/test_freshness.sh`, wired into CI):
- **exact** (`a`, `a-rpm`) — the fingerprint is a release version, so it only
  moves when there is real new content: any difference is STALE at once, and
  age is irrelevant. A minor that has not shipped a z-stream in two months is
  quiet, not stale.
- **drifting** (`b`, `b-operand`) — a moved digest prints `drifted` and exits
  0. It becomes STALE only once the live artifact is *also* older than
  `CASKET_STALE_AFTER_DAYS` (default 28, `--stale-after N`). A *matching*
  digest is never stale however old, because there is nothing to rebuild
  toward.

The window is sized against the auto-update cadence and the two numbers are
one decision: a window at or below the cadence puts the check back to
permanently red, which is the failure this whole mode exists to fix. At the
weekly cadence it was 10 days (healthy ≈7d, one missed run ≈14d). Since the
cadence moved to **3 weeks on 2026-09-12** it is 28: a healthy cycle leaves
the live artifact at most 21d + the build itself (~3d) old, a missed run
reaches ~42d.

### Rebuilds silently re-packaged a frozen catalog

(2026-10-13) The registry's b/b-operand fingerprint is the digest
`casket-build.sh` *queries*, not the catalog the discover stages actually
*read*. `phase-b-discover.sh` and `phase-b-operand-discover.sh` skipped
`oc image extract` whenever their `configs/` dir was non-empty, and reclaim
never empties `00-discover/`, so every b/b-operand rebuild from 2026-07-23 on
re-packaged that day's catalog while recording a fresh digest. Found because
RHOAI 3.5 GA'd (`stable-3.x` head 3.5.1) and no casket ever showed anything
past 3.4.2. `phase-b-operand-discover.sh` had the same flaw one level down:
`bundle/manifests` was kept even when the head bundle changed.

Fix: `index_extract` in `lib.sh` stamps each extraction with the index digest
(`configs.digest` / `config.digest`) and re-extracts from the pinned digest
when the tag has moved; b-operand discover keys `bundle/manifests` on the head
image (`bundle.image`). Tests: `tests/test_index_extract.sh`. A dir without a
stamp counts as stale, so the first build after the fix re-extracts every
minor once.

### Shell gotchas

`awk '{print $2; exit}'` piped from `curl` breaks under `set -o pipefail` —
the early `exit` closes the pipe while curl is still writing, so curl exits 23
(SIGPIPE) and pipefail propagates that as a failure even though the value was
captured correctly. `lib-fingerprint.sh`'s `fetch_patch` drops the `exit` for
this reason (release.txt has exactly one `Version:` line, so it's safe to just
not early-exit).

Bash's `${var//#/repl}` does **not** treat a bare `#` as a literal in the
pattern position — even in the `//` (global) form, `#` is parsed as the
start-anchor operator, so `${cur//#/\\#}` (the escaping idiom in the fstab-era
`swap-*.sh` scripts, removed 2026-10-02, meant to escape `#` for sed's `#`-delimited pattern)
silently no-ops instead of escaping anything. `casket-swap.sh` avoids the whole
problem by rewriting the fstab line with an `awk` exact-field match instead
of a sed regex substitution.
