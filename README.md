# wt-gc

[English](README.md) · [日本語](README.ja.md)

[![CI](https://github.com/HR0101/wt-gc/actions/workflows/ci.yml/badge.svg)](https://github.com/HR0101/wt-gc/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-0A84FF)](LICENSE)

A macOS CLI that finds `git worktree` checkouts whose pull requests are already merged or closed, checks that removing them is safe, and cleans them up. It can also trim build caches, assign a stable port to each worktree, and report on memory and disk health. Written in Swift 6 with no third-party dependencies.

> [!WARNING]
> With `--apply`, wt-gc really deletes worktree and cache directories. Run it without `--apply` first and read the list. The software comes with no warranty, and the author is not liable for any loss of data ([MIT License](LICENSE)).

> [!NOTE]
> The command output and [DESIGN.md](DESIGN.md) are in Japanese only. See [Reading the output](#reading-the-output) for the labels in English.

## Requirements

- macOS 14 or later. It has only been tested on macOS 26 with Apple silicon, not on macOS 14 or 15 or on Intel Macs.
- `git`, and Swift 6 to build it (Xcode 16 or later, or the matching Command Line Tools). Tested with Swift 6.4.
- Repositories hosted on GitHub, and [`gh`](https://cli.github.com/) logged in. A worktree is never removed unless its pull request can be checked, so without `gh` there is nothing to remove.

## Install

```bash
brew install HR0101/tap/wt-gc
gh auth login   # only if you have not logged in to gh yet
```

Homebrew builds wt-gc from source and installs `gh` as well. To build it yourself instead:

```bash
git clone https://github.com/HR0101/wt-gc.git
cd wt-gc
./install.sh   # builds a release binary and puts it in ~/.local/bin/wt-gc
```

In that case, add `~/.local/bin` to your `PATH` if it is not there yet.

Next, tell wt-gc where you keep your repositories. The default is `~/Projects`.

```bash
export WT_GC_ROOT="$HOME/src"   # put this in ~/.zshrc to avoid typing --root
wt-gc status --dry-run          # lists every checkout and changes nothing
```

## Usage

```bash
wt-gc status                        # list checkouts and update worktrees.json
wt-gc status --dry-run --no-gh      # don't write the state file or look up pull requests
wt-gc prune                         # show what would be removed (changes nothing)
wt-gc prune --apply                 # remove the worktrees that meet every condition
wt-gc prune --caches-only --days 14 # show caches in worktrees idle for 14 days or more
wt-gc prune --caches-only --include-main # include caches in main checkouts
eval "$(wt-gc env)"                 # load the port and temporary paths for this worktree
wt-gc health                        # check memory, disk, stale locks and registrations
```

`--root PATH` takes precedence over `WT_GC_ROOT`. The exit code is 0 on success, 1 on a runtime failure and 2 on a usage error.

## When a worktree is removed

wt-gc runs `git worktree remove`, without `--force`, only when all of the following are true. The branch is kept. Anything that cannot be determined counts as a reason to keep the worktree.

1. There are no uncommitted changes or untracked files.
2. The branch has a remote upstream and no unpushed commits.
3. Its pull request is `MERGED` or `CLOSED`, and no open pull request uses the same branch name.
4. The HEAD commit is part of that pull request. This catches reused branch names and commits added after the merge.
5. No process is using it, including AI CLIs, shells and development servers. wt-gc looks at working directories and at absolute paths in launch arguments.
6. The only ignored files are ones that can be regenerated (listed below). A worktree containing `.env.local` or `data/` is kept.
7. It is not the main checkout, it is not locked with `git worktree lock`, and no other checkout is nested inside it.

`wt-gc prune` shows why each worktree was kept. `wt-gc status --json` gives the same reasons as English codes in `protectionReasons`.

### Names treated as regenerable

Files and directories with these names are deleted along with the worktree. If you keep anything important under one of them, move it first.

`.build`, `DerivedData`, `node_modules`, `.swiftpm`, `.venv`, `venv`, `Pods`, `target`, `__pycache__`, `.pytest_cache`, `.mypy_cache`, `.ruff_cache`, `.next`, `next-env.d.ts`, `test-results`, `.DS_Store`, `*.pyc`, `*.tsbuildinfo`

### What else `--apply` writes

`prune --apply` puts an empty `.metadata_never_index` file in the caches that remain under the scanned directory (`.build`, `DerivedData` and `node_modules`), including those in main checkouts. It stops Spotlight from indexing them.

## Restoring a worktree

Before removing anything, `prune --apply` records the path, branch and commit in `~/.local/state/devflow/wt-gc-history.jsonl`. If it cannot write the record, it does not remove the worktree. Afterwards it prints a `git worktree add` command that recreates each worktree in its original place. Ignored files such as caches do not come back.

```bash
jq -r .restoreCommand ~/.local/state/devflow/wt-gc-history.jsonl   # list the restore commands
```

## Trimming caches

`--caches-only` deletes only `.build`, `DerivedData` and `node_modules`, in worktrees that have been idle for the given number of days (7 by default). It does not look at pull requests or upstreams. It skips worktrees in use, directories tracked by git, and symbolic links. Main checkouts are skipped unless you add `--include-main`.

## Health checks

`health` only warns and never changes anything. It checks swap usage, free disk space, `sourcekit-lsp` processes, old `index.lock` files, and worktree registrations whose directory is gone. A disconnected external disk also looks like a missing directory, so run the printed command and check before you clean up a registration.

## Reading the output

The table from `status` has English headers, and its last column is `prune` (can be removed), `caches-only` (only its caches can be trimmed) or `keep`. In the `PR` column, `-` means no pull request was found or needed, and `?` means it could not be checked. `prune` uses these labels:

| Label | Meaning |
| --- | --- |
| 対象 | Will be removed when you add `--apply` |
| 完了 | Removed |
| 保護 | Kept, followed by the reasons |
| 中止 | Skipped, because something changed between the scan and the removal |
| 失敗 | Failed, followed by the error |

## Notes

- The reported size can be larger than the space you get back, because it includes blocks shared with other files (APFS clones and hard links).
- Only the 200 most recent pull requests of each repository are checked. A worktree with an older pull request is treated as having none, and is kept.
- `env` only prints paths and does not create the directories. Run `mkdir -p "$DEVFLOW_TMP_DIR"` before using it.
- A process that was started with a relative path and then moved to another directory may not be detected as using the worktree.

## State files

wt-gc writes `~/.local/state/devflow/worktrees.json` atomically with mode `0600`. Set `DEVFLOW_STATE_DIR` to use another directory. The file contains repository paths and branch names, so take care before sharing it.

- When you scan only part of your repositories with `--root`, entries outside that directory are kept.
- Worktrees removed by `prune --apply` are taken off the list.
- `status` does not look up pull requests for repositories where only the default branch (`main` or `master`) is checked out.

## Development

```bash
swift test   # runs entirely inside temporary directories
```

## License

[MIT License](LICENSE)
