# Zoekt Search Backend Evaluation (Issue #30)

This document records the proof-of-concept benchmark of [sourcegraph/zoekt](https://github.com/sourcegraph/zoekt) alongside OpenGrok for `ocp-source-collector`, the `casket-mcp` integration design, and the Web UI strategy.

---

## 1. PoC Benchmark Results

Measured with `zoekt-index` / `zoekt-webserver` (`v0.0.0-20261130225742-f85b0cf27ec6`) and `Universal Ctags 6.2.1` against mounted Phase A caskets (`ocp-4.20.46`).

| Metric | OpenGrok (`ocp-4.20.*`) | Zoekt (`ocp-4.20.46`) | Notes |
|---|---|---|---|
| **Index disk footprint** | ~35 GB (`20G` index + `15G` xref) | ~26–28 GB (~2.7–3.0× corpus) | Zoekt embeds file content + trigram postings in shards |
| **Inode count** | Millions of `.gz` xref files | **~100 shard files** (~270 MB each) | Sequential mmap shards avoid SSD inode exhaustion and can live on HDD |
| **Webserver RAM** | 24 GB JVM (`CATALINA_OPTS=-Xmx24g`) + 3×8 GB indexer JVMs | **~32 MB RSS** (1-shard baseline; OS page-cache backed) | Dramatic RAM reduction vs. Tomcat + parallel Java indexers |
| **Symbol indexing (`etcd`, 1,494 files)** | — | **0.96 s** (46,678 symbols, 1 shard / 25 MB) | Requires `universal-ctags` on `$PATH` (`-require_ctags`) |
| **Query latency (full-text / `sym:`)** | ~100–500 ms | **1.4 – 15.1 ms** | Measured via `POST /api/search` |

### Key Operational Findings
1. **Universal Ctags binary name**: `go-ctags` probes `universal-ctags` on `$PATH`, whereas Fedora packages it as `/usr/bin/ctags`. Without a symlink (`universal-ctags -> /usr/bin/ctags`), `zoekt-index` silently skips symbol extraction and `sym:` queries return 0 matches. `containers/zoekt/Containerfile` creates this symlink and indexing should pass `-require_ctags`.
2. **Shard storage tier**: Unlike OpenGrok (whose millions of tiny `.gz` xref files require SSD), Zoekt writes ~270 MB sequential shard files. Shards can safely be stored on bulk HDD storage and served via OS page cache without inode pressure. Do **not** point `-index` at a `tmpfs`-backed `/tmp` for full-release indexing (a full Phase A release produces ~26–28 GB of shards).
3. **JSON API encoding**: `POST /api/search` (enabled with `zoekt-webserver -rpc`) returns Base64-encoded UTF-8 `Line` bytes inside `Result.Files[].LineMatches[]`, along with `Duration` (nanoseconds), `FileCount`, and `MatchCount`.

---

## 2. `casket-mcp` Integration

`mcp/backends.py` and `mcp/casket_mcp.py` now expose Zoekt alongside OpenGrok and ripgrep:

- **Configuration**: `ZOEKT_URL` (default `http://localhost:6070`).
- **Tools**:
  - `search_text(..., engine="auto" | "opengrok" | "zoekt" | "ripgrep")`
  - `search_symbol(..., engine="auto" | "opengrok" | "zoekt")`
- **Auto routing**: When `engine="auto"` and no `path` is given, `casket-mcp` tries OpenGrok first (preserving existing behavior for active minors) and falls back to Zoekt if OpenGrok is down. Passing `engine="zoekt"` queries Zoekt directly (useful for older z-stream patches or `deps/` indexed into Zoekt).
- **Path resolution**: Zoekt `(Repository, FileName)` pairs resolve back to real `/srv/sources-*` paths (either via `/srv/<repo>/<file>` when `Repository` is a `sources-*` mount name, or via `OPENGROK_SRC/<repo>/<file>` when indexed from `/srv/opengrok-src`).

---

## 3. Long-Term Web UI Strategy

- **Short / Medium Term (Hybrid)**: Keep OpenGrok for interactive clickable cross-reference (`xref`) browsing on the active minors (`config/opengrok-minors.txt`), while running Zoekt (`containers/zoekt/Containerfile`) as a lightweight backend for `casket-mcp` to cover capped-out z-stream patches and `deps/` without exhausting SSD or RAM.
- **Long Term (Optional UI replacement)**: Zoekt's built-in HTML UI (`:6070`) is functional for regex/symbol lookup but lacks OpenGrok's full interactive xref navigation. If OpenGrok's RAM/SSD maintenance cost becomes prohibitive, evaluate [sourcebot-dev/sourcebot](https://github.com/sourcebot-dev/sourcebot) on top of Zoekt shards as a lighter replacement Web UI.
