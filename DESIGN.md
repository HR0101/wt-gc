# wt-gc 設計書（確定版）

## 1．概要と目的

`wt-gc` は，大量の `git worktree` と複数の AI CLI を並列運用する macOS 環境において，worktree の棚卸し・キャッシュ減量・安全な削除・ランタイム衝突（ポートおよび一時DB）の防止・24GBユニファイドメモリ衛生を単一 CLI で提供する開発補助ツールである．

### 解決する課題

- `~/Projects` 配下（特に `CreateApp/` の `ArkServer-*`，`BusTimeApp-*` 等）に数十個以上の worktree が滞留し，`.build`・`DerivedData`・`node_modules` による SSD 圧迫と Spotlight（`mds`/`mdworker`）負荷が発生している．
- 手動の `git worktree remove` は未コミット変更や未マージ PR の誤削除リスクが高く，整理が先送りされやすい．
- 並列 worktree 間で開発サーバのポート番号や一時 DB パスが衝突する．
- 24GB メモリ環境で孤立した `sourcekit-lsp` や残留した `.git/index.lock` が並列開発の妨げになる．

### 設計原則と確定方針

- **実装言語・構成**：独立リポジトリ，**Swift 6 ネイティブ CLI（SwiftPM，外部依存ゼロ）**．`TaskGroup` による並列走査で65個超の worktree を1秒未満で処理する．
- **走査スコープ**：既定で `~/Projects` 全体を再帰走査する．除外ディレクトリ（`.build`，`DerivedData`，`node_modules`，`.git`，`.venv`，`venv`，`Pods`，`target`，`.swiftpm`）で早期枝刈りし，最大探索深度（既定 `MAX_SCAN_DEPTH = 4`）で無駄な探索を防ぐ．
- **安全デフォルト**：削除系操作は既定で `--dry-run`，`--apply` 明示時のみ実変更．PR 未作成・上流ブランチ未設定のローカル専用 worktree は完全削除の対象外とし，N日超過時のキャッシュ減量（`--caches-only`）のみ許可する．
- **非介入原則**：`wt-gc env` は標準出力への `export` 出力のみとし，作業ツリー内のファイル（`.env.local` 等）は一切生成・変更しない．
- **絵文字禁止・コード規約準拠**：2スペースインデント，camelCase，日本語コメント，単一責任，定数化，明示的エラーハンドリング．

## 2．共通 `devflow` 契約との接続

- **状態出力先**：`~/.local/state/devflow/worktrees.json`（権限 `0600`，一時ファイル＋`fsync`＋`rename(2)` による原子置換）
- **参照元**：`~/.local/state/devflow/sessions/<key>.json`（稼働中 AI CLI の `pid` と `cwd` を照合し，作業中 worktree を保護する）
- **消費者**：`devflow-jump`（`j` / `rs`），`claude-statusline`，`Subghost` が `worktrees.json` を読み取り専用で参照する．

### `worktrees.json` スキーマ（`schemaVersion: 1`）

```json
{
  "schemaVersion": 1,
  "updatedAt": 1766850000,
  "memory": {
    "pressureLevel": "normal",
    "swapUsedMb": 512,
    "diskFreeGb": 120.4
  },
  "warnings": [
    {
      "kind": "stale_index_lock",
      "path": "/Users/Rhara/Projects/CreateApp/ArkServer-foo/.git/index.lock",
      "ageSeconds": 920
    }
  ],
  "worktrees": [
    {
      "path": "/Users/Rhara/Projects/CreateApp/ArkServer-foo",
      "repo": "ArkServer",
      "branch": "feature/foo",
      "dirty": false,
      "unpushedCount": 0,
      "prNumber": 245,
      "prState": "MERGED",
      "activeAgentPids": [],
      "cacheBytes": 1284505600,
      "idleDays": 9,
      "assignedPort": 34812,
      "candidateAction": "prune"
    }
  ]
}
```

## 3．CLI インターフェース

```text
wt-gc status [--root PATH] [--max-depth N] [--json] [--no-gh]
wt-gc prune  [--root PATH] [--dry-run | --apply] [--caches-only] [--days N]
wt-gc env    [--path PATH]
wt-gc health [--root PATH] [--json]
```

### 各サブコマンドの仕様

1. **`wt-gc status`**
   - `~/Projects`（または `--root` 指定パス）配下の git リポジトリ・worktree を並列走査し，1行1 worktree の固定幅テーブル（または `--json`）で表示する．
   - 表示列：`WORKTREE`, `BRANCH`, `DIRTY`, `UNPUSHED`, `PR`, `CACHE_MB`, `IDLE_D`, `ACTIVE_PID`, `ACTION`．
   - 走査完了時に `~/.local/state/devflow/worktrees.json` を原子更新する．
2. **`wt-gc prune`**
   - 既定は `--dry-run`（対象と削減見込み容量のみ表示）．
   - `--apply` 指定時のみ，完全削除条件をすべて満たす worktree を `git worktree remove` で削除する．
   - `--caches-only` 指定時は，ディレクトリとブランチを残したまま `--days`（既定 7 日）以上未更新の worktree 配下にある `.build` / `DerivedData` / `node_modules` のみを削除する．
   - 走査したビルドキャッシュディレクトリに `.metadata_never_index` が未配置なら自動配置し，Spotlight 負荷を抑止する．
3. **`wt-gc env`**
   - 対象 worktree の正規化絶対パス（`realpath`）から `CryptoKit` SHA-256 を算出し，決定論的に専用ポート番号（`30000 + (hash % 10000)`）と一時作業ディレクトリ（`/tmp/devflow-wt/<short_hash>/`）を決定する．
   - `eval "$(wt-gc env)"` でそのまま取り込める形式で `export DEVFLOW_PORT=...`, `export DEVFLOW_TMP_DIR=...`, `export DEVFLOW_DERIVED_DATA=...` を標準出力へ返す（ファイル非介入）．
4. **`wt-gc health`**
   - 24GB メモリ衛生チェックを実行し，警告のみを出力する（自動 kill やロック強制削除は行わない）．

## 4．安全削除判定・並列制御・衛生チェック

### 完全削除条件（すべて AND で満たす場合のみ `candidateAction = "prune"`）

1. `git status --porcelain` の出力が空であること（未コミット・未追跡ファイルなし）．
2. 上流ブランチが設定されており，未 push コミット数（`@{u}..HEAD`）が 0 であること．
3. 紐付く PR が `MERGED` または `CLOSED` であること（親リポジトリ単位で1回だけ `gh pr list --state all --limit 200 --json number,headRefName,state` を取得してブランチ名で突合）．
4. `~/.local/state/devflow/sessions/*.json` の生存 PID および `lsof` で確認した稼働中 AI CLI の CWD に一致しないこと．

※ PR 未作成・上流未設定の worktree は完全削除の対象外とし，`--caches-only` によるキャッシュ減量のみを許可する．

### Swift 6 並列走査とロック競合防止

- `TaskGroup` の同時 `git` サブプロセス実行数をセマフォまたはチャンク分割で上限（`MAX_CONCURRENT_GIT_TASKS = 8`）に制限し，ファイルディスクリプタ枯渇と同一親リポジトリの `.git/index.lock` 競合を防ぐ．
- 同一親リポジトリに属する worktree 群の `git` 読み取りには `GIT_OPTIONAL_LOCKS=0` を付与してロック競合を回避する．

### 24GB メモリ衛生・ロック検知

- **メモリ・スワップ**：`sysctl vm.swapusage`，`memory_pressure -Q`，`df -k /` を取得し，swap 2GB 超または空き容量 30GB 未満で警告する．
- **孤立 `sourcekit-lsp`**：削除済み worktree を参照しているプロセスや長時間アイドル占有プロセスを検知して PID とパスを報告する．
- **stale `.git/index.lock`**：更新時刻から 600 秒以上経過し，かつ同一リポジトリ対象の `git` プロセスが存在しない場合のみ警告を出力する．

## 5．ファイル構成（SwiftPM 外部依存ゼロ）

```text
wt-gc/
├── DESIGN.md
├── Package.swift                  # swift-tools-version: 6.0，外部依存ゼロ
├── Sources/
│   └── WtGc/
│       ├── Main.swift             # CLI 引数パース・サブコマンド振り分け
│       ├── Scanner.swift          # ~/Projects 再帰走査・除外枝刈り・並列 git 検査
│       ├── Pruner.swift           # 安全削除判定・キャッシュ減量・.metadata_never_index
│       ├── EnvAllocator.swift     # SHA-256 決定論的ポート・一時パス export 出力
│       ├── HealthMonitor.swift    # メモリ圧迫・孤立 sourcekit-lsp・stale lock 検知
│       └── StateStore.swift       # worktrees.json の原子書込・sessions 読取
├── Tests/
│   └── WtGcTests/
│       └── WtGcTests.swift        # Swift Testing / XCTest 自動テスト
└── install.sh                     # swift build -c release 後に ~/.local/bin/wt-gc へ配置
```

## 6．段階的 MVP 実装計画

- **Step 1**：SwiftPM プロジェクト初期化，`Scanner`（除外枝刈り・`GIT_OPTIONAL_LOCKS=0` 並列走査）と `StateStore`（`worktrees.json` 原子書込）を実装する．
- **Step 2**：親リポ単位1回の `gh pr list` 突合，稼働 AI PID 照合，`Pruner`（`--dry-run` / `--apply` / `--caches-only`）を実装する．
- **Step 3**：`EnvAllocator`（`wt-gc env`）と `HealthMonitor`（`wt-gc health`）を追加し，`install.sh` を整備する．

## 7．検証テストケース

1. **安全保護テスト**：PR が `MERGED` でも dirty または未 push がある worktree，および PR 未作成・上流未設定の worktree が `wt-gc prune --apply` で削除されず保護されること．
2. **枝刈り・ロック非競合テスト**：`~/Projects` 相当のテスト階層で `.build` / `node_modules` 配下へ潜らず走査が完了し，600 秒超のダミー `.git/index.lock` のみ警告されること．
3. **決定論的割当と原子更新テスト**：`wt-gc env` が作業ツリーにファイルを一切作らず常に同一ポートを出力し，並列実行しても `worktrees.json` が破損しないこと．
