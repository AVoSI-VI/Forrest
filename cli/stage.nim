import std/[algorithm, sets, tables, times]

when defined(posix):
    import std/posix

import jsony

import data, configcmd, stage_parallel, treediff
import ../lib/[clearing, historystore, repopath, serializeinteractions, statcache, treestore]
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

proc head_baseline*(repo: string, filters: seq[string] = @[]): Table[string, BaselineEntry] =
    result = initTable[string, BaselineEntry]()
    let headOid = current_commit_oid(repo)
    if headOid.len > 0:
        try:
            let c = data.load_commit_obj(headOid, repo)
            for leaf in walk_commit_entries(repo, c, filters):
                result[leaf.path] = (leaf.oid, leaf.mode)
            return
        except CatchableError:
            discard
    let objectMap = return_forrest_as_table(repo)
    let deleted = toHashSet(return_deleted(repo))
    for path, history in objectMap.pairs:
        if path in deleted or history.len == 0:
            continue
        if filters.len > 0 and not filter_matches(filters, path):
            continue
        result[path] = (history[^1], modeRegular)

proc head_baseline_tips*(repo: string, filters: seq[string] = @[]): Table[string, string] =
    result = initTable[string, string]()
    for path, entry in head_baseline(repo, filters).pairs:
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

proc baseline_filters_for_add(root: string, paths: seq[string]): seq[string] =
    ## Uses O(depth) scoped tree lookups when adding specific files/subtrees instead of `.`.
    result = @[]
    for raw in paths:
        let classed = classify_repo_path(raw, root)
        if classed.kind != pathOk:
            continue
        if classed.key == ".":
            return @[]
        result.add(classed.key)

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
    let root = worktree_root(repo)
    var index = return_index_as_table(repo)
    let filters = baseline_filters_for_add(root, paths)
    let baseline = head_baseline(repo, filters)
    let matcher = if has_clearing_file(repo): load_clearing_from(repo, tracked_keys_for_clearing(baseline, index))
                  else: ClearingMatcher()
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
    let matcher = if has_clearing_file(repo): load_clearing_from(repo, tracked_keys_for_clearing(baseline, index))
                  else: ClearingMatcher()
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

proc snapshot_to_tree(repo: string, batch: var TreeWriteBatch,
        snap: Table[string, seq[string]], modes: Table[string, string]): tuple[oid, error: string] =
    if snap.len == 0:
        return ("", "")
    var idx = initTable[string, IndexEntry](max(16, snap.len))
    for path, hist in snap.pairs:
        if hist.len > 0:
            idx[path] = IndexEntry(action: actionAdd, oid: hist[^1], mode: mode_of(modes, path))
    apply_index_to_tree(repo, batch, "", idx)

proc commit_staged*(message: string, parents: seq[string],
        baseSnapshot: Table[string, seq[string]] = initTable[string, seq[string]](),
        repoDir: string = "",
        allowEmpty: bool = false,
        useDiffBase: bool = false,
        diffBaseSnapshot: Table[string, seq[string]] = initTable[string, seq[string]](),
        authorName: string = "",
        authorEmail: string = "",
        baseModes: Table[string, string] = initTable[string, string](),
        diffBaseModes: Table[string, string] = initTable[string, string](),
        baseTreeOid: string = "",
        diffBaseTreeOid: string = ""): string =
    let repo = resolve_repo_dir(repoDir)
    let index = return_index_as_table(repo)
    if index.len == 0 and parents.len < 2 and not allowEmpty:
        return "nothing to commit"

    var batch = init_tree_write_batch(repo, compression_enabled(repo))
    var effectiveBaseTree = baseTreeOid
    if effectiveBaseTree.len == 0:
        if baseSnapshot.len > 0:
            let built = snapshot_to_tree(repo, batch, baseSnapshot, baseModes)
            if built.error.len > 0:
                return built.error
            effectiveBaseTree = built.oid
        elif (not useDiffBase) and parents.len > 0 and parents[0].len > 0 and data.has_commit(parents[0], repo):
            let pCommit = data.load_commit_obj(parents[0], repo)
            if pCommit.treeOid.len > 0:
                effectiveBaseTree = pCommit.treeOid
            elif pCommit.commitContent.len > 0:
                let built = build_tree_from_v1_commit(repo, batch, pCommit)
                if built.error.len > 0:
                    return built.error
                effectiveBaseTree = built.oid

    let nextTree = apply_index_to_tree(repo, batch, effectiveBaseTree, index)
    if nextTree.error.len > 0:
        return nextTree.error

    var changes = initTable[string, seq[string]]()
    var changedCount = 0
    var addedPaths: seq[string] = @[]
    var deletedPaths: seq[string] = @[]
    var hasDeletes = false
    let hasHistSrc = has_any_history_source(repo)

    for path, entry in index.pairs:
        let prev = if effectiveBaseTree.len > 0: lookup_tree_entry(repo, effectiveBaseTree, path)
                   else: (false, "", "")
        if entry.action == actionDelete:
            hasDeletes = true
            if prev.found:
                deletedPaths.add(path)
                inc changedCount
                if changedCount <= MaxInlineCommitChanges:
                    changes[path] = @[]
                preserve_deleted_history(repo, path, prev.oid, prev.mode)
            elif parents.len >= 2:
                deletedPaths.add(path)
                inc changedCount
                if changedCount <= MaxInlineCommitChanges:
                    changes[path] = @[]
        elif entry.action == actionAdd:
            let m = normalize_mode(entry.mode)
            let isDiff = (not prev.found) or prev.oid != entry.oid or prev.mode != m
            if isDiff or parents.len >= 2:
                addedPaths.add(path)
                inc changedCount
                if changedCount <= MaxInlineCommitChanges:
                    changes[path] = @[entry.oid]
            if isDiff and (prev.oid.len > 0 or hasHistSrc):
                append_path_history(repo, path, entry.oid, m, prev.oid, prev.mode)

    if useDiffBase:
        var effectiveDiffBase = diffBaseTreeOid
        if effectiveDiffBase.len == 0 and diffBaseSnapshot.len > 0:
            let built = snapshot_to_tree(repo, batch, diffBaseSnapshot, diffBaseModes)
            if built.error.len > 0:
                return built.error
            effectiveDiffBase = built.oid
        let diffs = diff_trees(repo, effectiveDiffBase, nextTree.oid)
        changedCount = diffs.len
        changes = initTable[string, seq[string]]()
        if changedCount <= MaxInlineCommitChanges:
            for d in diffs:
                if not d.newPresent:
                    changes[d.path] = @[]
                else:
                    changes[d.path] = @[d.newOid]

    if changedCount > MaxInlineCommitChanges:
        changes.clear()
    if changedCount == 0 and parents.len < 2 and not allowEmpty:
        return "nothing to commit"

    update_deleted_incremental(repo, addedPaths, deletedPaths)
    let commitRecord = COMMIT(
        commitMessage: message,
        authorName: if authorName.len > 0: authorName else: author_name(repo),
        authorEmail: if authorEmail.len > 0: authorEmail else: author_email(repo),
        timestamp: rfc3339_utc_now(),
        treeOid: nextTree.oid,
        changedCount: changedCount,
        commitContent: initTable[string, seq[string]](),
        changes: changes,
        modes: initTable[string, string](),
        parents: parents)
    let oid = data.write_commit_objects(commitRecord.toJson(), repo)
    update_head_oid(oid, repo)
    serialize_and_write_index(initTable[string, IndexEntry](), repo)
    if hasDeletes and not is_bare_repo(repo):
        var cache = load_statcache(repo)
        for path, entry in index.pairs:
            if entry.action == actionDelete:
                remove_stat(cache, path)
        if cache.dirty:
            save_statcache(repo, cache)
    oid
