# Forrest CLI

`Forrest <subcommand> [flags] [args]`

Two binaries share this command list:

| binary | build | `serve` |
| --- | --- | --- |
| `Forrest` | `nimble buildCli` (default, no `-d:forrestWeb`) | absent |
| `Forrest-web` | `nimble buildWeb` (`-d:forrestWeb --threads:on`) | present |

`Forrest --help` lists subcommands. `Forrest <subcommand> --help` lists that command's flags. Flag names are the proc parameter names. Paths on the command line are repository-relative; stored keys use `./relative/path` and forward slashes.

`tag` and `clone_file_sparse` are not dispatch commands yet.

## Commands

| command | flags | what it does |
| --- | --- | --- |
| `init` | | Creates `.Forrest/` (`objects`, `serialized`, `commits`, `branches`), `HEAD` (`main`), and empty `branches.json`. Prints `Initalized empty Forrest repository`. |
| `hash_object` | `--filename` | Hashes the file (SHA3-256) and writes `.Forrest/objects/<oid>` when that object is missing. Prints the OID. |
| `cat_file` | `--oid` | Prints the object bytes for `--oid`. |
| `write_tree` | | Hashes the worktree, skipping `.clearing` matches, and writes `serialized/Forrest.json`. Does not read or update the index. Prints the change map. |
| `read_tree` | | Writes the newest OID of each path in `Forrest.json` into the worktree. Destructive. |
| `add` | paths | Stages files or directories. A missing tracked file is staged for deletion. `.` stages the worktree. A path matching `.clearing` is not staged. |
| `unstage` | paths | Removes paths from the index. `.` clears the index. A directory removes staged paths under it. Does not change the worktree. |
| `status` | | Prints `Staged:` (`new`, `modified`, `deleted`), `Unstaged:` (`modified`, `deleted`), and `Untracked:`. |
| `commit` | `--message` | Writes a commit from the index. Prints the commit OID. An empty index prints `nothing to commit` and does not write a commit. Outside a repo, prints `not a Forrest repository`. |
| `log` | `--oid` | Prints that commit's change map, message, and parents. |
| `branch` | | Lists branches. The current branch is prefixed with `* `. |
| `checkout` | `--tag`, `--create` | Switches to `--tag`. `--create` creates the branch at the current commit. Refuses when the index is non-empty or the worktree does not match `HEAD`. |
| `merge` | `--tag` | Merges `--tag` into the current branch. A fast-forward moves the branch pointer and prints `fast-forward`. Other merges stage the result and print `merge staged; commit to finish`, or write conflict markers and print `conflicts:`. |
| `checkout_commit` | `--oid` | Writes that commit's tree into the worktree. Does not move the branch. Destructive. |
| `roll_back_file` | `--fileandpath`, `--oid` | Writes one historical OID of a tracked file. Destructive. |
| `show_oid_history` | `--fileandpath` | Prints the OID list stored for that path. |
| `set_remote` | `--remotename`, `--remoteorigin` | Saves a remote name mapped to a local `.Forrest` directory path. |
| `list_remotes` | | Prints the remote table. |
| `clone_repo` | `--remoterepotag` | Copies that remote's `.Forrest` directory onto `./.Forrest`, then reads the tree. Destructive. |
| `clone_file_full` | `--remoterepotag`, `--fileandpath` | Copies the remote `.Forrest` and writes one file. Records remote `parent`. Destructive. |
| `clone_file_multi` | `--remoterepotag`, `--filesandpaths` | Copies the remote `.Forrest` and writes a comma-separated file list. Records remote `parent`. Destructive. |
| `serve` | | Web binary only. Starts the multi-repository server described in `docs/deploy.md` and `docs/api.md`. This revision prints `Forrest serve is not implemented yet` and exits 1. |

## `.clearing`

A `.clearing` file in the worktree root uses gitignore rules: comments, globs, `dir/`, `**`, and `!` to un-ignore. `add`, `status`, and `write_tree` skip untracked paths that match. Tracked files stay tracked. `.git` and `.Forrest` are always skipped. `read_tree` and `checkout_commit` leave ignored files on disk.

## Repository layout

| path | contents |
| --- | --- |
| `.Forrest/objects/<oid>` | file bytes |
| `.Forrest/commits/<oid>` | JSON commit (`commitMessage`, `commitContent`, `changes`, `parents`) |
| `.Forrest/branches/branches.json` | branch name to commit OID (`main` starts empty) |
| `.Forrest/HEAD` | current branch name |
| `.Forrest/serialized/Forrest.json` | path to ordered file OIDs |
| `.Forrest/serialized/index.json` | staged `IndexEntry` rows |
| `.Forrest/serialized/deleted.json` | deleted tracked paths |
| `.Forrest/serialized/remotes.json` | remote name to path |
