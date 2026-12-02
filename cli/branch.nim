import std/[algorithm, os, tables]

import data, base, commitbase
import ../lib/[filehasher, repopath, serializeinteractions]

proc require_repo(): string =
    result = find_repo_dir()
    if result.len == 0:
        echo "not a Forrest repository"

proc fs(repo, key: string): string =
    worktree_file(worktree_root(repo), key)

proc worktree_block*(repoDir: string = ""): string =
    ## empty string when checkout or merge may change the worktree
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    if return_index_as_table(repo).len != 0:
        return "index is not empty"
    let oid = current_commit_oid(repo)
    if oid.len == 0:
        return ""
    let snapshot = commitbase.get_commit(oid, repo).commitContent
    for path, history in snapshot.pairs:
        if history.len == 0:
            continue
        let native = fs(repo, path)
        if native.len == 0 or not fileExists(native):
            return "worktree does not match the current commit"
        if hash_file_contents_for_OID(native) != history[^1]:
            return "worktree does not match the current commit"
    ""

proc deleted_for_snapshot(repo: string, snapshot: Table[string, seq[string]]): seq[string] =
    result = @[]
    let objectMap = return_forrest_as_table(repo)
    for path in objectMap.keys():
        if path notin snapshot:
            result.add(path)

proc switch_to_commit*(oid, previousOid: string, repoDir: string = "") =
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    var previous = initTable[string, seq[string]]()
    if previousOid.len > 0:
        previous = commitbase.get_commit(previousOid, repo).commitContent
    let target = commitbase.get_commit(oid, repo).commitContent
    for path, history in target.pairs:
        if history.len == 0:
            continue
        base.write_worktree_file(repo, path, data.get_object(history[^1], repo))
    for path in previous.keys():
        if path in target:
            continue
        let native = fs(repo, path)
        if native.len > 0 and fileExists(native):
            removeFile(native)
    serialize_and_write_deleted(deleted_for_snapshot(repo, target), repo)

proc list_branches*() =
    let repo = require_repo()
    if repo.len == 0:
        quit(QuitFailure)
    let current = read_head(repo)
    var names: seq[string] = @[]
    for name in return_branches_as_table(repo).keys():
        names.add(name)
    if current notin names:
        names.add(current)
    names.sort()
    for name in names:
        if name == current:
            echo "* " & name
        else:
            echo "  " & name

proc checkout_branch*(tag: string, create: bool = false) =
    let repo = require_repo()
    if repo.len == 0:
        quit(QuitFailure)
    var branches = return_branches_as_table(repo)
    if (not create) and branches.hasKey(tag) and read_head(repo) == tag:
        echo "already on " & tag
        return
    let blocked = worktree_block(repo)
    if blocked.len > 0:
        echo blocked
        return
    if create:
        if branches.hasKey(tag):
            echo "branch already exists: " & tag
            return
        branches[tag] = current_commit_oid(repo)
        serialize_and_write_branch(branches, repo)
        write_head(tag, repo)
        echo "switched to new branch " & tag
        return
    if not branches.hasKey(tag):
        echo "branch does not exist: " & tag
        return
    let previous = current_commit_oid(repo)
    let target = branches[tag]
    write_head(tag, repo)
    if target.len == 0:
        echo "switched to " & tag
        return
    switch_to_commit(target, previous, repo)
    echo "switched to " & tag
