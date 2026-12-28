# wt-gc

`git worktree` の棚卸し，キャッシュ減量，安全な削除，ポートの割当，メモリ衛生の確認を行う macOS 用 CLI です．Swift 6 で書かれており，外部ライブラリには依存しません．設計の詳細は [DESIGN.md](DESIGN.md) にあります．

## 導入

```bash
./install.sh   # release ビルドの後，~/.local/bin/wt-gc に配置します
swift test     # 一時ディレクトリの中だけで動く自動テストです
```

PR の確認には，ログイン済みの `gh` が必要です．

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
6. `.gitignore` で無視されたファイルが，作り直せるもの（`node_modules`，`__pycache__`，`.next` など）だけである．`.env.local` や `data/` があれば残す．
7. 本体の作業ツリーではなく，`git worktree lock` で固定されておらず，内部に別の作業ツリーがない．

保護した理由は `wt-gc prune` の一覧と，`wt-gc status --json` の `protectionReasons` で確認できます．

## 復元

`prune --apply` は，削除の前にパス，ブランチ，コミットを `~/.local/state/devflow/wt-gc-history.jsonl` に記録します．記録できないときは削除しません．削除の後に表示される `git worktree add` のコマンドで，worktree を元の場所に作り直せます．無視されていたキャッシュ類は戻りません．

## キャッシュの減量

`--caches-only` は PR や上流の有無を問わず，指定日数以上使われていない worktree の `.build`，`DerivedData`，`node_modules` だけを消します．プロセスが使っている worktree，git で管理されているディレクトリ，シンボリックリンクは対象外です．本体の作業ツリーは，`--include-main` を付けたときだけ対象になります．

## 衛生チェック

`health` は警告だけを行い，何も変更しません．対象は，スワップ，ディスクの空き容量，`sourcekit-lsp`，古い `index.lock`，ディレクトリが消えた worktree の登録です．登録は，外部ディスクが未接続の場合にも同じように見えるため，表示されたコマンドで中身を確かめてから整理してください．

## 注意

- `env` はパスを出力するだけで，ディレクトリを作りません．使う前に `mkdir -p "$DEVFLOW_TMP_DIR"` を実行してください．
- 相対パスで起動した後に別の場所へ移ったプロセスは，使用中と判断できないことがあります．

## 状態ファイル

`~/.local/state/devflow/worktrees.json` に，権限 `0600` で原子的に書き込みます．環境変数 `DEVFLOW_STATE_DIR` で場所を変更できます．

- `--root` で一部だけを走査した場合，範囲外の worktree の情報は残します．
- `prune --apply` で削除した worktree は，一覧から外します．
- 値がない項目（PR がない場合の `prNumber` など）は `null` です．`candidateAction` は `prune`，`caches-only`，`keep` のいずれかです．
- `status` は，既定ブランチ（`main`，`master`）だけを使っているリポジトリの PR を調べません．
