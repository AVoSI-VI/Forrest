import std/[algorithm, os, strutils, tables]

import ../lib/[repopath, serializeinteractions, statcache]
import ../TYPEDEFS/[commitObj, indexObj]
import ./[base, commitbase, data, remote, sync]

proc resolve_clone_target(remoteRepoTag: string): tuple[repo, alias, target, error: string] =
    var repo = find_repo_dir()
    if repo.len > 0:
        let remotes = remote.list_remotes(repo)
        if remotes.hasKey(remoteRepoTag):
            return (repo, remoteRepoTag, remotes[remoteRepoTag], "")
        if is_http_remote(remoteRepoTag) or dirExists(remoteRepoTag):
            return (repo, "origin", remoteRepoTag, "")
        return ("", "", "", "remote does not exist: " & remoteRepoTag)
    if is_http_remote(remoteRepoTag) or dirExists(remoteRepoTag):
        data.initialize_repo()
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
    let headOid = fetched.refs.branches.getOrDefault(headName, fetched.refs.head_oid)
    if headOid.len > 0 and data.has_commit(headOid, repo):
        let c = get_commit(headOid, repo)
        serialize_and_write_forrest(c.commitContent, repo)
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
    copyDir(resolved.target, resolved.repo)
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
    copyDir(resolved.target, resolved.repo)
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
    copyDir(resolved.target, resolved.repo)
    for fileAndPath in filesAndPaths.split(","):
        if fileAndPath.strip().len > 0:
            base.write_clone_file(fileAndPath.strip(), resolved.repo)
    remote.set_remote("parent", resolved.target, resolved.repo)

proc clone_local_sparse(repo, alias, target: string, rawPaths: seq[string]): string =
    let srcRepo = resolve_local_remote_dir(target)
    if srcRepo.len == 0:
        return "local remote not found: " & target
    var sourceMap = initTable[string, seq[string]]()
    var sourceModes = initTable[string, string]()
    let headOid = current_commit_oid(srcRepo)
    if headOid.len > 0 and data.has_commit(headOid, srcRepo):
        let headCommit = get_commit(headOid, srcRepo)
        sourceMap = headCommit.commitContent
        sourceModes = headCommit.modes
    else:
        sourceMap = return_forrest_as_table(srcRepo)

    var sparseMap = initTable[string, seq[string]]()
    var sparseModes = initTable[string, string]()
    for raw in rawPaths:
        let trimmed = raw.strip()
        if trimmed.len == 0:
            continue
        let classed = normalize_bare_repo_path(trimmed)
        if classed.kind != pathOk or classed.key == ".":
            return "path is invalid: " & trimmed
        if not sourceMap.hasKey(classed.key) or sourceMap[classed.key].len == 0:
            return "file not found in remote: " & trimmed
        sparseMap[classed.key] = sourceMap[classed.key]
        if is_symlink_mode(mode_of(sourceModes, classed.key)):
            sparseModes[classed.key] = modeSymlink

    if sparseMap.len == 0:
        return "clone_file_sparse requires at least one file path"

    for _, oids in sparseMap.pairs:
        for oid in oids:
            if not data.has_object(oid, repo):
                data.write_object_raw(oid, data.get_object(oid, srcRepo), repo)

    write_head(read_head(srcRepo), repo)
    serialize_and_write_forrest(sparseMap, repo)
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
