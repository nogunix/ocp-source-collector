# AI Agent Operations Runbook

This document defines the standard workflow for operating, triaging, and recovering `ocp-source-collector` and OpenGrok using an AI agent (Claude Code, Antigravity, etc.).
For script details, see [docs/operations.md](operations.md). For past incidents and pitfalls, see [docs/operational-pitfalls.md](operational-pitfalls.md). For currently pending work, see [handover.md](../handover.md).

---

## 1. Safety Boundaries (Autonomous Execution Rules)

| Category | Examples | AI Policy |
|---|---|---|
| **Read-only (Inspection & Triage)** | `casket-check.sh`, `registry.py list`, `casket-swap.sh` (dry-run), `casket-cleanup.sh` (dry-run), `opengrok/scripts/stage-sources.sh --dry-run`, `systemctl status` / `is-active`, `journalctl`, `podman ps` / `logs`, `curl http://localhost:8080/` | **Autonomous** (no prior approval needed) |
| **Non-destructive build (Create `staged` artifacts)** | `casket-build.sh --phase ... --unit ... --apply`, `casket-auto-update.sh --apply` | **Executable on request**. `casket-build.sh --apply` acquires the same exclusive lock on `state/auto-update.lock` as `casket-auto-update.sh` (exits immediately if held). Before running, also check free disk space on `/` and `/mnt/hdd` |
| **Production swaps & deletions (Gated)** | `casket-swap.sh --plan-out FILE` → `sudo ./scripts/casket-swap.sh --apply-plan FILE`, `casket-cleanup.sh --plan-out FILE` → `./scripts/casket-cleanup.sh --apply-plan FILE`, `opengrok/scripts/stage-sources.sh [--plan-out FILE]`, `stage-sources.sh --apply-plan FILE`, `opengrok/scripts/run-opengrok.sh`, deleting `phase-a-rpm/` workdirs or VMs | **Present dry-run output and get user confirmation first** (except when explicitly delegated; `stage-sources.sh --apply-plan` always requires separate approval after showing the prune plan; prompt the user if `sudo` requires a password) |

> **Prohibited**: Never hand-edit `state/registry.json` (always use `scripts/registry.py` or `casket-*.sh`).

---

## 2. Full Triage Workflow

When asked to check status, verify OpenGrok, or inspect regular maintenance, run checks in this order:

### Step 1: Pending Tasks & Auto-Update State
1. Read [handover.md](../handover.md) to identify scheduled tasks and known pending items.
2. Check auto-update status files and timestamps:
   ```bash
   ls -la state/auto-update*.last-run state/auto-update*.status
   cat state/auto-update.status
   cat state/auto-update-operand.status
   ```
   - `auto-update*.last-run` mtime records the start time of the last **completed** `--apply` run. It is not updated if the run was killed (`SIGTERM` / timeout).
3. Check journald for recent failures (`BUILD-FAILED`, `SIGTERM`, `exit-code`):
   ```bash
   journalctl --user -u casket-auto-update.service -u casket-auto-update-operand.service --since "7 days ago" --no-pager | tail -n 100
   ```

### Step 2: Registry, Disk Space, and Cleanup Candidates
```bash
df -h / /mnt/hdd/casket-ocp
python3 scripts/registry.py list --status staged
./scripts/casket-cleanup.sh        # dry-run
```
- List any `staged` entries awaiting swap.
- Report any `casket-cleanup.sh` candidates (count and total size, noting `--apply` has not been run yet).

### Step 3: OpenGrok & Mount Health
```bash
systemctl status casket-mounts.service --no-pager
systemctl --user status opengrok.service --no-pager
podman ps -a
podman logs --tail 30 casket-ocp-grok
curl -s -L -o /dev/null -w "http_code=%{http_code}\n" http://localhost:8080/
```
- `opengrok.service` waits for `casket-mounts.service` and an IPv4 default route in `ExecStartPre` before starting `casket-ocp-grok`.
- Healthy state: `http://localhost:8080/` returns `200`, and `podman logs` shows `Indexer finished with success` / `Waiting for reindex to be triggered`.
- REST API (`/api/v1/...`) has authentication enabled, so unauthenticated `curl` returns `401 Unauthorized` (expected).

---

## 3. Recovery & Maintenance Playbooks

### Playbook A: `b/<minor>` Fails with `BUILD-FAILED`
1. **Locate the failing step**:
   Inspect `journalctl --user -u casket-auto-update.service` around the failed minor.
2. **If failing during `staging git/ (extracted)` (e.g., `tar` / `gzip` errors)**:
   - Test all tarballs in `phase-b/<minor>/20-git/*.tar.gz` to find the corrupted archive:
     ```bash
     for f in phase-b/<minor>/20-git/*.tar.gz; do
       tar -tzf "$f" >/dev/null 2>&1 || echo "FAIL: $f"
     done
     ```
   - For `gzip: stdin: decompression OK, trailing garbage ignored`, check if another minor under `phase-b/*/20-git/` has the exact same clean archive (verify with `cmp -n` before copying). Otherwise delete the corrupted tarball and re-fetch via `phase-b-fetch-source.sh` / `phase-b-resolve-v2.sh`.
3. **Rebuild and stage**:
   ```bash
   ./scripts/casket-build.sh --phase b --unit <minor> --apply
   ```

### Playbook B: `casket-auto-update-operand.service` Was Interrupted
Because `b-operand` takes 5-8+ hours per minor, a host reboot or `SIGTERM` can interrupt it mid-run.
1. Confirm `state/auto-update-operand.last-run` still holds the previous timestamp (>18 days old).
2. Confirm no `a` / `b` auto-update or manual build is running (`systemctl --user is-active casket-auto-update.service casket-auto-update-operand.service`, and check via `lslocks` that `state/auto-update.lock` is not held; note that the lock file itself persists on disk even when idle).
3. When requested/delegated to resume builds, start the service (`staged` minors are skipped **only when** the current catalog digest matches the staged fingerprint; unfinished minors or minors whose digest has changed are built):
   ```bash
   systemctl --user start casket-auto-update-operand.service
   # Follow progress:
   journalctl --user -u casket-auto-update-operand.service -f
   ```

### Playbook C: Promote `staged` Caskets to `live` (`casket-swap.sh`)
1. Check targets with `python3 scripts/registry.py list --status staged`.
2. Run dry-run first to verify mount changes and staleness guard (`--allow-older`), writing the reviewed transition to a plan file. Present the dry-run output **and** the plan file (staged entry + artifact size/mtime, live entry it replaces, mount path and remount/add, entries to retire) for approval:
   ```bash
   ./scripts/casket-swap.sh --phase <a|a-rpm|b|b-operand> --unit <unit> --plan-out /tmp/swap-<phase>-<unit>.json
   ```
3. Apply exactly the approved plan with `sudo`. `--apply-plan` re-derives the plan under the registry lock and aborts, touching nothing, if anything in it changed (prompt the user if `sudo` asks for a password; if a partial swap fails mid-way, reconcile the actual mount against `registry.json`, then write and approve a fresh plan rather than re-running the old one). Never use `--unpinned`:
   ```bash
   sudo ./scripts/casket-swap.sh --apply-plan /tmp/swap-<phase>-<unit>.json
   ```
4. **OpenGrok staging & orphan index pruning (two-step gate)**:
   `stage-sources.sh` republishes the entire shared `/srv/opengrok-src` tree (atomically, as a new generation). Preview it, then run it in two gated steps:
   0. Preview (read-only, no root, safe without approval): it prints the project diff (`+` added, `-` removed, `~` changed) and the orphan list a real run would report:
      ```bash
      ./opengrok/scripts/stage-sources.sh --dry-run
      ```
   1. First verify all expected mounts are present (`systemctl status casket-mounts.service`, etc.) and, after user approval of the previewed diff, run staging and write the prune plan in the same run (it deletes nothing):
      ```bash
      ./opengrok/scripts/stage-sources.sh --plan-out /tmp/opengrok-prune.json
      ```
   2. Present the plan (`jq . /tmp/opengrok-prune.json`: the exact `orphans[].path` to delete and the `staged_projects` they were judged against) to the user and obtain **separate approval** before applying it. `--apply-plan` does not re-stage; it recomputes the orphans against the published tree and deletes nothing unless they still match the plan exactly, so a re-stage or mount change in between makes it refuse — re-plan and re-approve in that case:
      ```bash
      ./opengrok/scripts/stage-sources.sh --apply-plan /tmp/opengrok-prune.json
      ```
      Plain `--prune-index` is refused without a plan (`--unpinned` overrides; do not use it under AI operation), and `--expected-orphans` was removed in favour of the plan file. The plan format (kind `opengrok-prune`, `plan_id` hash) is the same as `casket-swap.sh` / `casket-cleanup.sh` plans.
   3. **Picking up the change**: A container created by `run-opengrok.sh` in its default mode binds `/srv` with `ro,rslave`, so newly mounted or swapped `/srv/sources-*` caskets are already visible inside; `systemctl --user restart opengrok.service` runs the startup sync against the new staging. A container created before 2026-12 or with `OPENGROK_MOUNT_MODE=per-mount` does not see new mounts — recreate it with `run-opengrok.sh`. Either way, verify that indexing and browsing can access the newly mounted source:
      ```bash
      ./opengrok/scripts/run-opengrok.sh   # only when a recreate is needed
      ```

### Playbook D: Clean Up Retired Artifacts (`casket-cleanup.sh`)
1. Run dry-run to review retired entries past the 14-day retention window, writing the deletion set to a plan file:
   ```bash
   ./scripts/casket-cleanup.sh --plan-out /tmp/cleanup.json
   ```
2. After approval (or when delegated), apply exactly that plan. Every planned deletion is re-verified (registry entry still `retired` with the same path/`retired_at`, file size/mtime unchanged) before the first file is removed; entries that became eligible after the review are left for the next plan. Never use `--unpinned`:
   ```bash
   ./scripts/casket-cleanup.sh --apply-plan /tmp/cleanup.json
   ```

### Playbook E: Post-Work `handover.md` Update
- Remove completed items (scheduled checks, retired artifact cleanup, incident recovery) from [handover.md](../handover.md) so only pending work remains.
