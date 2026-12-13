# Forrest CLI

`Forrest <subcommand> [flags] [args]`

Two binaries share this command list:

| binary | build | `serve` |
| --- | --- | --- |
| `Forrest` | `nimble buildCli` (`-d:release --opt:speed --threads:on`, no `-d:forrestWeb`) | absent |
| `Forrest-web` | `nimble buildWeb` (`-d:release --opt:speed -d:forrestWeb --threads:on`) | present |

`Forrest --help` lists subcommands. `Forrest <subcommand> --help` lists that command's flags. Flag names are the proc parameter names. Paths on the command line are relative to the current directory; stored keys use `./relative/path` and forward slashes. Commands find `.Forrest` by walking upward from the current directory, so `add`, `status`, and `commit` work from nested directories. `\` is a separator on every OS and is stored as `/`.

## Commands

| command | flags | what it does |
| --- | --- | --- |
| `init` | | Creates a fresh v2 `.Forrest/` (`FORMAT` schema revision 5, `storage/data.mdb`, `serialized`, `branches`, `tags`), `HEAD`, and empty `branches.json`. Trees, commits, blobs, per-file histories, and the HEAD cache are rows in that database, not loose files. An existing v1 layout, an unknown schema revision (including revisions 1, 2, 3, and 4), or an incomplete `FORMAT` / `data.mdb` pair is refused with `unsupported repository format` or `incomplete repository format` and is not modified. Opening an existing v2 repository does not erase it. The branch name is `core.defaultBranch` (`main` unless config says otherwise). Prints `Initalized empty Forrest repository`. |
| `hash_object` | `--filename` | Hashes the file (SHA3-256 plus the fixed salt) and writes an `objects` row when that OID is missing. Prints the OID. |
| `cat_file` | `--oid` | Prints the object bytes for `--oid`. Reads the `objects` row and decompresses an `FRZ1` payload. |
| `config` | `--get`, `--set`, `--list`, `--global` | Reads or writes `user.name`, `user.email`, `storage.compress` (`true` or `false`), `core.defaultBranch`, and `auth.token`. `--list` prints `key=value`. `--get KEY` prints one effective value. `--set KEY VALUE` writes one key. Local `.Forrest/config.json` overrides the global file. `--global` reads or writes the global file only. |
| `write_tree` | | Hashes the worktree, skipping `.clearing` matches, and writes `serialized/Forrest.json`. Does not read or update the index. Prints the change map. |
| `read_tree` | | Writes the newest OID of each path in `Forrest.json` into the worktree. Destructive. |
| `add` | paths | Stages files or directories. A missing tracked file is staged for deletion. `.` stages the worktree. A path matching `.clearing` is not staged. |
| `unstage` | paths | Removes paths from the index. `.` clears the index. A directory removes staged paths under it. Does not change the worktree. |
| `rm` | `--cached` (`-c`), `--force` (`-f`), `--recursive` (`-r`), paths | Removes tracked files or directories from tracking and the worktree, staging deletions. `--cached` keeps files on disk. Refuses modified or staged files unless `--force`. |
| `mv` | `--force` (`-f`), args | Moves tracked files or directories (`<src>... <dst>`), stages deletion of old paths and addition of new paths, and copies each moved file's OID history chain so `show_oid_history` retains prior OIDs. `--force` overwrites an existing destination file. |
| `clean` | `--dryRun` (`-n`), `--force` (`-f`), `--dirs` (`-d`), `--ignored` (`-x`), paths | Removes untracked files from the worktree. Requires `--dryRun` or `--force`. Skips tracked, staged, and `.clearing`-ignored paths unless `--ignored` is passed. `--dirs` also removes untracked directories. |
| `status` | | Prints `Staged:` (`new`, `modified`, `deleted`), `Unstaged:` (`modified`, `deleted`), and `Untracked:`. |
| `commit` | `--message`, `--amend` | Writes a commit from the index. Stores `authorName`, `authorEmail`, and `timestamp` (RFC 3339 UTC). The author is `FORREST_AUTHOR_NAME` / `FORREST_AUTHOR_EMAIL` when set, otherwise `user.name` / `user.email`. `--amend` replaces the tip commit while keeping `HEAD`'s parents and reuses the previous commit message when `--message` is omitted. Records a reflog entry and prints the commit OID. An empty index without `--amend` prints `nothing to commit` and does not write a commit. Outside a repo, prints `not a Forrest repository`. |
| `reflog` | `--limit` | Prints local `HEAD` and branch pointer updates from `.Forrest/reflog.json` newest-first (`<oid> HEAD@{n} <ref>: <action> (<timestamp>)`). Recorded by `commit`, `checkout`, `merge`, `reset`, `revert`, `cherry_pick`, and `rebase`. `--limit N` stops after N entries (0 prints all). |
| `restore` | `--staged` (`-S`), `--worktree` (`-W`), `--source` (`-s`), paths | Restores worktree files and/or staged index entries per path. Defaults to restoring the worktree from the index/HEAD. `--staged` restores index entries from `HEAD` (or `--source`). `--source <ref>` restores from any branch, tag, OID/prefix, `HEAD@{n}`, or `~N`/`^` ref. |
| `reset` | `--soft`, `--mixed`, `--hard`, args | Moves `HEAD` (and current branch) to a target ref/OID (default `HEAD`) and records a reflog entry. `--soft` preserves staged changes in the index and keeps the worktree. `--mixed` (default) clears the index and keeps the worktree. `--hard` clears the index and resets tracked worktree files to the target commit while preserving untracked files. |
| `revert` | `--noCommit` (`-n`), args | Computes the inverse file changes of the target commit via 3-way snapshot reversal and creates a new commit (or stages them with `--noCommit`). Writes conflict markers, records `MERGE_CONFLICTS`, and exits 1 on conflict. Refuses dirty worktrees and merge commits. |
| `stash` | `--message` (`-m`), `--includeUntracked` (`-u`), args | Saves and restores dirty worktree and index state in `.Forrest/stashes/stashes.json`. Subcommands: `push` (default, optional `-m` and `-u` for untracked non-ignored files), `list`, `apply [n]`, `pop [n]`, and `drop [n]` (accepts `n` or `stash@{n}`). `pop` keeps the stash entry on conflict. |
| `blame` | `--ref` | Prints each line of one tracked file with the commit that introduced it (`<oid8> (<author> <timestamp> <line>) <text>`). `--ref` is a branch, tag, `HEAD`, `HEAD@{n}`, `~N`/`^`, full OID, or 8+ char prefix (default `HEAD`). A binary file prints `binary file:`. |
| `grep` | `-i`, `-n`, `--ref`, `--literal`, args | Searches tracked file contents at `--ref` (default `HEAD`). The first argument is the pattern; later arguments limit paths. The pattern is a regular expression unless `--literal` is set. `-i` ignores case. `-n` prints `path:line:text`; without it the line number is omitted. A matching binary file prints `Binary file <path> matches`. No matches prints nothing and exits 0. |
| `cherry_pick` | args | Copies one commit onto `HEAD` as a new single-parent commit, keeping the source message and author. Prints the new OID. A merge commit is refused. An empty result prints `nothing to cherry-pick`. Conflicts write markers, stage the clean parts, and exit 1 without moving `HEAD`. |
| `rebase` | `--onto`, `--continue`, `--abort`, args | Replays the current branch's first-parent commits that are not in `<upstream>` onto `<upstream>` (or `--onto`). `rebase <upstream> [branch]` checks out `[branch]` first when it is given. A clean replay prints `rebased onto <oid8>`. Conflicts stop with markers and `.Forrest/REBASE_STATE.json`; resolve, `add`, then `--continue`. `--abort` restores the pre-rebase `HEAD` and deletes that file. Already current prints `already up to date`. No commits to replay prints `fast-forward` and moves `HEAD` to the new base. |
| `log` | `--oid`, `--limit`, `--oneline`, `--stat`, `--path` | Walks commits reachable from `--oid` (default `HEAD`). A commit is printed only after every descendant in that walk, and the newest timestamp is chosen when several commits are ready. Accepts `HEAD`, `HEAD@{n}`, `~N`/`^` parent suffixes, a branch name, a tag name, a full OID, or an 8+ char OID prefix. Prints the OID, author, date, parents, and message. `--oneline` prints an 8-character OID and the subject. `--stat` adds a diffstat against the first parent. `--path` keeps commits whose changes include that path. `--limit N` stops after N printed commits. An unknown ref prints `ref not found:` and exits 1. No commits prints `no commits`. |
| `diff` | `--staged`, `--from`, `--to`, paths | Unified diff. With no flags, compares the worktree to the index. `--staged` compares the index to `HEAD`. `--from` and `--to` compare two commits (`HEAD`, branch, tag, full OID, or 8+ char OID prefix). `--from` alone compares that commit to the worktree. `--to` alone compares `HEAD` to that commit. Paths limit the files. A NUL in the first 8000 bytes prints `Binary files`. A missing side prints `new file` / `deleted file` (or `new file mode 120000` / `deleted file mode 120000` for symlinks), and mode flips print `old mode` / `new mode`. `--staged` with `--from` or `--to` exits 1. |
| `show` | `--oid` | Prints one commit (default `HEAD`) and the unified diff against its first parent. Accepts `HEAD`, a branch name, a tag name, a full OID, or an 8+ char OID prefix. When given an annotated tag, prints the tag header before the commit. |
| `branch` | `--delete` (`-d`), `--forceDelete` (`-D`), `--move` (`-m`), args | With no args, lists branches (marking the current branch or detached `HEAD` with `* `). With one arg, creates a branch at `HEAD`. `--delete` deletes a branch only when merged into `HEAD`. `--forceDelete` deletes even unmerged branches. `--move` renames `[old] <new>` and updates `HEAD` if renaming the current branch. |
| `tag` | `--message` (`-m`), `--delete` (`-d`), `--force` (`-f`), args | With no args, lists tags. `tag <name> [target]` creates a lightweight tag at `HEAD` or `[target]` (branch, tag, or 8+ char OID prefix). Adding `-m <msg>` creates an annotated tag storing tagger and UTC timestamp. `--force` replaces an existing tag. `--delete <name>...` removes tags. |
| `checkout` | `--tag`, `--create` | Switches to a branch, tag, or commit OID/prefix. Checking out a tag or OID detaches `HEAD` at that commit. `--create` creates a new branch at the current commit and switches to it. Refuses when the index is non-empty or the worktree does not match `HEAD`. |
| `merge` | `--tag` | Merges `--tag` into the current branch. A fast-forward moves the branch pointer and prints `fast-forward`. Other merges stage the result and print `merge staged; commit to finish`, or write conflict markers and print `conflicts:`. |
| `checkout_commit` | `--oid` | Writes that commit's tree into the worktree. Accepts `HEAD`, branch, tag, or 8+ char OID prefix. Does not move the branch. Destructive. |
| `roll_back_file` | `--fileandpath`, `--oid` | Writes one historical OID of a tracked file. Destructive. |
| `show_oid_history` | `--fileandpath` | Prints the OID list stored for that path. |
| `set_remote` | `--remotename`, `--remoteorigin` | Saves a remote name mapped to a local `.Forrest` directory path or `http(s)://` repository URL. |
| `list_remotes` | | Prints the remote table. |
| `remove_remote` | `--remotename`, args | Removes a configured remote and its cached remote-tracking refs. |
| `rename_remote` | `--oldname`, `--newname`, args | Renames a configured remote and migrates its cached remote-tracking refs. |
| `set_remote_url` | `--remotename`, `--remoteorigin`, args | Updates the local path or `http(s)://` URL of an existing remote. |
| `clone_repo` | `--remoterepotag`, `--token` | Clones from a configured remote, local `.Forrest` path, or `http(s)://` URL (initializing `.Forrest/` if run in an empty directory), then materializes the tree. Destructive. |
| `clone_file_full` | `--remoterepotag`, `--fileandpath`, `--token` | Clones the remote repository (local or HTTP) and writes one specified file to the worktree. Records remote `parent`. Destructive. |
| `clone_file_multi` | `--remoterepotag`, `--filesandpaths`, `--token` | Clones the remote repository (local or HTTP) and writes a comma-separated list of files to the worktree. Records remote `parent`. Destructive. |
| `clone_file_sparse` | `--remoterepotag`, `--fileandpath`, `--token` | Sparsely clones only the specified file(s) (single path or comma-separated list) and their OID histories without downloading unrelated blobs or commit history. Works over both local paths and `http(s)://` URLs. |
| `fetch` | `--remote`, `--branch`, `--token`, args | Downloads missing commits, blobs, and refs from a remote (`origin` by default) into `.Forrest/serialized/remote_refs.json` (`<remote>/<branch>`) and merges remote tags without modifying the worktree. |
| `pull` | `--remote`, `--branch`, `--token`, args | Fetches from a remote and fast-forwards or performs a 3-way merge into the current branch. Clean 3-way merges auto-commit; conflicts write markers, set `MERGE_HEAD`/`MERGE_CONFLICTS`, and exit 1. |
| `push` | `--remote`, `--branch`, `--force` (`-f`), `--tags`, `--token`, args | Runs `pre-push`, then uploads missing commits and compressed blobs (and optional `--tags`) to the remote using `FORREST_TOKEN`, `--token`, or `auth.token` config. Rejects non-fast-forward updates unless `--force` is permitted. |
| `serve` | `--listenAddr`, `--port` | Web binary only (`-d:forrestWeb`). Starts the multi-repository `mummy` HTTP server described in `docs/deploy.md` and `docs/api.md`. Optional flags override `FORREST_LISTEN_ADDR` and `FORREST_LISTEN_PORT`. |

## Symlinks (`120000`)

File, directory, and dangling symlinks are tracked as first-class mode `120000` entries (regular files use `100644`). Forrest hashes and stores the raw symlink target text (`readlink` on POSIX, `FSCTL_GET_REPARSE_POINT` normalized to `/` on Windows) as the blob payload without dereferencing targets or descending into symlinked directories. `COMMIT.modes` stores non-`100644` modes sparsely so regular-file commits stay compact and legacy commits without `modes` load as `100644`. Materializing worktrees (`checkout`, `checkout_commit`, `read_tree`, `restore`, `reset --hard`, `clone_*`, `pull`) refuses to write beneath any intermediate symlink inside the worktree, and `clean -fd` unlinks directory symlinks without touching target contents. On unprivileged Windows hosts where symlink creation is denied, `120000` entries fall back to writing the target text as a plain file while preserving mode `120000` in repository metadata.

## `.clearing`

A `.clearing` file in the worktree root uses gitignore rules: comments, globs, `dir/`, `**`, and `!` to un-ignore. `add`, `status`, and `write_tree` skip untracked paths that match. Tracked files stay tracked. `.git` and `.Forrest` are always skipped. `read_tree` and `checkout_commit` leave ignored files on disk.

## Repository layout

| path | contents |
| --- | --- |
| `.Forrest/FORMAT` | v2 format marker. Magic `FRFM` plus a little-endian uint32 schema revision (`5`). Checked before LMDB is opened |
| `.Forrest/storage/data.mdb` | LMDB environment. Named databases: `meta`, `trees`, `commits`, `histories`, `headtree`, `objects`. Tree, commit, and blob keys are raw 32-byte OIDs. Values are `FRZ1` plus zlib when `storage.compress` is true, otherwise the logical bytes (`FRT1` for trees, commit JSON, or file bytes). The map starts at 8 MiB and grows geometrically with no fixed ceiling. `meta` key `schema` repeats the revision. `meta` key `headroot` is the raw 32-byte tree OID of the published HEAD cache |
| `.Forrest/storage/lock.mdb` | LMDB reader/writer lock. Created when the environment is opened. Local clone snapshots the environment with `mdb_env_copy` and never copies this file |
| `.Forrest/storage/resize.lock` | Cross-process lock held while this process grows the map or snapshots the environment |
| `objects` database | File contents for mode `100644`, or the raw symlink target for mode `120000`. The value is the encoded blob (`FRZ1` plus zlib when `storage.compress` is true). Missing keys are reported as missing; an LMDB I/O error is not treated as a missing blob |
| `trees` database | Merkle directory node. Logical bytes are `FRT1` binary sorted `D`/`F`/`L` entries. The OID is the salted hash of those bytes. Enables $O(\text{depth})$ commits, diffs, merges, and web directory views |
| `histories` database | Append-only per-file revisions. The descriptor key is the raw 32-byte SHA3-256 of `"path:" & path`; the value is the full path plus a little-endian count. Revision keys add a big-endian index (`0 .. count-1`); each value is a raw 32-byte OID plus a mode byte (`0` regular, `1` symlink). The first revision of a path stays lazy and is read from the HEAD tree. Deletes, later edits, moves, and sparse clones append rows. `Forrest.json` is not a history source |
| `commits` database | Commit JSON: `commitMessage`, `authorName`, `authorEmail`, `timestamp` (RFC 3339 UTC), `treeOid` (v2 root Merkle tree OID), `changedCount`, `commitContent` (empty in v2; populated in legacy v1 commits), `changes` (inline map for `<= 1024` changed files, omitted on larger commits in favor of Merkle tree diff), `modes` (sparse `"120000"` map in v1; stored in tree entries in v2), `parents`. The OID is the salted hash of that JSON |
| `.Forrest/branches/branches.json` | branch name to commit OID. The initial branch comes from `core.defaultBranch` and starts empty |
| `.Forrest/tags/tags.json` | tag name to `TagObj` (`oid`, `annotated`, `message`, `tagger`, `timestamp`) |
| `.Forrest/stashes/stashes.json` | stack of `StashObj` entries (`stash@{0}` is newest) capturing index, modified/deleted worktree blobs, and optional untracked files |
| `.Forrest/reflog.json` | chronological `seq[ReflogEntry]` (`oldOid`, `newOid`, `refName`, `action`, `timestamp`), capped at 1000 entries |
| `.Forrest/REBASE_STATE.json` | in-progress rebase (`ontoOid`, `upstreamOid`, `origOid`, `branch`, `todo`, `current`). Removed when the replay finishes or `rebase --abort` runs |
| `.Forrest/COMMIT_EDITMSG` | commit message file passed to the `commit-msg` hook. A successful hook may rewrite it |
| `.Forrest/hooks/pre-commit` | executable run before a commit object is written. A non-zero exit aborts the commit |
| `.Forrest/hooks/commit-msg` | executable; argv is the message file path. A non-zero exit aborts the commit |
| `.Forrest/hooks/pre-push` | executable run by `push` with `<remote> <url>` argv and `<localRef> <localOid> <remoteRef> <remoteOid>` on stdin. Non-zero exit aborts the push |
| `.Forrest/hooks/post-receive` | executable run on the destination/server repository after a push updates a branch, receiving `<oldOid> <newOid> refs/heads/<branch>` on stdin |
| `.Forrest/HEAD` | current branch name, or a 64-character commit OID when `HEAD` is detached |
| `.Forrest/config.json` | local config. Overrides the global file per key |
| `.Forrest/serialized/Forrest.json` | `write_tree` / `read_tree` snapshot of path to file OID. Keys are `./relative/path` with `/`. Not read as per-file history |
| `.Forrest/serialized/index.bin` | delta-only staged `IndexEntry` rows in compact `FRIX` v1 binary format (written atomically; `add` stores only differences from `HEAD` and unstages paths reverted back to `HEAD`, while retaining full staging on unborn branches, missing-blob self-healing in the `objects` database, and active `MERGE_CONFLICTS` entries; transparently reads legacy `index.json` when `index.bin` is absent) |
| `.Forrest/serialized/statcache.bin` | persistent worktree `lstat` cache in `FRSC` v1 binary format (raw 32-byte `oid`, `mode`, `size`, `mtime`, `ino`, `dev`) with a racy-mtime guard so clean `status`, `diff`, `checkout`, `stash`, `rm`, and `add` skip reading unchanged files |
| `headtree` database | Sorted HEAD cache. A path shorter than LMDB's key limit is the key; a longer path is stored in one ordered group under its leading key-sized prefix, with the full path kept in the value. Each value carries a mode byte (`0` regular, `1` symlink) and a raw 32-byte OID. Readers trust the rows only when `meta` `headroot` matches the requested tree OID in the same transaction. Commits and checkouts apply sorted deltas in one transaction. A missing, stale, or corrupt cache is rebuilt from the `trees` database. Bare repositories do not write this cache. `index.bin` and `statcache.bin` stay separate files |
| `.Forrest/serialized/deleted.json` | deleted tracked paths |
| `.Forrest/serialized/remotes.json` | remote name to local path or `http(s)://` URL |
| `.Forrest/serialized/remote_refs.json` | cached remote-tracking branch tips (`remote -> branch -> oid`) resolvable as `<remote>/<branch>` |
| `~/.forrestconfig.json` | global config. `FORREST_GLOBAL_CONFIG`, when set, is that file's path instead |

`add` refuses a path that resolves outside the worktree, and a path that contains a NUL, a `..` segment, or a `.git` or `.Forrest` segment. Those commands exit 1.

## Storage recovery

Forrest v2 repositories are created only by a fresh `init`. A v1 tree, a schema revision other than `5`, or a `FORMAT` file without `storage/data.mdb` (or the reverse) is refused with `unsupported repository format` or `incomplete repository format`. Those files are not modified.

The LMDB map starts at 8 MiB. When a write hits `MDB_MAP_FULL`, that transaction is aborted, local readers drain, and the map grows to the next page-aligned size that fits the pending batch (at least double the current map). The batch is then written again from the owned inputs. Ref files, hooks, and pack appends are not part of that replay. There is no pack file: blobs are inline `objects` rows, so one large blob grows the map by its stored size. If the map cannot grow, or the host returns a disk or address-space error, the command fails and the last committed batch stays as it was. An I/O error is reported as that error. It is not treated as a missing key. Branch files and the index are replaced by writing a temporary file and renaming it, so a failed rename leaves the previous ref in place.

A backup is `FORMAT` plus an `mdb_env_copy` snapshot of the environment. Copying a live `data.mdb` or `lock.mdb` is not a backup. Restoring means opening a directory that contains that `FORMAT` and the copied `data.mdb`. Two snapshots of the same commits can differ in map bytes. Compare commit OIDs and blob bytes, not the database file.

Commit publication stores trees, the commit object, and history rows before it moves the branch. A crash before that move leaves the old branch OID in place, and committing the same staged files again appends each path once. A crash after the branch moves leaves an OID that resolves to the stored commit. If `headroot` is still the previous tree, the next read rebuilds the HEAD cache from `trees`.

## Hooks

`.Forrest/hooks/` may contain `pre-commit`, `commit-msg`, `pre-push`, and `post-receive`. A missing hook, or a hook without the executable bit, is skipped. Each hook is started as a process with the hook path as the program and any extra values as argv. The command string is not passed through a shell. The worktree is the working directory. `FORREST_DIR` is the `.Forrest` directory and `FORREST_WORK_TREE` is the worktree.

`commit` (including `--amend`), `cherry_pick`, and `rebase` run `pre-commit` and then `commit-msg`. `commit-msg` receives the path to `.Forrest/COMMIT_EDITMSG`. A non-zero exit aborts before the commit object is written. `rebase` keeps `REBASE_STATE.json` so `--continue` can retry after the hook succeeds. `push` runs `pre-push` with `[remoteName, remoteUrl]` as argv and `refs/heads/<branch> <localOid> refs/heads/<branch> <remoteOid>\n` on stdin, aborting before upload on a non-zero exit. After updating a branch, both local remotes and `Forrest serve` bare repositories invoke `post-receive` with `<oldOid> <newOid> refs/heads/<branch>\n` on stdin.
