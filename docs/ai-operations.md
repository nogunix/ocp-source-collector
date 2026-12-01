# AI エージェント向け運用フロー（Runbook）

このドキュメントは、利用者が AI エージェント（Claude Code / Antigravity 等）を使って `ocp-source-collector` および OpenGrok を日常運用・障害復旧するための標準フローです。
スクリプトの詳細は [docs/operations.md](operations.md)、過去のトラブル事例・落とし穴は [docs/operational-pitfalls.md](operational-pitfalls.md)、現在の残作業は [handover.md](../handover.md) を参照してください。

---

## 1. 安全境界（AI の自律実行ルール）

| 操作区分 | 例 | AI の扱い |
|---|---|---|
| **Read-only（確認・調査）** | `casket-check.sh`, `registry.py list`, `casket-swap.sh` (dry-run), `casket-cleanup.sh` (dry-run), `systemctl` / `journalctl`, `podman ps` / `logs`, `curl http://localhost:8080/` | **自律実行可**（事前確認不要） |
| **Non-destructive build（staged 作成）** | `casket-build.sh --phase ... --unit ... --apply`, `casket-auto-update.sh --apply` | **指示があれば実行可**。ただし実行前に auto-update が稼働中でないこと（`systemctl --user is-active casket-auto-update.service casket-auto-update-operand.service` / `lslocks` で `state/auto-update.lock` が保持されていないこと）とディスク空き容量（`/` と `/mnt/hdd`）を確認する |
| **本番反映・削除（要ゲート）** | `sudo ./scripts/casket-swap.sh ... --apply`, `./scripts/casket-cleanup.sh --apply`, `opengrok/scripts/stage-sources.sh --prune-index`, `opengrok/scripts/run-opengrok.sh`, `phase-a-rpm/` 作業物や VM の削除 | **原則 dry-run 結果を提示してユーザー確認後に実行**（ユーザーが明示的に「残りの作業進めて」等と委任した場合、または `sudo` パスワード入力が必要な場合はその旨を明示する） |

> **禁止事項**: `state/registry.json` を手で直接編集しない（必ず `scripts/registry.py` / `casket-*.sh` 経由）。

---

## 2. 全体点検フロー（Triage）

ユーザーから「状況確認して」「OpenGrok確認して」「定期メンテ状況を見て」と依頼されたら、以下の順で確認する。

### Step 1: 残作業・自動更新の状態確認
1. [handover.md](../handover.md) を読み、期日付きタスクや既知の未完了作業を把握する。
2. auto-update の状態ファイルと実行時刻を確認する:
   ```bash
   ls -la state/auto-update*.last-run state/auto-update*.status
   cat state/auto-update.status
   cat state/auto-update-operand.status
   ```
   - `auto-update*.last-run` の mtime は「直近で**完走した** `--apply` 実行の開始時刻」。途中終了（SIGTERM / タイムアウト）時は更新されない。
3. journald で直近の失敗（`BUILD-FAILED`, `SIGTERM`, `exit-code`）を確認する:
   ```bash
   journalctl --user -u casket-auto-update.service -u casket-auto-update-operand.service --since "7 days ago" --no-pager | tail -n 100
   ```

### Step 2: registry・ディスク・cleanup 対象確認
```bash
df -h / /mnt/hdd/casket-ocp
python3 scripts/registry.py list --status staged
./scripts/casket-cleanup.sh        # dry-run
```
- `staged` が溜まっていれば swap 待ち一覧として整理する。
- `casket-cleanup.sh` に出力があれば、削除対象件数と合計サイズ（`--apply` 未実行であること）を報告する。

### Step 3: OpenGrok・マウント状態確認
```bash
systemctl status casket-mounts.service --no-pager
systemctl --user status opengrok.service --no-pager
podman ps -a
podman logs --tail 30 casket-ocp-grok
curl -s -L -o /dev/null -w "http_code=%{http_code}\n" http://localhost:8080/
```
- `opengrok.service` は `casket-mounts.service` と IPv4 デフォルトルートを `ExecStartPre` で待ってから `casket-ocp-grok` を起動する。
- `http://localhost:8080/` が `200` を返し、`podman logs` で `Indexer finished with success` / `Waiting for reindex to be triggered` になっていれば正常。
- REST API (`/api/v1/...`) は認証有効のため未認証 `curl` は `401 Unauthorized` になる（正常挙動）。

---

## 3. 障害リカバリ・定型作業 Playbook

### Playbook A: `b/<minor>` が `BUILD-FAILED` になった場合
1. **原因箇所の特定**:
   `journalctl --user -u casket-auto-update.service` で対象 minor のログ前後を確認する。
2. **`staging git/ (extracted)` 付近で落ちる場合（`tar` / `gzip` エラー等）**:
   - `phase-b/<minor>/20-git/*.tar.gz` を全数テストして破損アーカイブを特定する:
     ```bash
     for f in phase-b/<minor>/20-git/*.tar.gz; do
       tar -tzf "$f" >/dev/null 2>&1 || echo "FAIL: $f"
     done
     ```
   - `gzip: stdin: decompression OK, trailing garbage ignored` の場合、他 minor の `phase-b/*/20-git/` に同一ハッシュ・正常サイズのアーカイブがあれば `cmp -n` で一致確認の上コピーして修復する（無ければ破損ファイルを削除して `phase-b-fetch-source.sh` / `phase-b-resolve-v2.sh` で再取得）。
3. **再ビルド・staged 登録**:
   ```bash
   ./scripts/casket-build.sh --phase b --unit <minor> --apply
   ```

### Playbook B: `casket-auto-update-operand.service` が途中中断した場合
`b-operand` は 1 minor あたり 5〜8 時間超かかるため、ホスト再起動や `SIGTERM` で途中中断することがある。
1. `state/auto-update-operand.last-run` が前回（18日以上前）のまま更新されていないことを確認する。
2. `a` / `b` の自動更新・手動ビルドと競合しないこと（`systemctl --user is-active casket-auto-update.service casket-auto-update-operand.service` および `lslocks` で `state/auto-update.lock` が保持されていないこと。※ `state/auto-update.lock` は `flock` 用ファイルのため未実行時もファイル自体は残る）を確認する。
3. 再開する（既に `staged` 済みの minor は「現在の catalog digest が staged fingerprint と一致する場合のみ」スキップされ、未完了 minor や更新があった minor のみビルドされる）:
   ```bash
   systemctl --user start casket-auto-update-operand.service
   # 進捗監視:
   journalctl --user -u casket-auto-update-operand.service -f
   ```

### Playbook C: `staged` 済み成果物の本番反映（swap）
1. `python3 scripts/registry.py list --status staged` で対象を確認する。
2. まず dry-run で内容と鮮度ガード（`--allow-older` 要否）を確認する:
   ```bash
   ./scripts/casket-swap.sh --phase <a|a-rpm|b|b-operand> --unit <unit>
   ```
3. 問題なければ `sudo` で本番反映する（`sudo` がパスワード要求する場合はユーザーに案内する。途中で失敗した場合はマウント実体と `registry.json` の整合、および再実行対象が承認済みの `entry_id` / artifact であることを確認してから再実行する）:
   ```bash
   sudo ./scripts/casket-swap.sh --phase <a|a-rpm|b|b-operand> --unit <unit> --apply
   ```
4. **OpenGrok への反映・孤立 index 整理（段階的ゲート）**:
   `stage-sources.sh` は preview モードが無く、実行すると共有の `/srv/opengrok-src` ツリー全体を再構築する。手順を 2 段階に分けて実行する：
   1. まず期待するマウントがすべて揃っていること（`systemctl status casket-mounts.service` 等）を確認し、ユーザー承認の上で **`--prune-index` なし** でステージングを実行する：
      ```bash
      ./opengrok/scripts/stage-sources.sh
      ```
   2. 出力された孤立（orphan）index / xref 一覧をユーザーへ提示し、**別途承認を得てから** `--prune-index` を実行する：
      ```bash
      ./opengrok/scripts/stage-sources.sh --prune-index
      ```
   3. **コンテナ再作成 / 再インデックス**: Phase A のパッチ追加などで `/srv/sources-*` のマウント構成が変わった場合、通常の `restart` では新しい bind mount がコンテナに反映されない。必ず `run-opengrok.sh` でコンテナを再作成し、新マウント先のソースがインデックス・閲覧できることを確認する：
      ```bash
      ./opengrok/scripts/run-opengrok.sh
      ```

### Playbook D: retired 成果物の整理（cleanup）
1. dry-run で 14 日経過済みの削除対象一覧を確認する:
   ```bash
   ./scripts/casket-cleanup.sh
   ```
2. ユーザー承認後（または委任時）に実行する:
   ```bash
   ./scripts/casket-cleanup.sh --apply
   ```

### Playbook E: 作業完了後の `handover.md` 更新
- 完了した項目（期日付き確認、retired 削除、障害復旧など）は [handover.md](../handover.md) から削除または最新化し、未完了項目のみを残す。
