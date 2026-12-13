import std/[algorithm, os, strutils, tables]

import ../lib/[historystore, lmdbtxn, repopath, serializeinteractions, statcache, treestore]
import ../TYPEDEFS/[commitObj, indexObj]
import ./[base, commitbase, data, remote, sync]

proc local_source_error(target: string): string =
    if target.len == 0 or is_http_remote(target) or not dirExists(target):
        return ""
    repo_support_error(target)

proc copy_local_repo(target, repo: string) =
    let err = snapshot_repo(target, repo)
    if err.len > 0:
        echo err
        quit(QuitFailure)

proc resolve_clone_target(remoteRepoTag: string): tuple[repo, alias, target, error: string] =
    var repo = find_repo_dir()
    if repo.len > 0:
        let remotes = remote.list_remotes(repo)
        if remotes.hasKey(remoteRepoTag):
            let target = remotes[remoteRepoTag]
            let err = local_source_error(target)
            if err.len > 0:
                return ("", "", "", err)
            return (repo, remoteRepoTag, target, "")
        if is_http_remote(remoteRepoTag) or dirExists(remoteRepoTag):
            let err = local_source_error(remoteRepoTag)
            if err.len > 0:
                return ("", "", "", err)
            return (repo, "origin", remoteRepoTag, "")
        return ("", "", "", "remote does not exist: " & remoteRepoTag)
    if is_http_remote(remoteRepoTag) or dirExists(remoteRepoTag):
        let err = local_source_error(remoteRepoTag)
        if err.len > 0:
            return ("", "", "", err)
        try:
            data.initialize_repo()
        except CatchableError as e:
            return ("", "", "", e.msg)
        repo = find_repo_dir()
        return (repo, "origin", remoteRepoTag, "")
    ("", "", "", "not a Forrest repository")

proc finalize_http_clone(repo, alias, target, token: string): string =
    remote.set_remote(alias, target, repo)
    let fetched = sync_fetch(repo, alias, "", token)
    if fetched.error.len > 0:
        return fetched.error
    let headName = if fetched.refs.head.len > 0: fetched.refs.head else: "main"
    write_head(headName, repo)
    serialize_and_write_branch(fetched.refs.branches, repo)
    serialize_and_write_deleted(@[], repo)
    serialize_and_write_index(initTable[string, IndexEntry](), repo)
    ""

proc clone_repo*(remoteRepoTag: string, token: string = "") =
    let resolved = resolve_clone_target(remoteRepoTag)
    if resolved.error.len > 0:
        echo resolved.error
        quit(QuitFailure)
    if is_http_remote(resolved.target):
        let err = finalize_http_clone(resolved.repo, resolved.alias, resolved.target, token)
        if err.len > 0:
            echo err
            quit(QuitFailure)
        base.read_tree(resolved.repo)
        return
    copy_local_repo(resolved.target, resolved.repo)
    base.read_tree(resolved.repo)

proc clone_file_full*(remoteRepoTag: string, fileAndPath: string, token: string = "") =
    ## Clones a remote repo (local path or HTTP URL) and writes one specified file.
    let resolved = resolve_clone_target(remoteRepoTag)
    if resolved.error.len > 0:
        echo resolved.error
        quit(QuitFailure)
    if is_http_remote(resolved.target):
        let err = finalize_http_clone(resolved.repo, resolved.alias, resolved.target, token)
        if err.len > 0:
            echo err
            quit(QuitFailure)
        base.write_clone_file(fileAndPath, resolved.repo)
        remote.set_remote("parent", resolved.target, resolved.repo)
        return
    copy_local_repo(resolved.target, resolved.repo)
    base.write_clone_file(fileAndPath, resolved.repo)
    remote.set_remote("parent", resolved.target, resolved.repo)

proc clone_file_multi*(remoteRepoTag: string, filesAndPaths: string, token: string = "") =
    ## Clones a remote repo (local path or HTTP URL) and writes a comma-separated list of files.
    let resolved = resolve_clone_target(remoteRepoTag)
    if resolved.error.len > 0:
        echo resolved.error
        quit(QuitFailure)
    if is_http_remote(resolved.target):
        let err = finalize_http_clone(resolved.repo, resolved.alias, resolved.target, token)
        if err.len > 0:
            echo err
            quit(QuitFailure)
        for p in filesAndPaths.split(","):
            if p.strip().len > 0:
                base.write_clone_file(p.strip(), resolved.repo)
        remote.set_remote("parent", resolved.target, resolved.repo)
        return
    copy_local_repo(resolved.target, resolved.repo)
    for fileAndPath in filesAndPaths.split(","):
        if fileAndPath.strip().len > 0:
            base.write_clone_file(fileAndPath.strip(), resolved.repo)
    remote.set_remote("parent", resolved.target, resolved.repo)

proc clone_local_sparse(repo, alias, target: string, rawPaths: seq[string]): string =
    let srcRepo = resolve_local_remote_dir(target)
    if srcRepo.len == 0:
        return "local remote not found: " & target
    let support = repo_support_error(srcRepo)
    if support.len > 0:
        return support
    let headOid = current_commit_oid(srcRepo)
    var hasHead = false
    var headCommit = COMMIT()
    if headOid.len > 0 and data.has_commit(headOid, srcRepo):
        headCommit = get_commit(headOid, srcRepo)
        hasHead = true

    var sparseMap = initTable[string, seq[string]]()
    var sparseModes = initTable[string, string]()
    for raw in rawPaths:
        let trimmed = raw.strip()
        if trimmed.len == 0:
            continue
        let classed = normalize_bare_repo_path(trimmed)
        if classed.kind != pathOk or classed.key == ".":
            return "path is invalid: " & trimmed
        var oids: seq[string] = @[]
        var mode = modeRegular
        if hasHead:
            let found = lookup_commit_entry(srcRepo, headCommit, classed.key)
            if found.found:
                oids = get_path_history_at_commit(srcRepo, headCommit, classed.key, found.oid)
                mode = found.mode
        if oids.len == 0:
            oids = get_path_history(srcRepo, classed.key)
        if oids.len == 0:
            return "file not found in remote: " & trimmed
        sparseMap[classed.key] = oids
        if is_symlink_mode(mode):
            sparseModes[classed.key] = modeSymlink

    if sparseMap.len == 0:
        return "clone_file_sparse requires at least one file path"

    for _, oids in sparseMap.pairs:
        for oid in oids:
            if not data.has_object(oid, repo):
                data.write_object_raw(oid, data.get_object(oid, srcRepo), repo)

    write_head(read_head(srcRepo), repo)
    for pathKey, oids in sparseMap.pairs:
        write_history_shard(repo, pathKey, oids, @[mode_of(sparseModes, pathKey)])
    serialize_and_write_deleted(@[], repo)
    serialize_and_write_index(initTable[string, IndexEntry](), repo)
    remote.set_remote(alias, target, repo)
    remote.set_remote("parent", target, repo)

    var sparseKeys: seq[string] = @[]
    for pathKey in sparseMap.keys():
        sparseKeys.add(pathKey)
    sparseKeys.sort()
    let root = worktree_root(repo)
    let checkErr = base.validate_tree_materialization(root, sparseKeys, sparseModes)
    if checkErr.len > 0:
        return checkErr
    var cache = init_statcache()
    for pathKey in sparseKeys:
        let oid = sparseMap[pathKey][^1]
        let mode = mode_of(sparseModes, pathKey)
        let err = base.write_worktree_entry(repo, pathKey, data.get_object(oid, repo), mode)
        if err.len > 0:
            return err
        record_stat(cache, pathKey, worktree_file(root, pathKey), oid, mode)
    save_statcache(repo, cache)
    ""

proc clone_file_sparse*(remoteRepoTag: string, fileAndPath: string, token: string = "") =
    ## Sparsely clones only the specified file(s) (comma-separated) and their OID histories
    ## without downloading unrelated repository objects or commit history.
    let resolved = resolve_clone_target(remoteRepoTag)
    if resolved.error.len > 0:
        echo resolved.error
        quit(QuitFailure)
    let rawPaths = fileAndPath.split(",")
    let err = if is_http_remote(resolved.target):
        clone_http_sparse(resolved.repo, resolved.alias, resolved.target, rawPaths, token)
    else:
        clone_local_sparse(resolved.repo, resolved.alias, resolved.target, rawPaths)
    if err.len > 0:
        echo err
        quit(QuitFailure)
