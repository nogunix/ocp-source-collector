---
name: casket-ops
description: Autonomous triage, recovery, and release-maintenance workflow for ocp-source-collector and OpenGrok. Use whenever the user asks to check status, verify OpenGrok, inspect handover.md, resume auto-update/builds, swap staged caskets, or clean up retired artifacts. Triggers: "状況確認", "opengrok", "handover", "残りの作業", "casket-check", "casket-swap", "casket-cleanup", "auto-update", "定期メンテ".
---

# casket-ops — ocp-source-collector & OpenGrok 運用スキル

このリポジトリで運用・保守・状態確認・障害復旧の依頼を受けたら、作業前に必ず [docs/ai-operations.md](../../../docs/ai-operations.md) と [handover.md](../../../handover.md) を読み、その手順と安全境界に従って進めてください。

## 必須ルール（サマリ）
1. **全体像の把握**: `docs/ai-operations.md` の「全体点検フロー（Triage）」に沿って、`handover.md`・`state/auto-update*.{status,last-run}`・`journalctl --user`・`registry.py list --status staged`・`casket-cleanup.sh` (dry-run)・`casket-mounts.service`・`opengrok.service` / `casket-ocp-grok` を確認する。
2. **安全境界**:
   - Read-only（確認系）は自律実行可。
   - `casket-build.sh --apply`（`staged` 作成）は `state/auto-update.lock` と `/`・`/mnt/hdd` の空き容量を確認した上で実行可。
   - 本番反映（`sudo casket-swap.sh --apply`）・物理削除（`casket-cleanup.sh --apply`）は原則 dry-run 結果を提示して確認を取る（ユーザーが明示的に委任した場合を除く）。
   - **OpenGrok の `--prune-index`（`stage-sources.sh --prune-index`）はホスト全体の孤立 index/xref を削除するため、包括委任であっても必ず `--prune-index` 無しで出力された孤立一覧を提示し、別途承認を得てから実行する。**
   - `state/registry.json` を直接手で編集しない。
3. **後処理**: 完了した残作業は `handover.md` から整理する。
