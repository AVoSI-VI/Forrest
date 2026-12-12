import std/[algorithm, os, sets, strutils, tables]

import data, stage_parallel
import ../lib/[clearing, filehasher, repopath, serializeinteractions, statcache]
import ../TYPEDEFS/[commitObj, indexObj]

proc require_repo(): string =
    result = find_repo_dir()
    if result.len == 0:
        echo "not a Forrest repository"

proc fs(repo, key: string): string =
    worktree_file(worktree_root(repo), key)

proc head_modes(repo: string): Table[string, string] =
    result = initTable[string, string]()
    let headOid = current_commit_oid(repo)
    if headOid.len > 0 and data.has_commit(headOid, repo):
        try:
            return data.load_commit_obj(headOid, repo).modes
        except CatchableError:
            discard

proc validate_tree_materialization*(root: string, keys: seq[string],
        modes: Table[string, string],
        removingKeys: HashSet[string] = initHashSet[string]()): string =
    ## Rejects invalid paths, conflicting file/symlink ancestors within `keys`,
    ## and pre-existing intermediate symlinks on disk not scheduled for removal.
    var keySet = initHashSet[string]()
    var normKeys: seq[string] = @[]
    for raw in keys:
        let classed = normalize_bare_repo_path(raw)
        if classed.kind != pathOk or classed.key == ".":
            return "path is invalid: " & raw
        keySet.incl(classed.key)
        normKeys.add(classed.key)
    for key in normKeys:
        let rel = if key.startsWith("./"): key[2 .. ^1] else: key
        let parts = rel.split('/')
        if parts.len <= 1:
            continue
        var prefix = ""
        for i in 0 ..< parts.len - 1:
            prefix = if prefix.len == 0: parts[i] else: prefix & "/" & parts[i]
            let ancKey = "./" & prefix
            if ancKey in keySet:
                if is_symlink_mode(mode_of(modes, ancKey)):
                    return "refusing to write through symlink ancestor: " & key
                return "path conflicts with file ancestor: " & key
            if ancKey notin removingKeys:
                let ancNative = worktree_file(root, ancKey)
                if ancNative.len > 0 and symlinkExists(ancNative):
                    return "refusing to write through symlink ancestor: " & key
    ""

proc write_worktree_entry*(repoDir, key, contents: string,
        mode: string = modeRegular): string =
    ## Materializes a regular file (100644) or symlink (120000) into the worktree,
    ## enforcing non-symlink ancestor confinement and Windows unprivileged fallback.
    let classed = normalize_bare_repo_path(key)
    if classed.kind != pathOk or classed.key == ".":
        return "path is invalid: " & key
    let root = worktree_root(repoDir)
    let rel = classed.key[2 .. ^1]
    let parts = rel.split('/')
    var cur = root
    for i in 0 ..< parts.len - 1:
        cur = cur / parts[i]
        if symlinkExists(cur):
            return "refusing to write through symlink ancestor: " & key
        if fileExists(cur):
            return "path component is not a directory: " & key
        if not dirExists(cur):
            try:
                createDir(cur)
            except CatchableError as e:
                return "cannot create directory for " & key & ": " & e.msg
    let native = cur / parts[^1]
    let normMode = normalize_mode(mode)
    if symlinkExists(native):
        try:
            remove_worktree_entry(native)
        except CatchableError as e:
            return "cannot replace symlink " & key & ": " & e.msg
    elif dirExists(native):
        var hasEntry = false
        try:
            for k, p in walkDir(native):
                discard k
                discard p
                hasEntry = true
                break
        except CatchableError:
            hasEntry = true
        if hasEntry:
            return "cannot replace non-empty directory: " & key
        try:
            removeDir(native)
        except CatchableError as e:
            return "cannot replace directory " & key & ": " & e.msg
    elif fileExists(native) and is_symlink_mode(normMode):
        try:
            removeFile(native)
        except CatchableError as e:
            return "cannot replace file " & key & ": " & e.msg
    if is_symlink_mode(normMode):
        if contents.len == 0 or '\0' in contents:
            return "invalid symlink target: " & key
        try:
            create_symlink_entry(contents, native)
        except CatchableError as e:
            when defined(windows):
                try:
                    writeFile(native, contents)
                except CatchableError as wErr:
                    return "cannot write symlink fallback " & key & ": " & wErr.msg
            else:
                return "cannot create symlink " & key & ": " & e.msg
    else:
        try:
            writeFile(native, contents)
        except CatchableError as e:
            return "cannot write file " & key & ": " & e.msg
    ""

proc write_worktree_file*(repoDir, key, contents: string,
        mode: string = modeRegular) =
    let err = write_worktree_entry(repoDir, key, contents, mode)
    if err.len > 0:
        echo err

proc write_tree*(directory: string = "."): tuple[objectMap: Table[string, seq[string]], changes: Table[string, seq[string]]] =
    let repo = require_repo()
    if repo.len == 0:
        return
    let root = worktree_root(repo)
    let classed = classify_repo_path(directory, root)
    if classed.kind != pathOk:
        echo "path is outside the repository: " & directory
        return
    let start = fs(repo, classed.key)
    var objectMap = return_forrest_as_table(repo)
    result.changes = initTable[string, seq[string]]()
    result.objectMap = objectMap
    if start.len == 0 or not is_real_dir(start):
        return
    let deleted = toHashSet(return_deleted(repo))
    let index = return_index_as_table(repo)
    var trackedKeys = initHashSet[string](max(16, objectMap.len + index.len))
    for key in objectMap.keys():
        if key in deleted:
            continue
        if index.hasKey(key) and index[key].action == actionDelete:
            continue
        trackedKeys.incl(key)
    for key, entry in index.pairs:
        if entry.action == actionAdd:
            trackedKeys.incl(key)
    let matcher = load_clearing_from(repo, trackedKeys)
    let walked = walk_worktree_entries(root, classed.key,
        proc(d: string): bool = should_prune_dir(matcher, d))
    for err in walked.errors:
        echo err
    var cache = load_statcache(repo)
    var batch = init_object_write_batch(repo)
    var pending = newSeqOfCap[WalkEntry](walked.entries.len)
    for item in walked.entries:
        let key = item.key
        if key.len == 0 or key == "." or is_ignored(matcher, key, false):
            continue
        pending.add(item)
    let tasks = hash_worktree_batch(pending, cache, batch)
    for t in tasks:
        if t.error.len > 0:
            echo t.error
            continue
        let key = t.key
        let oid = t.oid
        if not objectMap.hasKey(key):
            objectMap[key] = @[oid]
            result.changes[key] = @[oid]
        elif oid in objectMap[key]:
            continue
        else:
            objectMap[key].add(oid)
            if not result.changes.hasKey(key):
                result.changes[key] = @[]
            result.changes[key].add(oid)
    serialize_and_write_forrest(objectMap, repo)
    if cache.dirty:
        save_statcache(repo, cache)
    result.objectMap = objectMap

proc empty_current_directory*(repoDir: string = "") =
    let repo = resolve_repo_dir(repoDir)
    let root = worktree_root(repo)
    let matcher = load_clearing(repo)
    let walked = walk_worktree_entries(root)
    for item in walked.entries:
        if item.key.len == 0 or item.key == "." or is_ignored(matcher, item.key, false):
            continue
        try:
            remove_worktree_entry(item.native)
        except CatchableError as e:
            echo "unable to clear current directory"
            echo ""
            echo e.msg
    var dirs = walked.dirs
    dirs.sort(proc(a, b: WalkDirEntry): int = cmp(b.native.len, a.native.len))
    for d in dirs:
        if d.key.len == 0 or d.key == "." or is_ignored(matcher, d.key, true):
            continue
        var stillHasEntries = false
        try:
            for kind, path in walkDir(d.native):
                discard kind
                discard path
                stillHasEntries = true
                break
        except CatchableError:
            stillHasEntries = false
        if stillHasEntries:
            continue
        try:
            removeDir(d.native)
        except CatchableError:
            discard

proc read_tree*(repoDir: string = "") =
    let repo = resolve_repo_dir(repoDir)
    let objectMap = return_forrest_as_table(repo)
    let deleted = toHashSet(return_deleted(repo))
    if objectMap.len == 0:
        return
    let modes = head_modes(repo)
    var keys: seq[string] = @[]
    for key, hist in objectMap.pairs:
        if key notin deleted and hist.len > 0:
            keys.add(key)
    keys.sort()
    let root = worktree_root(repo)
    let checkErr = validate_tree_materialization(root, keys, modes)
    if checkErr.len > 0:
        echo checkErr
        quit(QuitFailure)
    empty_current_directory(repo)
    var cache = init_statcache()
    for key in keys:
        let oid = objectMap[key][^1]
        let mode = mode_of(modes, key)
        let err = write_worktree_entry(repo, key, data.get_object(oid, repo), mode)
        if err.len > 0:
            echo err
            quit(QuitFailure)
        record_stat(cache, key, fs(repo, key), oid, mode)
    save_statcache(repo, cache)

proc write_clone_file*(fileAndPathToClone: string, repoDir: string = "",
        explicitMode: string = "") =
    let repo = resolve_repo_dir(repoDir)
    let objectMap = return_forrest_as_table(repo)
    let deleted = toHashSet(return_deleted(repo))
    var keys: seq[string] = @[]
    for key in objectMap.keys():
        keys.add(key)
    let key = resolve_repo_path(keys, fileAndPathToClone, worktree_root(repo))
    if key in deleted or not objectMap.hasKey(key) or objectMap[key].len == 0:
        return
    let oid = objectMap[key][^1]
    let mode = if explicitMode.len > 0: normalize_mode(explicitMode)
               else: mode_of(head_modes(repo), key)
    let err = write_worktree_entry(repo, key, data.get_object(oid, repo), mode)
    if err.len > 0:
        echo err
        quit(QuitFailure)
    var cache = load_statcache(repo)
    record_stat(cache, key, fs(repo, key), oid, mode)
    save_statcache(repo, cache)

proc roll_back_file*(fileAndPath: string, oid: string, repoDir: string = "") =
    let repo = resolve_repo_dir(repoDir)
    let objectMap = return_forrest_as_table(repo)
    var keys: seq[string] = @[]
    for key in objectMap.keys():
        keys.add(key)
    let key = resolve_repo_path(keys, fileAndPath, worktree_root(repo))
    if not objectMap.hasKey(key):
        return
    let oidIndex = find(objectMap[key], oid)
    if oidIndex != -1:
        let targetOid = objectMap[key][oidIndex]
        let mode = mode_of(head_modes(repo), key)
        let err = write_worktree_entry(repo, key, data.get_object(targetOid, repo), mode)
        if err.len > 0:
            echo err
            quit(QuitFailure)
        var cache = load_statcache(repo)
        record_stat(cache, key, fs(repo, key), targetOid, mode)
        save_statcache(repo, cache)

proc show_oid_history*(fileAndPath: string, repoDir: string = "") =
    let repo = resolve_repo_dir(repoDir)
    let objectMap = return_forrest_as_table(repo)
    var keys: seq[string] = @[]
    for key in objectMap.keys():
        keys.add(key)
    let key = resolve_repo_path(keys, fileAndPath, worktree_root(repo))
    if objectMap.hasKey(key):
        echo objectMap[key]
    else:
        echo "file and path does not exist in repo"
