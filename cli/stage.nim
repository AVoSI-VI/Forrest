import std/[algorithm, sets, tables]

when defined(posix):
    import std/posix

import commit_write, data, stage_parallel
import ../lib/[clearing, headcache, repopath, serializeinteractions, statcache, treestore]
import ../TYPEDEFS/indexObj

export commit_write

type
    BaselineEntry* = tuple[oid, mode: string]

proc require_repo(): string =
    result = find_repo_dir()
    if result.len == 0: echo "not a Forrest repository"

proc fs(repo, key: string): string =
    worktree_file(worktree_root(repo), key)

proc apply_staged_add(index: var Table[string, IndexEntry], key, oid, mode: string,
        hasHead: bool, baseline: Table[string, BaselineEntry], conflictSet: HashSet[string]) =
    let normMode = normalize_mode(mode)
    if hasHead and key notin conflictSet and baseline.hasKey(key) and
            baseline[key].oid == oid and baseline[key].mode == normMode:
        if index.hasKey(key): index.del(key)
    else:
        index[key] = IndexEntry(action: actionAdd, oid: oid, mode: normMode)

proc head_entry_matches(repo, key, oid, normMode: string): bool =
    let headOid = current_commit_oid(repo)
    if headOid.len == 0 or key in read_merge_conflicts(repo):
        return false
    try:
        let prev = lookup_commit_entry(repo, data.load_commit_obj(headOid, repo), key)
        prev.found and prev.oid == oid and prev.mode == normMode
    except CatchableError:
        false

proc stage_add_cached*(repo: string, index: var Table[string, IndexEntry],
        cache: var StatCache, key: string): bool =
    let native = fs(repo, key)
    let st = lstat_entry(native)
    let hit = stat_matches(cache, key, st)
    var oid, mode: string
    if hit.hit and data.has_object(hit.oid, repo):
        oid = hit.oid; mode = hit.mode
    else:
        let res = data.hash_entry_object(native, repo)
        if res.error.len > 0:
            echo res.error
            return false
        oid = res.oid; mode = res.mode
        record_stat_from(cache, key, st, oid, mode)
    let normMode = normalize_mode(mode)
    if head_entry_matches(repo, key, oid, normMode):
        if index.hasKey(key): index.del(key)
    else:
        index[key] = IndexEntry(action: actionAdd, oid: oid, mode: normMode)
    true

proc stage_add*(repo: string, index: var Table[string, IndexEntry], key: string): bool =
    var cache = load_statcache(repo)
    result = stage_add_cached(repo, index, cache, key)
    if cache.dirty: save_statcache(repo, cache)

proc stage_delete*(index: var Table[string, IndexEntry], key: string) =
    index[key] = IndexEntry(action: actionDelete, oid: "", mode: "")

proc head_baseline*(repo: string, filters: seq[string] = @[]): Table[string, BaselineEntry] =
    result = initTable[string, BaselineEntry]()
    let headOid = current_commit_oid(repo)
    if headOid.len > 0:
        try:
            let c = data.load_commit_obj(headOid, repo)
            if is_unscoped_filters(filters) and c.treeOid.len > 0:
                let ht = load_or_build_headtree(repo, c.treeOid)
                result = initTable[string, BaselineEntry](max(16, ht.entries.len))
                for e in ht.entries:
                    result[e.path] = (headtree_entry_oid(e), headtree_entry_mode(e))
                return
            for leaf in walk_commit_entries(repo, c, filters):
                result[leaf.path] = (leaf.oid, leaf.mode)
            return
        except CatchableError:
            discard
    let objectMap = return_forrest_as_table(repo)
    let deleted = toHashSet(return_deleted(repo))
    for path, history in objectMap.pairs:
        if path in deleted or history.len == 0: continue
        if filters.len > 0 and not filter_matches(filters, path): continue
        result[path] = (history[^1], modeRegular)

proc head_baseline_tips*(repo: string, filters: seq[string] = @[]): Table[string, string] =
    result = initTable[string, string]()
    for path, entry in head_baseline(repo, filters).pairs:
        result[path] = entry.oid

proc tracked_keys_for_clearing(baseline: Table[string, BaselineEntry],
        index: Table[string, IndexEntry]): HashSet[string] =
    result = initHashSet[string](max(16, baseline.len + index.len))
    for path in baseline.keys():
        if not (index.hasKey(path) and index[path].action == actionDelete):
            result.incl(path)
    for path, entry in index.pairs:
        if entry.action == actionAdd: result.incl(path)

proc stage_missing_tracked(repo: string, index: var Table[string, IndexEntry],
        cache: var StatCache, baseline: Table[string, BaselineEntry], dirKey: string,
        seenKeys: HashSet[string] = initHashSet[string](), useSeen: bool = false): bool {.discardable.} =
    let root = worktree_root(repo)
    for path in baseline.keys():
        if not path_is_under(dirKey, path): continue
        if (if useSeen: path in seenKeys else: worktree_entry_exists(root, path)): continue
        stage_delete(index, path)
        remove_stat(cache, path)
        result = true
    var staleNew: seq[string] = @[]
    for path, entry in index.pairs:
        if entry.action != actionAdd or baseline.hasKey(path) or not path_is_under(dirKey, path):
            continue
        if not (if useSeen: path in seenKeys else: worktree_entry_exists(root, path)):
            staleNew.add(path)
    for path in staleNew:
        index.del(path)
        remove_stat(cache, path)
        result = true

proc collect_directory(repo, root: string, matcher: ClearingMatcher,
        index: var Table[string, IndexEntry], cache: var StatCache,
        baseline: Table[string, BaselineEntry], dirKey: string,
        pending: var seq[WalkEntry], seenPending: var HashSet[string], dedup: bool): bool =
    let start = worktree_file(root, dirKey)
    if start.len == 0 or not is_real_dir(start): return true
    result = true
    let walked = walk_worktree_entries(root, dirKey, proc(d: string): bool = should_prune_dir(matcher, d))
    for err in walked.errors:
        echo err; result = false
    var seenKeys = initHashSet[string](max(16, walked.entries.len))
    for item in walked.entries:
        let key = item.key
        seenKeys.incl(key)
        if key.len == 0 or key == "." or is_ignored(matcher, key, false): continue
        if dedup:
            if key in seenPending: continue
            seenPending.incl(key)
        pending.add(item)
    stage_missing_tracked(repo, index, cache, baseline, dirKey, seenKeys, useSeen = (walked.errors.len == 0))

proc collect_add_one(repo, root: string, matcher: ClearingMatcher,
        index: var Table[string, IndexEntry], cache: var StatCache,
        baseline: Table[string, BaselineEntry], raw: string,
        pending: var seq[WalkEntry], seenPending: var HashSet[string], dedup: bool): bool =
    let classed = classify_repo_path(raw, root)
    if classed.kind != pathOk:
        echo (if classed.kind == pathOutside: "path is outside the repository: " else: "path is invalid: ") & raw
        return false
    let key = classed.key
    let native = worktree_file(root, key)
    if key != "." and is_real_dir(native) and is_ignored(matcher, key, true):
        echo "path is ignored: " & key; return true
    if entry_exists(native) and is_ignored(matcher, key, false):
        echo "path is ignored: " & key; return true
    if key == "." or is_real_dir(native):
        return collect_directory(repo, root, matcher, index, cache, baseline, key, pending, seenPending, dedup)
    if entry_exists(native):
        if not dedup or key notin seenPending:
            if dedup: seenPending.incl(key)
            pending.add(WalkEntry(key: key, native: native, mode: ""))
        return true
    if baseline.hasKey(key):
        stage_delete(index, key); remove_stat(cache, key); return true
    if index.hasKey(key) and index[key].action == actionAdd:
        index.del(key); remove_stat(cache, key); return true
    if not stage_missing_tracked(repo, index, cache, baseline, key):
        echo "path does not match a file: " & key; return false
    true

proc baseline_filters_for_add(root: string, paths: seq[string]): seq[string] =
    ## Uses O(depth) scoped tree lookups when adding specific files/subtrees instead of `.`.
    result = @[]
    for raw in paths:
        let classed = classify_repo_path(raw, root)
        if classed.kind != pathOk: continue
        if classed.key == ".": return @[]
        result.add(classed.key)

proc add_paths*(paths: seq[string]) =
    ## stages files, symlinks, or directories for the next commit; missing tracked paths stage as deletions
    let repo = require_repo()
    if repo.len == 0: quit(QuitFailure)
    if paths.len == 0:
        echo "requires a path"; quit(QuitFailure)
    let root = worktree_root(repo)
    var index = return_index_as_table(repo)
    let hasHead = current_commit_oid(repo).len > 0
    let baseline = head_baseline(repo, baseline_filters_for_add(root, paths))
    let conflictSet = toHashSet(read_merge_conflicts(repo))
    let matcher = if has_clearing_file(repo): load_clearing_from(repo, tracked_keys_for_clearing(baseline, index))
                  else: ClearingMatcher()
    var cache = load_statcache(repo)
    var batch = init_object_write_batch(repo)
    var pending: seq[WalkEntry] = @[]
    let dedup = paths.len > 1
    var seenPending = initHashSet[string]()
    var failed = false
    for raw in paths:
        if not collect_add_one(repo, root, matcher, index, cache, baseline, raw, pending, seenPending, dedup):
            failed = true
    for t in hash_worktree_batch(pending, cache, batch):
        if t.error.len > 0:
            echo t.error; failed = true; continue
        apply_staged_add(index, t.key, t.oid, t.mode, hasHead, baseline, conflictSet)
    serialize_and_write_index(index, repo)
    if cache.dirty: save_statcache(repo, cache)
    if failed: quit(QuitFailure)

proc unstage_paths*(paths: seq[string]) =
    ## removes paths from the index; "." clears the index
    let repo = require_repo()
    if repo.len == 0: quit(QuitFailure)
    if paths.len == 0:
        echo "requires a path"; quit(QuitFailure)
    var index = return_index_as_table(repo)
    let root = worktree_root(repo)
    var failed = false
    for raw in paths:
        let classed = classify_repo_path(raw, root)
        if classed.kind != pathOk:
            echo (if classed.kind == pathOutside: "path is outside the repository: " else: "path is invalid: ") & raw
            failed = true; continue
        let key = classed.key
        if key == ".":
            index.clear()
            serialize_and_write_index(index, repo)
            if failed: quit(QuitFailure)
            return
        if index.hasKey(key):
            index.del(key); continue
        var matched: seq[string] = @[]
        for stored in index.keys():
            if path_is_under(key, stored): matched.add(stored)
        if matched.len == 0:
            echo "path is not staged: " & key; failed = true; continue
        for stored in matched: index.del(stored)
    serialize_and_write_index(index, repo)
    if failed: quit(QuitFailure)

proc echo_sorted(prefix: string, paths: seq[string]) =
    var ordered = paths
    ordered.sort()
    for path in ordered: echo prefix & path

proc show_status*() =
    ## shows staged, unstaged, and untracked paths
    let repo = require_repo()
    if repo.len == 0: quit(QuitFailure)
    let index = return_index_as_table(repo)
    let baseline = head_baseline(repo)
    let matcher = if has_clearing_file(repo): load_clearing_from(repo, tracked_keys_for_clearing(baseline, index))
                  else: ClearingMatcher()
    let root = worktree_root(repo)
    var cache = load_statcache(repo)

    var stagedNew, stagedModified, stagedDeleted: seq[string] = @[]
    for path, entry in index.pairs:
        if entry.action == actionDelete: stagedDeleted.add(path)
        elif not baseline.hasKey(path): stagedNew.add(path)
        elif baseline[path].oid != entry.oid or baseline[path].mode != normalize_mode(entry.mode):
            stagedModified.add(path)

    var unstagedModified, untracked: seq[string] = @[]
    var hadError = false
    let walked = walk_worktree_entries(root, ".", proc(d: string): bool = should_prune_dir(matcher, d))
    for err in walked.errors:
        echo err; hadError = true
    var seenKeys = initHashSet[string](max(16, walked.entries.len))
    for item in walked.entries:
        let path = item.key
        seenKeys.incl(path)
        if path.len == 0 or path == "." or is_ignored(matcher, path, false): continue
        let inIndex = index.hasKey(path)
        let isTracked = (inIndex and index[path].action != actionDelete) or ((not inIndex) and baseline.hasKey(path))
        if not isTracked:
            when defined(posix):
                if item.mode == modeRegular and access(item.native.cstring, R_OK) != 0:
                    echo "cannot read " & path & ": permission denied"
                    hadError = true; continue
            untracked.add(path); continue
        let resolved = resolve_worktree_oid(cache, path, item.native)
        if resolved.error.len > 0:
            echo resolved.error; hadError = true; continue
        if inIndex:
            let entry = index[path]
            if entry.oid != resolved.oid or normalize_mode(entry.mode) != resolved.mode:
                unstagedModified.add(path)
        elif baseline[path].oid != resolved.oid or baseline[path].mode != resolved.mode:
            unstagedModified.add(path)

    var unstagedDeleted: seq[string] = @[]
    let useSeen = walked.errors.len == 0
    for path in baseline.keys():
        if (if useSeen: path in seenKeys else: worktree_entry_exists(root, path)): continue
        if not (index.hasKey(path) and index[path].action == actionDelete):
            unstagedDeleted.add(path)
    for path, entry in index.pairs:
        if entry.action != actionAdd or baseline.hasKey(path): continue
        if not (if useSeen: path in seenKeys else: worktree_entry_exists(root, path)):
            unstagedDeleted.add(path)

    if cache.dirty: save_statcache(repo, cache)

    echo "Staged:"
    echo_sorted("  new: ", stagedNew)
    echo_sorted("  modified: ", stagedModified)
    echo_sorted("  deleted: ", stagedDeleted)
    echo "Unstaged:"
    echo_sorted("  modified: ", unstagedModified)
    echo_sorted("  deleted: ", unstagedDeleted)
    echo "Untracked:"
    echo_sorted("  ", untracked)
    if hadError: quit(QuitFailure)
