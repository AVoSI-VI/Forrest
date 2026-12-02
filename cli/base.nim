import std/[algorithm, os, tables]

import data
import ../lib/[clearing, repopath, serializeinteractions]

proc require_repo(): string =
    result = find_repo_dir()
    if result.len == 0:
        echo "not a Forrest repository"

proc fs(repo, key: string): string =
    worktree_file(worktree_root(repo), key)

proc write_worktree_file*(repoDir, key, contents: string) =
    let native = fs(repoDir, key)
    if native.len == 0:
        echo "path is invalid: " & key
        return
    let parent = parentDir(native)
    if parent.len > 0:
        createDir(parent)
    writeFile(native, contents)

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
    if start.len == 0 or not dirExists(start):
        return
    let matcher = load_clearing(repo)
    for native in walk_worktree(start).files:
        let key = normalize_repo_path(native, root)
        if key.len == 0 or key == "." or is_ignored(matcher, key, false):
            continue
        let oid = data.hash_object(native, repo)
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
    result.objectMap = objectMap

proc empty_current_directory*(repoDir: string = "") =
    let repo = resolve_repo_dir(repoDir)
    let root = worktree_root(repo)
    let matcher = load_clearing(repo)
    let walked = walk_worktree(root)
    for native in walked.files:
        let key = normalize_repo_path(native, root)
        if key.len == 0 or key == "." or is_ignored(matcher, key, false):
            continue
        try:
            removeFile(native)
        except CatchableError as e:
            echo "unable to clear current directory"
            echo ""
            echo e.msg
    var dirs = walked.dirs
    dirs.sort(proc(a, b: string): int = cmp(b.len, a.len))
    for dir in dirs:
        let key = normalize_repo_path(dir, root)
        if key.len == 0 or key == "." or is_ignored(matcher, key, true):
            continue
        var stillHasEntries = false
        try:
            for kind, path in walkDir(dir):
                discard kind
                discard path
                stillHasEntries = true
                break
        except CatchableError:
            stillHasEntries = false
        if stillHasEntries:
            continue
        try:
            removeDir(dir)
        except CatchableError:
            discard

proc read_tree*(repoDir: string = "") =
    let repo = resolve_repo_dir(repoDir)
    let objectMap = return_forrest_as_table(repo)
    let deleted = return_deleted(repo)
    if objectMap.len == 0:
        return
    empty_current_directory(repo)
    for key in objectMap.keys():
        if key in deleted:
            continue
        if objectMap[key].len == 0:
            continue
        write_worktree_file(repo, key, data.get_object(objectMap[key][^1], repo))

proc write_clone_file*(fileAndPathToClone: string, repoDir: string = "") =
    let repo = resolve_repo_dir(repoDir)
    let objectMap = return_forrest_as_table(repo)
    let deleted = return_deleted(repo)
    var keys: seq[string] = @[]
    for key in objectMap.keys():
        keys.add(key)
    let key = resolve_repo_path(keys, fileAndPathToClone, worktree_root(repo))
    if key in deleted or not objectMap.hasKey(key) or objectMap[key].len == 0:
        return
    write_worktree_file(repo, key, data.get_object(objectMap[key][^1], repo))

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
        write_worktree_file(repo, key, data.get_object(objectMap[key][oidIndex], repo))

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
