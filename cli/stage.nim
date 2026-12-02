import std/[algorithm, os, tables, times]

import jsony

import data, configcmd
import ../lib/[clearing, filehasher, repopath, serializeinteractions]
import ../TYPEDEFS/[indexObj, commitObj]

proc require_repo(): string =
    result = find_repo_dir()
    if result.len == 0:
        echo "not a Forrest repository"

proc fs(repo, key: string): string =
    worktree_file(worktree_root(repo), key)

proc stage_add*(repo: string, index: var Table[string, IndexEntry], key: string) =
    let native = fs(repo, key)
    let oid = data.hash_object(native, repo)
    index[key] = IndexEntry(action: actionAdd, oid: oid)

proc stage_delete*(index: var Table[string, IndexEntry], key: string) =
    index[key] = IndexEntry(action: actionDelete, oid: "")

proc stage_missing_tracked(repo: string, index: var Table[string, IndexEntry], objectMap: Table[string, seq[string]], deleted: seq[string], dirKey: string) =
    for path in objectMap.keys():
        if path in deleted:
            continue
        if not path_is_under(dirKey, path):
            continue
        let native = fs(repo, path)
        if native.len > 0 and fileExists(native):
            continue
        stage_delete(index, path)

proc stage_directory(repo: string, matcher: ClearingMatcher, index: var Table[string, IndexEntry], objectMap: Table[string, seq[string]], deleted: seq[string], dirKey: string) =
    let root = worktree_root(repo)
    let start = fs(repo, dirKey)
    if start.len == 0 or not dirExists(start):
        return
    for native in walk_worktree(start).files:
        let key = normalize_repo_path(native, root)
        if key.len == 0 or key == "." or is_ignored(matcher, key, false):
            continue
        stage_add(repo, index, key)
    stage_missing_tracked(repo, index, objectMap, deleted, dirKey)

proc add_one(repo: string, matcher: ClearingMatcher, index: var Table[string, IndexEntry], objectMap: Table[string, seq[string]], deleted: seq[string], raw: string): bool =
    let root = worktree_root(repo)
    let classed = classify_repo_path(raw, root)
    if classed.kind == pathOutside:
        echo "path is outside the repository: " & raw
        return false
    if classed.kind == pathInvalid:
        echo "path is invalid: " & raw
        return false
    let key = classed.key
    let native = fs(repo, key)
    if key != "." and dirExists(native) and is_ignored(matcher, key, true):
        echo "path is ignored: " & key
        return true
    if fileExists(native) and is_ignored(matcher, key, false):
        echo "path is ignored: " & key
        return true
    if key == "." or dirExists(native):
        stage_directory(repo, matcher, index, objectMap, deleted, key)
        return true
    if fileExists(native):
        stage_add(repo, index, key)
        return true
    if objectMap.hasKey(key) and key notin deleted:
        stage_delete(index, key)
        return true
    let before = index.len
    stage_missing_tracked(repo, index, objectMap, deleted, key)
    if index.len == before:
        echo "path does not match a file: " & key
        return false
    true

proc add_paths*(paths: seq[string]) =
    ## stages files or directories for the next commit
    ##
    ## a missing tracked file is staged for deletion
    let repo = require_repo()
    if repo.len == 0:
        quit(QuitFailure)
    if paths.len == 0:
        echo "requires a path"
        quit(QuitFailure)
    var index = return_index_as_table(repo)
    let objectMap = return_forrest_as_table(repo)
    let deleted = return_deleted(repo)
    let matcher = load_clearing(repo)
    var failed = false
    for raw in paths:
        if not add_one(repo, matcher, index, objectMap, deleted, raw):
            failed = true
    serialize_and_write_index(index, repo)
    if failed:
        quit(QuitFailure)

proc unstage_paths*(paths: seq[string]) =
    ## removes paths from the index
    ##
    ## "." clears the index
    let repo = require_repo()
    if repo.len == 0:
        quit(QuitFailure)
    if paths.len == 0:
        echo "requires a path"
        quit(QuitFailure)
    var index = return_index_as_table(repo)
    let root = worktree_root(repo)
    var failed = false
    for raw in paths:
        let classed = classify_repo_path(raw, root)
        if classed.kind != pathOk:
            if classed.kind == pathOutside:
                echo "path is outside the repository: " & raw
            else:
                echo "path is invalid: " & raw
            failed = true
            continue
        let key = classed.key
        if key == ".":
            index.clear()
            serialize_and_write_index(index, repo)
            if failed:
                quit(QuitFailure)
            return
        if index.hasKey(key):
            index.del(key)
            continue
        var matched: seq[string] = @[]
        for stored in index.keys():
            if path_is_under(key, stored):
                matched.add(stored)
        if matched.len == 0:
            echo "path is not staged: " & key
            failed = true
            continue
        for stored in matched:
            index.del(stored)
    serialize_and_write_index(index, repo)
    if failed:
        quit(QuitFailure)

proc latest_oid(history: seq[string]): string =
    if history.len == 0:
        return ""
    history[^1]

proc echo_kind(kind: string, paths: seq[string]) =
    var ordered = paths
    ordered.sort()
    for path in ordered:
        echo "  " & kind & ": " & path

proc echo_plain(paths: seq[string]) =
    var ordered = paths
    ordered.sort()
    for path in ordered:
        echo "  " & path

proc show_status*() =
    ## shows staged, unstaged, and untracked paths
    let repo = require_repo()
    if repo.len == 0:
        quit(QuitFailure)
    let index = return_index_as_table(repo)
    let objectMap = return_forrest_as_table(repo)
    let deleted = return_deleted(repo)
    let matcher = load_clearing(repo)
    let root = worktree_root(repo)

    var stagedNew: seq[string] = @[]
    var stagedModified: seq[string] = @[]
    var stagedDeleted: seq[string] = @[]
    for path, entry in index.pairs:
        if entry.action == actionDelete:
            stagedDeleted.add(path)
        elif (not objectMap.hasKey(path)) or (path in deleted):
            stagedNew.add(path)
        elif latest_oid(objectMap[path]) != entry.oid:
            stagedModified.add(path)

    var unstagedModified: seq[string] = @[]
    var untracked: seq[string] = @[]
    for native in walk_worktree(root).files:
        let path = normalize_repo_path(native, root)
        if path.len == 0 or path == "." or is_ignored(matcher, path, false):
            continue
        let workOid = hash_file_contents_for_OID(native)
        if index.hasKey(path):
            let entry = index[path]
            if entry.action == actionDelete:
                untracked.add(path)
            elif entry.oid != workOid:
                unstagedModified.add(path)
        elif objectMap.hasKey(path) and path notin deleted:
            if latest_oid(objectMap[path]) != workOid:
                unstagedModified.add(path)
        else:
            untracked.add(path)

    var unstagedDeleted: seq[string] = @[]
    for path in objectMap.keys():
        if path in deleted:
            continue
        let native = fs(repo, path)
        if native.len > 0 and fileExists(native):
            continue
        if index.hasKey(path) and index[path].action == actionDelete:
            continue
        unstagedDeleted.add(path)
    for path, entry in index.pairs:
        if entry.action != actionAdd or path in objectMap:
            continue
        let native = fs(repo, path)
        if native.len == 0 or not fileExists(native):
            unstagedDeleted.add(path)

    echo "Staged:"
    echo_kind("new", stagedNew)
    echo_kind("modified", stagedModified)
    echo_kind("deleted", stagedDeleted)
    echo "Unstaged:"
    echo_kind("modified", unstagedModified)
    echo_kind("deleted", unstagedDeleted)
    echo "Untracked:"
    echo_plain(untracked)

proc rfc3339_utc_now*(): string =
    now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")

proc copy_snapshot(source: Table[string, seq[string]]): Table[string, seq[string]] =
    result = initTable[string, seq[string]]()
    for path, history in source.pairs:
        result[path] = history

proc commit_staged*(message: string, parents: seq[string], baseSnapshot: Table[string, seq[string]], repoDir: string = ""): string =
    let repo = resolve_repo_dir(repoDir)
    let index = return_index_as_table(repo)
    if index.len == 0 and parents.len < 2:
        return "nothing to commit"
    var objectMap = return_forrest_as_table(repo)
    var snapshot = copy_snapshot(baseSnapshot)
    var changes: Table[string, seq[string]] = initTable[string, seq[string]]()

    for path, entry in index.pairs:
        if entry.action == actionDelete:
            if snapshot.hasKey(path):
                snapshot.del(path)
                changes[path] = @[]
        elif entry.action == actionAdd:
            var history = if snapshot.hasKey(path): snapshot[path] else: @[]
            let wasAbsent = not snapshot.hasKey(path)
            if wasAbsent and objectMap.hasKey(path) and objectMap[path].len > 0:
                history = objectMap[path]
            if history.len == 0 or history[^1] != entry.oid:
                history.add(entry.oid)
                snapshot[path] = history
                changes[path] = @[entry.oid]
            elif wasAbsent:
                snapshot[path] = history
                changes[path] = @[entry.oid]
            if not objectMap.hasKey(path):
                objectMap[path] = @[entry.oid]
            elif objectMap[path].len == 0 or objectMap[path][^1] != entry.oid:
                objectMap[path].add(entry.oid)

    if parents.len >= 2:
        for path, entry in index.pairs:
            if path in changes:
                continue
            if entry.action == actionDelete:
                changes[path] = @[]
            elif entry.action == actionAdd:
                changes[path] = @[entry.oid]
    if changes.len == 0 and parents.len < 2:
        return "nothing to commit"

    var deleted: seq[string] = @[]
    for path in objectMap.keys():
        if path notin snapshot:
            deleted.add(path)

    serialize_and_write_forrest(objectMap, repo)
    serialize_and_write_deleted(deleted, repo)
    let commitRecord = COMMIT(
        commitMessage: message,
        authorName: author_name(repo),
        authorEmail: author_email(repo),
        timestamp: rfc3339_utc_now(),
        commitContent: snapshot,
        changes: changes,
        parents: parents)
    let oid = data.write_commit_objects(commitRecord.toJson(), repo)
    update_head_oid(oid, repo)
    serialize_and_write_index(initTable[string, IndexEntry](), repo)
    oid
