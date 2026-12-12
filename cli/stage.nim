import std/[algorithm, sets, tables, times]

when defined(posix):
    import std/posix

import jsony

import data, configcmd, stage_parallel
import ../lib/[clearing, repopath, serializeinteractions, statcache]
import ../TYPEDEFS/[indexObj, commitObj]

type
    BaselineEntry* = tuple[oid, mode: string]

proc require_repo(): string =
    result = find_repo_dir()
    if result.len == 0:
        echo "not a Forrest repository"

proc fs(repo, key: string): string =
    worktree_file(worktree_root(repo), key)

proc stage_add_cached*(repo: string, index: var Table[string, IndexEntry],
        cache: var StatCache, key: string): bool =
    let native = fs(repo, key)
    let st = lstat_entry(native)
    let hit = stat_matches(cache, key, st)
    if hit.hit and data.has_object(hit.oid, repo):
        index[key] = IndexEntry(action: actionAdd, oid: hit.oid, mode: hit.mode)
        return true
    let res = data.hash_entry_object(native, repo)
    if res.error.len > 0:
        echo res.error
        return false
    index[key] = IndexEntry(action: actionAdd, oid: res.oid, mode: res.mode)
    record_stat_from(cache, key, st, res.oid, res.mode)
    true

proc stage_add*(repo: string, index: var Table[string, IndexEntry], key: string): bool =
    var cache = load_statcache(repo)
    result = stage_add_cached(repo, index, cache, key)
    if cache.dirty:
        save_statcache(repo, cache)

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
    let deleted = toHashSet(return_deleted(repo))
    for path, history in objectMap.pairs:
        if path in deleted or history.len == 0:
            continue
        result[path] = (history[^1], modeRegular)

proc head_baseline_tips*(repo: string): Table[string, string] =
    result = initTable[string, string]()
    for path, entry in head_baseline(repo).pairs:
        result[path] = entry.oid

proc tracked_keys_for_clearing(baseline: Table[string, BaselineEntry],
        index: Table[string, IndexEntry]): HashSet[string] =
    result = initHashSet[string](max(16, baseline.len + index.len))
    for path in baseline.keys():
        if index.hasKey(path) and index[path].action == actionDelete:
            continue
        result.incl(path)
    for path, entry in index.pairs:
        if entry.action == actionAdd:
            result.incl(path)

proc stage_missing_tracked(repo: string, index: var Table[string, IndexEntry],
        cache: var StatCache, baseline: Table[string, BaselineEntry], dirKey: string,
        seenKeys: HashSet[string] = initHashSet[string](), useSeen: bool = false) =
    let root = worktree_root(repo)
    for path in baseline.keys():
        if not path_is_under(dirKey, path):
            continue
        if (if useSeen: path in seenKeys else: worktree_entry_exists(root, path)):
            continue
        stage_delete(index, path)
        remove_stat(cache, path)

proc collect_directory(repo, root: string, matcher: ClearingMatcher,
        index: var Table[string, IndexEntry], cache: var StatCache,
        baseline: Table[string, BaselineEntry], dirKey: string,
        pending: var seq[WalkEntry], seenPending: var HashSet[string],
        dedup: bool): bool =
    let start = worktree_file(root, dirKey)
    if start.len == 0 or not is_real_dir(start):
        return true
    result = true
    let walked = walk_worktree_entries(root, dirKey,
        proc(d: string): bool = should_prune_dir(matcher, d))
    for err in walked.errors:
        echo err
        result = false
    var seenKeys = initHashSet[string](max(16, walked.entries.len))
    for item in walked.entries:
        let key = item.key
        seenKeys.incl(key)
        if key.len == 0 or key == "." or is_ignored(matcher, key, false):
            continue
        if dedup:
            if key in seenPending:
                continue
            seenPending.incl(key)
        pending.add(item)
    stage_missing_tracked(repo, index, cache, baseline, dirKey, seenKeys,
        useSeen = (walked.errors.len == 0))

proc collect_add_one(repo, root: string, matcher: ClearingMatcher,
        index: var Table[string, IndexEntry], cache: var StatCache,
        baseline: Table[string, BaselineEntry], raw: string,
        pending: var seq[WalkEntry], seenPending: var HashSet[string],
        dedup: bool): bool =
    let classed = classify_repo_path(raw, root)
    if classed.kind == pathOutside:
        echo "path is outside the repository: " & raw
        return false
    if classed.kind == pathInvalid:
        echo "path is invalid: " & raw
        return false
    let key = classed.key
    let native = worktree_file(root, key)
    if key != "." and is_real_dir(native) and is_ignored(matcher, key, true):
        echo "path is ignored: " & key
        return true
    if entry_exists(native) and is_ignored(matcher, key, false):
        echo "path is ignored: " & key
        return true
    if key == "." or is_real_dir(native):
        return collect_directory(repo, root, matcher, index, cache, baseline,
            key, pending, seenPending, dedup)
    if entry_exists(native):
        if not dedup or key notin seenPending:
            if dedup:
                seenPending.incl(key)
            pending.add(WalkEntry(key: key, native: native, mode: ""))
        return true
    if baseline.hasKey(key):
        stage_delete(index, key)
        remove_stat(cache, key)
        return true
    let before = index.len
    stage_missing_tracked(repo, index, cache, baseline, key)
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
    let matcher = load_clearing_from(repo, tracked_keys_for_clearing(baseline, index))
    let root = worktree_root(repo)
    var cache = load_statcache(repo)
    var batch = init_object_write_batch(repo)
    var pending: seq[WalkEntry] = @[]
    let dedup = paths.len > 1
    var seenPending = initHashSet[string]()
    var failed = false
    for raw in paths:
        if not collect_add_one(repo, root, matcher, index, cache, baseline, raw,
                pending, seenPending, dedup):
            failed = true
    let tasks = hash_worktree_batch(pending, cache, batch)
    for t in tasks:
        if t.error.len > 0:
            echo t.error
            failed = true
            continue
        index[t.key] = IndexEntry(action: actionAdd, oid: t.oid, mode: t.mode)
    serialize_and_write_index(index, repo)
    if cache.dirty:
        save_statcache(repo, cache)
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
    let matcher = load_clearing_from(repo, tracked_keys_for_clearing(baseline, index))
    let root = worktree_root(repo)
    var cache = load_statcache(repo)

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
    let walked = walk_worktree_entries(root, ".",
        proc(d: string): bool = should_prune_dir(matcher, d))
    for err in walked.errors:
        echo err
        hadError = true
    var seenKeys = initHashSet[string](max(16, walked.entries.len))
    for item in walked.entries:
        let path = item.key
        seenKeys.incl(path)
        if path.len == 0 or path == "." or is_ignored(matcher, path, false):
            continue
        let inIndex = index.hasKey(path)
        let isStagedDelete = inIndex and index[path].action == actionDelete
        let isTracked = (inIndex and not isStagedDelete) or ((not inIndex) and baseline.hasKey(path))
        if not isTracked:
            when defined(posix):
                if item.mode == modeRegular and access(item.native.cstring, R_OK) != 0:
                    echo "cannot read " & path & ": permission denied"
                    hadError = true
                    continue
            untracked.add(path)
            continue
        let resolved = resolve_worktree_oid(cache, path, item.native)
        if resolved.error.len > 0:
            echo resolved.error
            hadError = true
            continue
        if inIndex:
            let entry = index[path]
            if entry.oid != resolved.oid or normalize_mode(entry.mode) != resolved.mode:
                unstagedModified.add(path)
        else:
            if baseline[path].oid != resolved.oid or baseline[path].mode != resolved.mode:
                unstagedModified.add(path)

    var unstagedDeleted: seq[string] = @[]
    let useSeen = walked.errors.len == 0
    for path in baseline.keys():
        if (if useSeen: path in seenKeys else: worktree_entry_exists(root, path)):
            continue
        if index.hasKey(path) and index[path].action == actionDelete:
            continue
        unstagedDeleted.add(path)
    for path, entry in index.pairs:
        if entry.action != actionAdd or baseline.hasKey(path):
            continue
        if not (if useSeen: path in seenKeys else: worktree_entry_exists(root, path)):
            unstagedDeleted.add(path)

    if cache.dirty:
        save_statcache(repo, cache)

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
    if not is_bare_repo(repo):
        var cache = load_statcache(repo)
        for path, entry in index.pairs:
            if entry.action == actionDelete:
                remove_stat(cache, path)
        if cache.dirty:
            save_statcache(repo, cache)
    oid
