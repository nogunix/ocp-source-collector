# Operations: maintaining releases as new OpenShift versions ship

[pipeline.md](pipeline.md) covers *how to collect a single version*. This document covers the operational axis — *which versions are targeted, when to rebuild, and when to deploy to production* — driven by the target lists in `config/` and the lifecycle records in `state/registry.json` (staged → live → retired), connected by four driver scripts. The per-phase scripts like `discover.sh` remain unmodified (the only exception: `phase-b-operand-combine.sh` now reads its product list from `config/phase-b-operand-products.tsv`).

`a-rpm` and `b-operand` are sub-phases that look one level deeper into the same origin as A/B, not independent phases — the phase identifiers reflect this naming (see the "What gets collected" section in [README](../README.md)).

```
config/minors.txt                Target OCP minors for A/B/B-operand (10: 4.14-4.22, 5.0)
config/phase-a-rpm-minors.txt    Target minors for A-rpm (10: 4.14-4.22, 5.0; RHCOS 9 + RHCOS 10 for 4.21+)
config/phase-b-operand-products.tsv  Target products for B-operand (package<TAB>infix, 7 rows)
state/registry.json              Artifact lifecycle (managed by build/registry.py, never hand-edited)
```

Freshness signals (the value used to determine "has something changed" for each phase):
a = latest patch string from the stable channel / b and b-operand = manifest digest of `redhat-operator-index:v<minor>` (b-operand shares the same index as b) / a-rpm = sha256 of the patch strings for all target minors (a proxy for "the rhel-coreos image probably changed"). See the comments in `scripts/lib-fingerprint.sh` for details.

```bash
# 1. Freshness check (read-only, the only command safe for cron/systemd timer)
./scripts/casket-check.sh --phase a        # or a-rpm/b/b-operand/all (defaults to all)
#   a          4.20     STALE      current=4.20.28   registry=4.20.27   ← needs build
#   Exit code: non-zero if any unit is STALE/MISSING/UNREACHABLE

# 2. Build (calls existing per-phase scripts in order. Dry-run first to review the plan)
./scripts/casket-build.sh --phase a --unit 4.20              # dry-run
./scripts/casket-build.sh --phase a --unit 4.20 --apply      # execute + register as staged

# 3. Deploy to production (fstab is not used — mounts are registry-driven since 2026-07-11)
./scripts/casket-swap.sh --phase a --unit 4.20 --plan-out /tmp/swap.json  # dry-run + write the reviewed plan
sudo ./scripts/casket-swap.sh --apply-plan /tmp/swap.json               # remount in-place + mark as live in registry

# 4. Clean up old artifacts (only retired artifacts older than 14 days, dry-run by default)
./scripts/casket-cleanup.sh --plan-out /tmp/cleanup.json   # dry-run + write the deletion set
./scripts/casket-cleanup.sh --apply-plan /tmp/cleanup.json # delete exactly that set
```

**Plan manifests** (since 2026-12): `casket-swap.sh` and `casket-cleanup.sh` apply only a reviewed plan file. The dry-run's `--plan-out FILE` records the complete transition (swap: staged entry + artifact size/mtime, the live entry it replaces, mount path and remount/add, entries to retire, `--allow-older`; cleanup: every deletion with its registry entry and file size/mtime). `--apply-plan FILE` takes the registry lock, re-verifies every precondition, and refuses — changing nothing — if any of it moved since the review; a hand-edited plan fails its own `plan_id` check. A bare `--apply` is refused; `--apply --unpinned` applies whatever is current and is for a human at the console only. The old `--entry-id` / `--entry-ids` / `--approval-token` pins are gone.

**Registry locking**: `registry.py` serializes its own writes (`flock` on `state/registry.json.lock`) and never reuses an `entry_id` (it persists `last_entry_id`), so concurrent writers can't lose updates and an ID-pinned plan can never match a different artifact. `--apply-plan` holds that lock from verification through the last registry update.

**Automation boundary**: `casket-check.sh` is read-only (network queries only) and safe for automation. **build is also non-destructive** (creates new files + registers as staged in the registry, no sudo required) and safe for automation — **automated via timer since 2026-07-16** (wakes up Friday 23:30, runs **every 3 weeks**; changed from weekly on 2026-09-12; see casket-auto-update section below. Manual operation from 2026-07-12 to 07-16; automated after all phases went STALE during that period). swap/cleanup remain human-gated with explicit `--apply` — a-rpm inherently requires logging into a subscribed VM and can't be unattended, and destructive production operations follow this repository's existing convention (dry-run default + explicit apply, as in `casket-swap.sh` / `casket-mounts.sh`).

## Auto-update check + staged build (casket-auto-update)

Combines new-release detection through staged build in one flow. **Staging runs automatically every 3 weeks** (timer enabled 2026-07-16, changed from weekly to 3-weekly 2026-09-12), **swap is never automated** (human gate).

```
systemd/casket-auto-update.service      → scripts/casket-auto-update.sh --apply --min-interval-days 18 --phases a,b,a-rpm
systemd/casket-auto-update.timer        Wakes up every Friday 23:30 (enabled on casket-host, 2026-07-16)
systemd/casket-auto-update-operand.service → … --phases b-operand --state auto-update-operand (split out 2026-10)
systemd/casket-auto-update-operand.timer   Wakes up every Friday 23:50; After= makes it queue behind the a + b run
config/auto-update-phases.txt           Phases to auto-build (default: a only. b/b-operand commented out)
state/auto-update.status                Per-unit summary of latest run (.gitignore, registry.json tracked as before)
state/auto-update.last-run              Cadence stamp. mtime = start time of last **completed** apply run (.gitignore)
state/auto-update-operand.{status,last-run}  Same, for the b-operand unit
```

> **Why b-operand has its own unit (2026-10).** The 2026-10-02 run was killed at the 72h `TimeoutStartSec` during b-operand 4.21. Measured: a 30-60 min/minor, b 75-95 min/minor (~17h together), b-operand **5h-8h30/minor** (60h+ for 9 minors). The limit had already been raised four times (4h→72h), and each raise was used up by the next growth in b-operand. Now a + b keep 72h with a wide margin, and b-operand has 120h to itself. The two never overlap: `After=` orders the start jobs, and the shared `state/auto-update.lock` is the backstop, because `registry.py` has no locking of its own. `--phases` only narrows the phases enabled in `config/auto-update-phases.txt`, and does not enable any phase. Each unit keeps its own cadence stamp, so a killed b-operand run retries the next Friday without re-running a + b.

> Why 3 weeks: a full run takes **2.5-3 days** end to end (08-28 23:38→08-31 15:53, 09-04 23:40→09-07 14:50). Weekly means the host spends nearly half its uptime rebuilding caskets whose contents barely changed. The reason for not running daily is the same as before: operator catalog digests rotate almost daily, so at any cadence the check reports "STALE" shortly after a swap.

> **3 weeks is not expressed in the timer itself.** systemd's OnCalendar has no "every 3rd week" (week numbers aren't a field, and date ranges only approximate monthly). So the timer still wakes up every Friday, and `casket-auto-update.sh --min-interval-days 18` checks `state/auto-update.last-run` to decide "is this my turn." (`18` instead of `21` keeps `14d` at week 2 skipped while absorbing `RandomizedDelaySec`, `After=` wait time, and multi-day build skew — `20d 3h < 21d` caused a skipped cycle on 2026-11-20.)
> - 2 out of 3 wakeups log `skipping: last completed run was Nd ago` and exit 0 (not a failure)
> - The stamp is written only on **successful completion**, backdated to the run's start time (`touch -d "@$RUN_START"`), so a killed run retries on the **next Friday**, not 3 weeks later, and a long run does not drift the next cycle to 4 weeks
> - If the stamp is missing or corrupted, it fails open (runs). Use `--force` to run immediately
> - To change the interval, modify **`--min-interval-days` in the .service**, not the .timer. When changing, also review `CASKET_STALE_AFTER_DAYS` in `scripts/lib-freshness.sh` (default 28 days) — if the window falls below the cadence, casket-check.sh goes permanently red again

Behavior: for each phase × unit, fetches the freshness fingerprint, then:
- `current == live` → fresh (no action)
- `current == staged` → **awaiting-swap** (already built, waiting for swap. Does not rebuild — without this check, every run before swap would trigger another build)
- Otherwise → runs `casket-build.sh --apply` and registers as staged
- `a-rpm` is check-only (reports `manual-needed`, never builds automatically)

Running without arguments gives a dry-run (`would-build` display only. Dry-run is exempt from the cadence guard — you can always ask "what would be built right now"). Results are in journald (`journalctl --user -u casket-auto-update.service`) and `state/auto-update.status`. flock provides mutual exclusion across the entire run.

Manual execution (either method works):

```bash
# Via service (starts with full PATH etc., logs to journald)
systemctl --user start casket-auto-update.service
journalctl --user -u casket-auto-update.service -f      # follow progress

# Or directly (dry-run without arguments, execute with --apply)
./scripts/casket-auto-update.sh              # dry-run (shows would-build only)
./scripts/casket-auto-update.sh --apply      # execute staged build
```

Installation (one-time. Performed on casket-host on 2026-07-16):

```bash
ln -s $CASKET_WORK/systemd/casket-auto-update.service ~/.config/systemd/user/
ln -s $CASKET_WORK/systemd/casket-auto-update.timer   ~/.config/systemd/user/
systemctl --user daemon-reload
loginctl enable-linger $USER     # keep timer/jobs running even when logged out
systemctl --user enable --now casket-auto-update.timer
systemctl --user list-timers casket-auto-update.timer   # verify next fire time

# b-operand unit (added 2026-10). Seed its stamp from the main one first, or
# its first wake builds immediately (a missing stamp fails open).
touch -r $CASKET_WORK/state/auto-update.last-run $CASKET_WORK/state/auto-update-operand.last-run
ln -s $CASKET_WORK/systemd/casket-auto-update-operand.service ~/.config/systemd/user/
ln -s $CASKET_WORK/systemd/casket-auto-update-operand.timer   ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now casket-auto-update-operand.timer
```

`Persistent=true` means if the host is down at fire time, it catches up on next boot. To stop the timer: `systemctl --user disable --now casket-auto-update.timer` (manual start remains possible).

List artifacts awaiting swap with `cat state/auto-update.status` or `python3 scripts/registry.py list --status staged`.

**Every swap is a replacement** (Phase A since #40): each phase has a stable mount target, so the previous `live` entry is transitioned to retired and becomes a candidate for `cleanup.sh`. Phase A is one casket per minor at `/srv/sources-ocp<minor>`, which keeps every collected z-stream under `by-ocp/<patch>/`, so old patches stay browsable without a mount of their own. `casket-build.sh --phase a` merges the new patch into the live per-minor casket (`package-minor.sh`, fuse-overlayfs, no root).

**Migrating a minor from per-patch mounts** (the former Phase A layout, one `/srv/sources-ocp<patch>` per z-stream, swapped additively so all stayed `live`): nothing extra to run. A minor's first `casket-build.sh --phase a --unit <minor> --apply` absorbs every live per-patch casket of that minor into the new per-minor casket, and refuses to build if one of them is not mounted (it would be dropped). The swap plan then lists those entries under `retire_entry_ids` and their mountpoints under `unmount_paths`; `--apply-plan` mounts `/srv/sources-ocp<minor>`, retires them and unmounts them. Their `.sqfs.xz` stay on disk until `casket-cleanup.sh` — keep them until the per-minor casket has been checked (`ls /srv/sources-ocp<minor>/by-ocp/`, casket-mcp `list_versions`).

**A replacement swap refuses a staged build older than live** (since 2026-09-25). The staged entry chosen is always the highest `entry_id`, so a staged build left over from an earlier run would otherwise be swapped in as a silent downgrade. When staged and live share a mount path and staged `built_at` is older, `casket-swap.sh` stops, in dry-run too, and names the entry to retire. Pass `--allow-older` for a deliberate rollback. The dry-run output also shows both build times and lists any other staged entries for the unit, which are never swapped. For a-rpm / b / b-operand, `--apply` retires them as superseded (since 2026-11-13; before that they piled up, e.g. 8 b-operand builds on 2026-11-11, and `casket-cleanup.sh` cannot reclaim a `staged` entry). Phase A is no longer exempt from either (#40): it replaces its per-minor casket in place like the other phases.

## Weekly Phase A z-stream fetch (casket-fetch-zstreams, #46)

z-streams ship about weekly, but the Phase A build runs every 3 weeks. Before #46 each build packaged only the channel's newest patch, so the patches in between (e.g. `4.20.47`–`4.20.50` between `4.20.46` and `4.20.51`) never reached `by-ocp/`. Running the full build weekly is not the answer: `package-minor.sh` (`mksquashfs -comp xz`) is 80–90% of its time, while discover + fetch + manifest take ~1–4 min per minor with `$CASKET_GIT_STORE` set. So the two halves run on different cadences:

```
systemd/casket-fetch-zstreams.service  → scripts/casket-fetch-zstreams.sh --apply
systemd/casket-fetch-zstreams.timer    Wakes up every Thursday 06:00 (really weekly, no interval guard)
state/zstream-fetch.status             Per-minor summary of the latest run
```

- **Weekly fetch** (`casket-fetch-zstreams.sh`): for each minor in `config/minors.txt`, every GA patch of `stable-<minor>` (update graph) newer than the newest patch the minor's live casket holds gets `discover.sh` → `fetch-git.sh` → `manifest.sh`, up to `ocp<patch>/40-manifest/MANIFEST.json`. No stage, no mksquashfs, no registry entry, no swap, no OpenGrok re-index. A patch whose MANIFEST.json exists is skipped; a minor with nothing live is skipped (its first build takes the newest patch).
- **3-weekly build absorbs them** (`casket-build.sh --phase a`): every patch strictly between the newest live patch and the patch being built -- the channel's patches (read from the update graph again at build time) plus any already collected under `$CASKET_WORK` -- is run through discover/fetch/manifest (idempotent: minutes on a collected patch, and it retries tarballs the weekly run failed to fetch), staged with `package.sh --stage-only`, and passed with the new patch to **one** `package-minor.sh` run. The registry fingerprint stays the newest patch. All absorbed `50-out/` stages are reclaimed after registration.
- **The build does not depend on the weekly fetch having caught everything.** A patch the weekly run missed (it failed, or the patch shipped after its last run) is fetched by the build itself; otherwise it would be skipped for good once the fingerprint moved past it. So when the update graph cannot be read, a build of a minor with a live casket **stops** (`could not list <minor> patches from the update graph`) rather than close the gap over unseen patches; the next run retries. The weekly fetch moves most of the fetching out of the build window and surfaces fetch failures early; it also keeps a patch that is later pulled from the graph, which the build then still absorbs.

Things worth knowing:

- **Self-healing.** The fetch takes "everything newer than live", not "the newest patch", so a skipped week (lock held by a build, host down, graph unreachable) is caught up by the next one. It shares `state/auto-update.lock`; when a build holds it, the fetch logs `skipping` and exits 0.
- **Nothing at or below the newest live patch is ever absorbed**, so an `ocp<patch>/` left over from a retired per-patch build is not resurrected into the casket.
- **Disk.** A build that absorbs N patches holds N+1 stages on the work fs at once until it reclaims them. Watch free space when a minor has fallen many patches behind. `casket-doctor.sh --build` flags `ocp<patch>/` dirs at or below the newest **live** patch of their minor, or exactly a staged fingerprint, as disposable. Patches below a staged fingerprint but above live are not flagged (the staged build may yet be retired, and the next build then needs them), nor are pending ones.
- Exit is non-zero (unit shows failed) when a minor's graph or the registry was unreadable or a patch produced no MANIFEST.json. Failed individual tarballs only show in the status line (`tarball-fails=`): the build retries them, and a tarball that can never be fetched must not turn every weekly run red.

```bash
./scripts/casket-fetch-zstreams.sh                 # dry-run: what would be fetched
./scripts/casket-fetch-zstreams.sh --apply --minor 4.20
cat state/zstream-fetch.status

# Installation (one-time)
ln -s $CASKET_WORK/systemd/casket-fetch-zstreams.service ~/.config/systemd/user/
ln -s $CASKET_WORK/systemd/casket-fetch-zstreams.timer   ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now casket-fetch-zstreams.timer
```

## Upstream link-health check (upstream-link-check)

A weekly early warning for sources that could no longer be **re-fetched** from upstream (deleted, renamed or private repo; removed tag). Content that is already collected stays safe inside the caskets. Runs on casket-host since 2026-09-23. Before that it was a GitHub Actions job, but `state/` is not in the public repo, so the job never had a manifest to read.

```
systemd/upstream-link-check.service     → scripts/upstream-link-check.sh (export + check)
systemd/upstream-link-check.timer       Wakes up every Wednesday 09:00 (outside the auto-update window)
state/upstream-sources.tsv              Manifest regenerated from /srv/sources-*/…/git/INDEX.tsv on every run
                                        (scripts/export-upstream-sources.py; B/B-operand rows carry the
                                        pipeline's own fallback chain so only real rot is reported)
state/upstream-links-baseline.txt       Accepted, known rot; only NEW rot fails the unit
```

```bash
ln -s $CASKET_WORK/systemd/upstream-link-check.service ~/.config/systemd/user/
ln -s $CASKET_WORK/systemd/upstream-link-check.timer   ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now upstream-link-check.timer
journalctl --user -u upstream-link-check.service -e    # NEW ROT / RENAMED lines
```

A failed unit means NEW rot. After reviewing it, accept it with `python3 scripts/check-upstream-links.py --write-baseline`. The GitHub token is taken the same way as for auto-update (`GITHUB_TOKEN`, else `gh auth token`). If no caskets are mounted, the export refuses to overwrite the manifest and the unit fails. It never passes on an empty manifest.

## Storage tiers

Two tiers, with a hard boundary between them (issue #22):

| Tier | Holds | Why |
|------|-------|-----|
| **Fast** (SSD, `$CASKET_WORK`) | OpenGrok index/xrefs (`DATA_VOLUME`), the **active single-unit** `stage/` / `50-out/` | latency- and inode-sensitive; `mksquashfs` and the indexer thrash it |
| **Bulk** (HDD) | every persistent cache: `CASKET_DEP_STORE` (+ sibling `-cache`), `CASKET_GIT_STORE` (git source tarballs), `CASKET_SRPM_DIR` (SRPM corpus), finished artifacts (`CASKET_OUT`) | regenerable or read-mostly, and large |

Set the stores in `~/.config/casket/build.env` (template:
`systemd/casket-build.env.example`). `CASKET_GIT_STORE` is optional: unset,
each `ocp<VER>/10-git/` and `phase-b*/…/20-git/` keeps its own copy, as before.
Set, every exact-commit archive is downloaded once into
`$CASKET_GIT_STORE/<host>/<owner>/<repo>/<sha>.tar.gz` and the per-minor dir
gets a hardlink (same filesystem) or a symlink (across filesystems) instead of
a second copy. Tag/branch fallback archives are mutable, so they are never
stored. Every download, store or not, lands in a temp file, is verified
(`gzip -t` + `tar -t`) and only then renamed into place; a pre-existing
archive that fails the check is deleted and re-fetched (issue #20).

Any further persistent cache follows the same rule: a `CASKET_*` knob in
`lib.sh`, bulk storage by default in `build.env`, hardlink into the stage when
on the same filesystem.

`CASKET_SUBMODULE_STORE` and `CASKET_OPERAND_CACHE` (per-product b-operand
stage cache, issue #19) are the two caches that deliberately share the
stage's filesystem: staging from them is cache→stage hardlinks, and across
filesystems those degrade to full copies on every hit
([operational-pitfalls.md](operational-pitfalls.md#cross-filesystem-hardlink-trap-casket_dep_store)).
The operand cache prunes entries unused for
`CASKET_OPERAND_CACHE_MAX_AGE_DAYS` (default 45) after each b-operand build.

`./scripts/casket-doctor.sh --build` checks the boundary (WARN only):

- a `CASKET_DEP_STORE` / `CASKET_GIT_STORE` / `CASKET_SRPM_DIR` that resolves
  onto the same filesystem as `$CASKET_WORK` (or is unset);
- leftover stages — any `50-out/` or `phase-b-operand/_layered/<minor>` while
  no build is running (`casket-build.sh` normally reclaims them);
- leftover `ocp<VER>/` work dirs whose patch is already registered staged or
  live — disposable once the `.sqfs.xz` exists.

## Rolling a dependency-layer change out to built caskets

A change to `deps/` / `meta/DEPS.tsv` / `meta/sbom.cdx.json` (e.g. #32: the
CycloneDX SBOM and the `status=vendored` rows) reaches live caskets only when
each is rebuilt or repacked. Repacking avoids re-fetching component sources:

```bash
# 1. repack every mounted casket (overlay + collect-deps + mksquashfs);
#    writes <out>/casket-<DATE>-<suffix>.sqfs.xz, one log per mount
./scripts/repackage-fleet-deps.sh --dry-run                      # list targets
./scripts/repackage-fleet-deps.sh --date 20261201 [--only GLOB]  # build

# 2. registry-tracked caskets (a / b / b-operand): register each repack as
#    staged with the live entry's fingerprint (the component content is
#    identical -- only the dependency layer changed), then swap it with a
#    reviewed plan like any other build
python3 scripts/registry.py get --phase b --unit 4.20 --status live   # fingerprint, mount_path
python3 scripts/registry.py add --phase b --unit 4.20 --fingerprint <live fp> \
    --artifact-path /mnt/hdd/casket-ocp/casket-20261201-ocp4.20-operators.sqfs.xz \
    --mount-path <live mount_path>
./scripts/casket-swap.sh --phase b --unit 4.20 --plan-out /tmp/swap.json
sudo ./scripts/casket-swap.sh --apply-plan /tmp/swap.json

# 3. static-mounts.tsv caskets (certified / community catalogs): point the row
#    at the new artifact, then reconcile
sudo ./scripts/casket-mounts.sh --apply
```

a-rpm caskets carry no lockfiles and are not repacked. The retired artifacts
are removed later by `casket-cleanup.sh` as usual. (The one-shot
`swap-deps-fleet.sh` used for the 2026-07 rollout promoted entries to live
without a plan file and was removed in favour of step 2.)

## Mount management (since 2026-07-11, fstab-less)

Casket mounts are no longer written to fstab (removed after it grew to 50+ lines; all casket lines were removed at the time of `/etc/fstab.bak-20260711-pre-reconciler`). The single sources of truth are:

```
state/registry.json live entries     ← managed by check/build/swap
config/static-mounts.tsv            ← caskets outside the registry (2 RHEL caskets,
                                       certified/community catalogs, interim srpms)
```

`scripts/casket-mounts.sh` reconciles these against actual mounts, performing mount / swap / umount as needed (dry-run by default, `--apply` requires root). At boot, `systemd/casket-mounts.service` (installed and enabled under `/etc/systemd/system/`) runs `--apply` to rebuild all mounts.

- `casket-swap.sh --apply` performs an in-place remount + marks as live in the registry. Persistence across reboots is handled by the service.
- To add a new static casket (e.g. catalog rebuild), add a line to `static-mounts.tsv` and run `sudo ./scripts/casket-mounts.sh --apply`.
- When a fresh a-rpm build lands in the registry, remove the ocp-srpms line from static-mounts.tsv to prevent dual management.
