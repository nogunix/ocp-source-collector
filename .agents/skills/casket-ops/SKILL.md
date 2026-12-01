---
name: casket-ops
description: Autonomous triage, recovery, and release-maintenance workflow for ocp-source-collector and OpenGrok. Use whenever the user asks to check status, verify OpenGrok, inspect handover.md, resume auto-update/builds, swap staged caskets, or clean up retired artifacts.
---

# casket-ops — ocp-source-collector & OpenGrok Operations Skill

When asked to operate, maintain, check status, or recover this repository or OpenGrok, read [docs/ai-operations.md](../../../docs/ai-operations.md) and [handover.md](../../../handover.md) before proceeding and follow their procedures and safety boundaries.

## Mandatory Rules (Summary)
1. **Triage first**: Follow the "Full Triage Workflow" in `docs/ai-operations.md` (`handover.md`, `state/auto-update*.{status,last-run}`, `journalctl --user`, `registry.py list --status staged`, `casket-cleanup.sh` dry-run, `casket-mounts.service`, `opengrok.service` / `casket-ocp-grok`).
2. **Safety boundaries**:
   - Read-only checks are autonomous.
   - `casket-build.sh --apply` (`staged` creation) is allowed after confirming no auto-update is active (`systemctl --user is-active` / `lslocks`) and checking free space on `/` and `/mnt/hdd`.
   - Production swaps and retired artifact deletions run only from a reviewed plan: dry-run with `--plan-out FILE`, present the output and the plan for confirmation (unless explicitly delegated), then `sudo casket-swap.sh --apply-plan FILE` / `casket-cleanup.sh --apply-plan FILE`. Never use `--unpinned`.
   - **OpenGrok `stage-sources.sh` rebuilds the shared staging tree (and `--apply-plan` deletes orphaned index/xref data across the host); even under broad delegation, always obtain user approval before running `stage-sources.sh --plan-out FILE` (preview first with `--dry-run`), show the written prune plan, and obtain separate approval before `--apply-plan FILE` (it refuses if the orphans or staged projects changed since the plan; never use `--unpinned`).**
   - Never hand-edit `state/registry.json`.
3. **Wrap-up**: Remove completed items from `handover.md`.
