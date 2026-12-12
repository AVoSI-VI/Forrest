import std/[algorithm, sets, tables]

import data, base, commitbase, reflog
import ../lib/[repopath, serializeinteractions, statcache]
import ../TYPEDEFS/commitObj

proc fail(message: string) =
    echo message
    quit(QuitFailure)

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
    let root = worktree_root(repo)
    let commit = commitbase.get_commit(oid, repo)
    var cache = load_statcache(repo)
    var dirCache = initTable[string, bool]()
    for path, history in commit.commitContent.pairs:
        if history.len == 0:
            continue
        if cached_has_symlink_ancestor(root, path, dirCache):
            if cache.dirty:
                save_statcache(repo, cache)
            return "worktree does not match the current commit"
        let native = fs(repo, path)
        let res = resolve_worktree_oid(cache, path, native)
        if res.error.len > 0 or res.oid != history[^1] or res.mode != commit_mode_of(commit, path):
            if cache.dirty:
                save_statcache(repo, cache)
            return "worktree does not match the current commit"
    if cache.dirty:
        save_statcache(repo, cache)
    ""

proc deleted_for_snapshot*(repo: string, snapshot: Table[string, seq[string]]): seq[string] =
    result = @[]
    let objectMap = return_forrest_as_table(repo)
    for path in objectMap.keys():
        if path notin snapshot:
            result.add(path)

proc switch_to_commit*(oid, previousOid: string, repoDir: string = "") =
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    let root = worktree_root(repo)
    var previous = initTable[string, seq[string]]()
    if previousOid.len > 0:
        previous = commitbase.get_commit(previousOid, repo).commitContent
    let targetCommit = commitbase.get_commit(oid, repo)
    let target = targetCommit.commitContent
    var removing = initHashSet[string]()
    var removeList: seq[string] = @[]
    for path in previous.keys():
        if path notin target:
            removing.incl(path)
            removeList.add(path)
    var targetKeys: seq[string] = @[]
    var keepKeys = initHashSet[string](max(16, target.len))
    for path, history in target.pairs:
        if history.len > 0:
            targetKeys.add(path)
            keepKeys.incl(path)
    targetKeys.sort()
    let checkErr = base.validate_tree_materialization(root, targetKeys, targetCommit.modes, removing)
    if checkErr.len > 0:
        fail(checkErr)
    var cache = load_statcache(repo)
    removeList.sort(proc(a, b: string): int = cmp(b.len, a.len))
    for path in removeList:
        let native = fs(repo, path)
        if native.len > 0 and entry_exists(native):
            remove_worktree_entry(native)
            remove_empty_parents(root, native)
        remove_stat(cache, path)
    for path in targetKeys:
        let history = target[path]
        let mode = commit_mode_of(targetCommit, path)
        let err = base.write_worktree_entry(repo, path, data.get_object(history[^1], repo), mode)
        if err.len > 0:
            fail(err)
        record_stat(cache, path, fs(repo, path), history[^1], mode)
    prune_statcache(cache, keepKeys)
    save_statcache(repo, cache)
    serialize_and_write_deleted(deleted_for_snapshot(repo, target), repo)

proc list_branches*() =
    let repo = open_repo()
    let detached = is_detached_head(repo)
    let current = read_head(repo)
    if detached:
        echo "* (HEAD detached at " & current[0 .. 7] & ")"
    var names: seq[string] = @[]
    for name in return_branches_as_table(repo).keys():
        names.add(name)
    if (not detached) and current notin names:
        names.add(current)
    names.sort()
    for name in names:
        if (not detached) and name == current:
            echo "* " & name
        else:
            echo "  " & name

proc delete_branch*(name: string, force: bool = false, repoDir: string = ""): string =
    let repo = resolve_repo_dir(repoDir)
    var branches = return_branches_as_table(repo)
    if not branches.hasKey(name):
        return "branch does not exist: " & name
    if (not is_detached_head(repo)) and read_head(repo) == name:
        return "cannot delete the current branch: " & name
    if not force:
        let targetOid = branches[name]
        let headOid = current_commit_oid(repo)
        if targetOid.len > 0 and not commitbase.is_ancestor(repo, targetOid, headOid):
            return "branch is not fully merged: " & name & " (use --forceDelete to delete anyway)"
    branches.del(name)
    serialize_and_write_branch(branches, repo)
    ""

proc rename_branch*(oldName, newName: string, repoDir: string = ""): string =
    let repo = resolve_repo_dir(repoDir)
    if not is_valid_ref_name(newName):
        return "invalid branch name: " & newName
    var branches = return_branches_as_table(repo)
    if not branches.hasKey(oldName):
        return "branch does not exist: " & oldName
    if branches.hasKey(newName):
        return "branch already exists: " & newName
    let oid = branches[oldName]
    branches.del(oldName)
    branches[newName] = oid
    serialize_and_write_branch(branches, repo)
    if (not is_detached_head(repo)) and read_head(repo) == oldName:
        write_head(newName, repo)
    ""

proc run_branch*(args: seq[string], delete: bool = false, forceDelete: bool = false, move: bool = false) =
    var modes = 0
    if delete: inc modes
    if forceDelete: inc modes
    if move: inc modes
    if modes > 1:
        fail("choose one of --delete, --forceDelete, or --move")
    let repo = open_repo()
    if delete or forceDelete:
        if args.len == 0:
            fail("requires a branch name")
        for name in args:
            let err = delete_branch(name, force = forceDelete, repoDir = repo)
            if err.len > 0:
                fail(err)
            echo "deleted branch " & name
        return
    if move:
        var oldName, newName: string
        if args.len == 1:
            if is_detached_head(repo):
                fail("cannot rename detached HEAD")
            oldName = read_head(repo)
            newName = args[0]
        elif args.len == 2:
            oldName = args[0]
            newName = args[1]
        else:
            fail("--move requires [old-branch] <new-branch>")
        let err = rename_branch(oldName, newName, repo)
        if err.len > 0:
            fail(err)
        echo "renamed branch " & oldName & " to " & newName
        return
    if args.len == 0:
        list_branches()
        return
    if args.len == 1:
        let name = args[0]
        if not is_valid_ref_name(name):
            fail("invalid branch name: " & name)
        var branches = return_branches_as_table(repo)
        if branches.hasKey(name):
            fail("branch already exists: " & name)
        branches[name] = current_commit_oid(repo)
        serialize_and_write_branch(branches, repo)
        echo "created branch " & name
        return
    fail("too many arguments")

proc checkout_branch*(tag: string, create: bool = false) =
    let repo = open_repo()
    var branches = return_branches_as_table(repo)
    if (not create) and (not is_detached_head(repo)) and branches.hasKey(tag) and read_head(repo) == tag:
        echo "already on " & tag
        return
    let blocked = worktree_block(repo)
    if blocked.len > 0:
        fail(blocked)
    if create:
        if not is_valid_ref_name(tag):
            fail("invalid branch name: " & tag)
        if branches.hasKey(tag):
            fail("branch already exists: " & tag)
        let prevLabel = current_ref_label(repo)
        let prevOid = current_commit_oid(repo)
        branches[tag] = prevOid
        serialize_and_write_branch(branches, repo)
        write_head(tag, repo)
        record_reflog(prevOid, prevOid, tag, "checkout: moving from " & prevLabel & " to " & tag, repo)
        echo "switched to new branch " & tag
        return
    if branches.hasKey(tag):
        let prevLabel = current_ref_label(repo)
        let previous = current_commit_oid(repo)
        let target = branches[tag]
        if target.len == 0:
            write_head(tag, repo)
            record_reflog(previous, target, tag, "checkout: moving from " & prevLabel & " to " & tag, repo)
            echo "switched to " & tag
            return
        switch_to_commit(target, previous, repo)
        write_head(tag, repo)
        record_reflog(previous, target, tag, "checkout: moving from " & prevLabel & " to " & tag, repo)
        echo "switched to " & tag
        return
    let loaded = commitbase.load_ref(tag, repo)
    if loaded.error.len > 0:
        fail(loaded.error)
    let prevLabel = current_ref_label(repo)
    let previous = current_commit_oid(repo)
    switch_to_commit(loaded.oid, previous, repo)
    write_head(loaded.oid, repo)
    record_reflog(previous, loaded.oid, "HEAD", "checkout: moving from " & prevLabel & " to " & tag, repo)
    echo "HEAD is now at " & loaded.oid[0 .. 7] & " (" & tag & ")"
