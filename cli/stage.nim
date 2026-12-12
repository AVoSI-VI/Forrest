import std/[algorithm, tables, times]

import jsony

import data, configcmd
import ../lib/[clearing, filehasher, repopath, serializeinteractions]
import ../TYPEDEFS/[indexObj, commitObj]

type
    BaselineEntry* = tuple[oid, mode: string]

proc require_repo(): string =
    result = find_repo_dir()
    if result.len == 0:
        echo "not a Forrest repository"

proc fs(repo, key: string): string =
    worktree_file(worktree_root(repo), key)

proc stage_add*(repo: string, index: var Table[string, IndexEntry], key: string): bool =
    let native = fs(repo, key)
    let res = data.hash_entry_object(native, repo)
    if res.error.len > 0:
        echo res.error
        return false
    index[key] = IndexEntry(action: actionAdd, oid: res.oid, mode: res.mode)
    true

proc stage_delete*(index: var Table[string, IndexEntry], key: string) =
    index[key] = IndexEntry(action: actionDelete, oid: "", mode: "")

proc latest_oid(history: seq[string]): string =
    if history.len == 0:
        return ""
    history[^1]

proc head_baseline*(repo: string): Table[string, BaselineEntry] =
    result = initTable[string, BaselineEntry]()
    let headOid = current_commit_oid(repo)
    if headOid.len > 0:
        try:
            let c = data.load_commit_obj(headOid, repo)
            for path, history in c.commitContent.pairs:
                if history.len > 0:
                    result[path] = (history[^1], commit_mode_of(c, path))
            return
        except CatchableError:
            discard
    let objectMap = return_forrest_as_table(repo)
    let deleted = return_deleted(repo)
    for path, history in objectMap.pairs:
        if path in deleted or history.len == 0:
            continue
        result[path] = (history[^1], modeRegular)

proc head_baseline_tips*(repo: string): Table[string, string] =
    result = initTable[string, string]()
    for path, entry in head_baseline(repo).pairs:
        result[path] = entry.oid

proc stage_missing_tracked(repo: string, index: var Table[string, IndexEntry],
        baseline: Table[string, BaselineEntry], dirKey: string) =
    let root = worktree_root(repo)
    for path in baseline.keys():
        if not path_is_under(dirKey, path):
            continue
        if worktree_entry_exists(root, path):
            continue
        stage_delete(index, path)

proc stage_directory(repo: string, matcher: ClearingMatcher,
        index: var Table[string, IndexEntry],
        baseline: Table[string, BaselineEntry], dirKey: string): bool =
    let root = worktree_root(repo)
    let start = fs(repo, dirKey)
    if start.len == 0 or not is_real_dir(start):
        return true
    result = true
    let walked = walk_worktree_entries(root, dirKey)
    for err in walked.errors:
        echo err
        result = false
    for item in walked.entries:
        let key = item.key
        if key.len == 0 or key == "." or is_ignored(matcher, key, false):
            continue
        if not stage_add(repo, index, key):
            result = false
    stage_missing_tracked(repo, index, baseline, dirKey)

proc add_one(repo: string, matcher: ClearingMatcher, index: var Table[string, IndexEntry],
        baseline: Table[string, BaselineEntry], raw: string): bool =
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
    if key != "." and is_real_dir(native) and is_ignored(matcher, key, true):
        echo "path is ignored: " & key
        return true
    if entry_exists(native) and is_ignored(matcher, key, false):
        echo "path is ignored: " & key
        return true
    if key == "." or is_real_dir(native):
        return stage_directory(repo, matcher, index, baseline, key)
    if entry_exists(native):
        return stage_add(repo, index, key)
    if baseline.hasKey(key):
        stage_delete(index, key)
        return true
    let before = index.len
    stage_missing_tracked(repo, index, baseline, key)
    if index.len == before:
        echo "path does not match a file: " & key
        return false
    true

proc add_paths*(paths: seq[string]) =
    ## stages files, symlinks, or directories for the next commit
    ##
    ## a missing tracked path is staged for deletion
    let repo = require_repo()
    if repo.len == 0:
        quit(QuitFailure)
    if paths.len == 0:
        echo "requires a path"
        quit(QuitFailure)
    var index = return_index_as_table(repo)
    let baseline = head_baseline(repo)
    let matcher = load_clearing(repo)
    var failed = false
    for raw in paths:
        if not add_one(repo, matcher, index, baseline, raw):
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
    let baseline = head_baseline(repo)
    let matcher = load_clearing(repo)
    let root = worktree_root(repo)

    var stagedNew: seq[string] = @[]
    var stagedModified: seq[string] = @[]
    var stagedDeleted: seq[string] = @[]
    for path, entry in index.pairs:
        if entry.action == actionDelete:
            stagedDeleted.add(path)
        elif not baseline.hasKey(path):
            stagedNew.add(path)
        elif baseline[path].oid != entry.oid or baseline[path].mode != normalize_mode(entry.mode):
            stagedModified.add(path)

    var unstagedModified: seq[string] = @[]
    var untracked: seq[string] = @[]
    var hadError = false
    let walked = walk_worktree_entries(root)
    for err in walked.errors:
        echo err
        hadError = true
    for item in walked.entries:
        let path = item.key
        if path.len == 0 or path == "." or is_ignored(matcher, path, false):
            continue
        var workOid = ""
        var workMode = modeRegular
        try:
            let h = hash_worktree_entry(item.native)
            workOid = h.oid
            workMode = h.mode
        except CatchableError as e:
            echo "cannot read " & path & ": " & e.msg
            hadError = true
            continue
        if index.hasKey(path):
            let entry = index[path]
            if entry.action == actionDelete:
                untracked.add(path)
            elif entry.oid != workOid or normalize_mode(entry.mode) != workMode:
                unstagedModified.add(path)
        elif baseline.hasKey(path):
            if baseline[path].oid != workOid or baseline[path].mode != workMode:
                unstagedModified.add(path)
        else:
            untracked.add(path)

    var unstagedDeleted: seq[string] = @[]
    for path in baseline.keys():
        if worktree_entry_exists(root, path):
            continue
        if index.hasKey(path) and index[path].action == actionDelete:
            continue
        unstagedDeleted.add(path)
    for path, entry in index.pairs:
        if entry.action != actionAdd or baseline.hasKey(path):
            continue
        if not worktree_entry_exists(root, path):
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
    if hadError:
        quit(QuitFailure)

proc rfc3339_utc_now*(): string =
    now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")

proc copy_snapshot(source: Table[string, seq[string]]): Table[string, seq[string]] =
    result = initTable[string, seq[string]]()
    for path, history in source.pairs:
        result[path] = history

proc copy_modes(source: Table[string, string], snapshot: Table[string, seq[string]]): Table[string, string] =
    result = initTable[string, string]()
    for path, mode in source.pairs:
        if snapshot.hasKey(path) and is_symlink_mode(mode):
            result[path] = modeSymlink

proc commit_staged*(message: string, parents: seq[string],
        baseSnapshot: Table[string, seq[string]], repoDir: string = "",
        allowEmpty: bool = false,
        useDiffBase: bool = false,
        diffBaseSnapshot: Table[string, seq[string]] = initTable[string, seq[string]](),
        authorName: string = "",
        authorEmail: string = "",
        baseModes: Table[string, string] = initTable[string, string](),
        diffBaseModes: Table[string, string] = initTable[string, string]()): string =
    let repo = resolve_repo_dir(repoDir)
    let index = return_index_as_table(repo)
    if index.len == 0 and parents.len < 2 and not allowEmpty:
        return "nothing to commit"
    var objectMap = return_forrest_as_table(repo)
    var snapshot = copy_snapshot(baseSnapshot)
    var modes = copy_modes(baseModes, snapshot)
    var changes: Table[string, seq[string]] = initTable[string, seq[string]]()

    for path, entry in index.pairs:
        if entry.action == actionDelete:
            if snapshot.hasKey(path):
                snapshot.del(path)
                changes[path] = @[]
            if modes.hasKey(path):
                modes.del(path)
        elif entry.action == actionAdd:
            let entryMode = normalize_mode(entry.mode)
            let prevMode = mode_of(modes, path)
            var history = if snapshot.hasKey(path): snapshot[path] else: @[]
            let wasAbsent = not snapshot.hasKey(path)
            let modeChanged = (not wasAbsent) and (prevMode != entryMode)
            if wasAbsent and objectMap.hasKey(path) and objectMap[path].len > 0:
                history = objectMap[path]
            if history.len == 0 or history[^1] != entry.oid:
                history.add(entry.oid)
                snapshot[path] = history
                changes[path] = @[entry.oid]
            elif wasAbsent or modeChanged:
                snapshot[path] = history
                changes[path] = @[entry.oid]
            if is_symlink_mode(entryMode):
                modes[path] = modeSymlink
            elif modes.hasKey(path):
                modes.del(path)
            if not objectMap.hasKey(path):
                objectMap[path] = @[entry.oid]
            elif objectMap[path].len == 0 or objectMap[path][^1] != entry.oid:
                objectMap[path].add(entry.oid)

    if useDiffBase:
        changes = initTable[string, seq[string]]()
        for path, history in snapshot.pairs:
            let curTip = latest_oid(history)
            let baseTip = if diffBaseSnapshot.hasKey(path): latest_oid(diffBaseSnapshot[path]) else: ""
            let curMode = mode_of(modes, path)
            let baseMode = if diffBaseSnapshot.hasKey(path): mode_of(diffBaseModes, path) else: ""
            if curTip != baseTip or curMode != baseMode:
                changes[path] = @[curTip]
        for path in diffBaseSnapshot.keys():
            if not snapshot.hasKey(path):
                changes[path] = @[]
    elif parents.len >= 2:
        for path, entry in index.pairs:
            if path in changes:
                continue
            if entry.action == actionDelete:
                changes[path] = @[]
            elif entry.action == actionAdd:
                changes[path] = @[entry.oid]
    if changes.len == 0 and parents.len < 2 and not allowEmpty:
        return "nothing to commit"

    var deleted: seq[string] = @[]
    for path in objectMap.keys():
        if path notin snapshot:
            deleted.add(path)

    serialize_and_write_forrest(objectMap, repo)
    serialize_and_write_deleted(deleted, repo)
    let commitRecord = COMMIT(
        commitMessage: message,
        authorName: if authorName.len > 0: authorName else: author_name(repo),
        authorEmail: if authorEmail.len > 0: authorEmail else: author_email(repo),
        timestamp: rfc3339_utc_now(),
        commitContent: snapshot,
        changes: changes,
        modes: modes,
        parents: parents)
    let oid = data.write_commit_objects(commitRecord.toJson(), repo)
    update_head_oid(oid, repo)
    serialize_and_write_index(initTable[string, IndexEntry](), repo)
    oid
