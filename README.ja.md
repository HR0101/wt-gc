# wt-gc

[English](README.md) · [日本語](README.ja.md)

[![CI](https://github.com/HR0101/wt-gc/actions/workflows/ci.yml/badge.svg)](https://github.com/HR0101/wt-gc/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-0A84FF)](LICENSE)

PR がマージまたはクローズされた `git worktree` を見つけ，安全を確かめてから片付ける macOS 用 CLI です．キャッシュの減量，worktree ごとのポートの割当，メモリやディスクの確認もできます．Swift 6 で書かれており，外部ライブラリには依存しません．設計の詳細は [DESIGN.md](DESIGN.md) にあります．

> [!WARNING]
> `--apply` を付けると，worktree やキャッシュのディレクトリを実際に削除します．先に `--apply` なしで実行し，表示された一覧を確かめてください．無保証で提供しており，削除によって生じた損害の責任は負いません（[MIT License](LICENSE)）．

## 必要なもの

- macOS 14 以降．動作を確かめたのは Apple シリコンの macOS 26 だけで，macOS 14・15 と Intel Mac では試していません．
- `git` と，ビルドに使う Swift 6（Xcode 16 以降か，同じ世代の Command Line Tools）．動作は Swift 6.4 で確かめました．
- GitHub のリポジトリと，ログイン済みの [`gh`](https://cli.github.com/)．PR を確認できない worktree は削除しないため，`gh` がないと削除の候補は出ません．

## 導入

```bash
brew install HR0101/tap/wt-gc
gh auth login   # gh にまだログインしていない場合だけ
```

Homebrew がソースからビルドし，`gh` も一緒に導入します．自分でビルドする場合は，次のようにします．

```bash
git clone https://github.com/HR0101/wt-gc.git
cd wt-gc
./install.sh   # release ビルドの後，~/.local/bin/wt-gc に配置します
```

この場合，`~/.local/bin` が `PATH` に入っていなければ追加してください．

次に，リポジトリを置いている場所を指定します．省略したときは `~/Projects` を調べます．

```bash
export WT_GC_ROOT="$HOME/src"   # ~/.zshrc などに書いておくと，毎回の --root を省けます
wt-gc status --dry-run          # 何も変更せずに一覧を表示します
```

## 使い方

```bash
wt-gc status                        # 一覧を表示し，worktrees.json を更新する
wt-gc status --dry-run --no-gh      # 状態ファイルを更新せず，PR も確認しない
wt-gc prune                         # 削除対象と削減見込みを表示する（変更なし）
wt-gc prune --apply                 # 条件を満たす worktree を削除する
wt-gc prune --caches-only --days 14 # 14 日以上未更新の worktree のキャッシュを調べる
wt-gc prune --caches-only --include-main # 本体の作業ツリーのキャッシュも調べる
eval "$(wt-gc env)"                 # 専用のポートと一時パスを取り込む
wt-gc health                        # メモリ，ディスク，古いロックや登録などを調べる
```

終了コードは，成功が 0，実行時の失敗が 1，引数の誤りが 2 です．

## 完全削除の条件

次のすべてを満たす worktree だけを `git worktree remove` で削除します．`--force` は使わず，ブランチは残します．判定できない項目があれば保護します．

1. 未コミットの変更と未追跡ファイルがない．
2. リモートの上流ブランチがあり，未 push のコミットがない．
3. 紐付く PR が `MERGED` または `CLOSED` で，同じブランチ名の開いた PR がない．
4. HEAD のコミットが，その PR に含まれている（ブランチ名の使い回しや，マージ後の追加コミットを見分けるため）．
5. AI CLI，シェル，開発サーバなどのプロセスが使っていない．作業ディレクトリと，起動時の引数に書かれた絶対パスで判断する．
6. `.gitignore` で無視されたファイルが，後述の「作り直せるもの」だけである．`.env.local` や `data/` があれば残す．
7. 本体の作業ツリーではなく，`git worktree lock` で固定されておらず，内部に別の作業ツリーがない．

保護した理由は `wt-gc prune` の一覧と，`wt-gc status --json` の `protectionReasons` で確認できます．

### 作り直せるものとして扱う名前

次の名前のファイルとディレクトリは，worktree と一緒に消えます．大事なものを同じ名前で置いている場合は，先に移してください．

`.build`，`DerivedData`，`node_modules`，`.swiftpm`，`.venv`，`venv`，`Pods`，`target`，`__pycache__`，`.pytest_cache`，`.mypy_cache`，`.ruff_cache`，`.next`，`next-env.d.ts`，`test-results`，`.DS_Store`，`*.pyc`，`*.tsbuildinfo`

### 削除のほかに書き込むもの

`prune --apply` は，走査した範囲に残っているキャッシュ（`.build`，`DerivedData`，`node_modules`）に，空のファイル `.metadata_never_index` を置きます．Spotlight の索引作成を止めるためのもので，本体の作業ツリーにあるキャッシュも対象です．

## 復元

`prune --apply` は，削除の前にパス，ブランチ，コミットを `~/.local/state/devflow/wt-gc-history.jsonl` に記録します．記録できないときは削除しません．削除の後に表示される `git worktree add` のコマンドで，worktree を元の場所に作り直せます．無視されていたキャッシュ類は戻りません．

```bash
jq -r .restoreCommand ~/.local/state/devflow/wt-gc-history.jsonl   # 復元コマンドの一覧
```

## キャッシュの減量

`--caches-only` は PR や上流の有無を問わず，指定日数以上使われていない worktree の `.build`，`DerivedData`，`node_modules` だけを消します．プロセスが使っている worktree，git で管理されているディレクトリ，シンボリックリンクは対象外です．本体の作業ツリーは，`--include-main` を付けたときだけ対象になります．

## 衛生チェック

`health` は警告だけを行い，何も変更しません．対象は，スワップ，ディスクの空き容量，`sourcekit-lsp`，古い `index.lock`，ディレクトリが消えた worktree の登録です．登録は，外部ディスクが未接続の場合にも同じように見えるため，表示されたコマンドで中身を確かめてから整理してください．

## 注意

- 表示される削減容量は，実際に増える空き容量より大きいことがあります．ほかのファイルと実体を共有している分（APFS のクローンやハードリンク）も合計するためです．
- PR は，リポジトリごとに新しいものから 200 件まで調べます．それより古い PR の worktree は「PR 未作成」と判断して残します．
- `env` はパスを出力するだけで，ディレクトリを作りません．使う前に `mkdir -p "$DEVFLOW_TMP_DIR"` を実行してください．
- 相対パスで起動した後に別の場所へ移ったプロセスは，使用中と判断できないことがあります．

## 状態ファイル

`~/.local/state/devflow/worktrees.json` に，権限 `0600` で原子的に書き込みます．環境変数 `DEVFLOW_STATE_DIR` で場所を変更できます．リポジトリのパスやブランチ名が含まれるので，人に渡すときは注意してください．

- `--root` で一部だけを走査した場合，範囲外の worktree の情報は残します．
- `prune --apply` で削除した worktree は，一覧から外します．
- 値がない項目（PR がない場合の `prNumber` など）は `null` です．`candidateAction` は `prune`，`caches-only`，`keep` のいずれかです．
- `status` は，既定ブランチ（`main`，`master`）だけを使っているリポジトリの PR を調べません．

## 開発

```bash
swift test   # 一時ディレクトリの中だけで動く自動テストです
```

## ライセンス

[MIT License](LICENSE)
