import std/[algorithm, sets, tables]

when defined(posix):
    import std/posix

import commit_write, data, stage_parallel, worktree_scan
import ../lib/[clearing, filehasher, headcache, indexcodec, repopath, serializeinteractions, statcache, treestore]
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
        hasHead: bool, ht: HeadTree, hIdx: int, conflictSet: HashSet[string]) =
    let normMode = normalize_mode(mode)
    if hasHead and key notin conflictSet and hIdx >= 0:
        var oidRaw: array[32, uint8]
        if hex_to_raw32(oid, oidRaw) and ht.entries[hIdx].oidRaw == oidRaw and
                ht.entries[hIdx].modeByte == mode_to_byte(normMode):
            if index.hasKey(key): index.del(key)
            return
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

proc leaves_to_sorted_headtree(leaves: seq[TreeLeaf]): HeadTree =
    result.entries = newSeqOfCap[HeadTreeEntry](leaves.len)
    for leaf in leaves:
        var oidRaw: array[32, uint8]
        if hex_to_raw32(leaf.oid, oidRaw):
            result.entries.add(HeadTreeEntry(
                path: leaf.path, oidRaw: oidRaw, modeByte: mode_to_byte(leaf.mode)))
    result.entries.sort(proc(a, b: HeadTreeEntry): int = cmp(a.path, b.path))

proc load_baseline_headtree(repo: string, filters: seq[string] = @[]): tuple[
        ht: HeadTree, hasHead: bool] =
    ## Loads `HEAD` (or legacy `Forrest.json`) as a sorted `HeadTree` without
    ## allocating a 524k hash table. Unscoped v2 repos read `headtree.bin` directly;
    ## scoped filters use O(depth) Merkle tree lookups.
    let headOid = current_commit_oid(repo)
    if headOid.len > 0:
        result.hasHead = true
        try:
            let c = data.load_commit_obj(headOid, repo)
            if is_unscoped_filters(filters) and c.treeOid.len > 0:
                result.ht = load_or_build_headtree(repo, c.treeOid)
                return
            result.ht = leaves_to_sorted_headtree(walk_commit_entries(repo, c, filters))
            return
        except CatchableError:
            discard
    let objectMap = return_forrest_as_table(repo)
    if objectMap.len == 0:
        return
    let deleted = toHashSet(return_deleted(repo))
    var entries = newSeqOfCap[HeadTreeEntry](objectMap.len)
    for path, history in objectMap.pairs:
        if path in deleted or history.len == 0: continue
        if filters.len > 0 and not filter_matches(filters, path): continue
        var oidRaw: array[32, uint8]
        if hex_to_raw32(history[^1], oidRaw):
            entries.add(HeadTreeEntry(path: path, oidRaw: oidRaw, modeByte: ModeByteRegular))
    entries.sort(proc(a, b: HeadTreeEntry): int = cmp(a.path, b.path))
    result.ht = HeadTree(entries: entries)

proc head_baseline*(repo: string, filters: seq[string] = @[]): Table[string, BaselineEntry] =
    let loaded = load_baseline_headtree(repo, filters)
    result = initTable[string, BaselineEntry](max(16, loaded.ht.entries.len))
    for e in loaded.ht.entries:
        result[e.path] = (headtree_entry_oid(e), headtree_entry_mode(e))

proc head_baseline_tips*(repo: string, filters: seq[string] = @[]): Table[string, string] =
    let loaded = load_baseline_headtree(repo, filters)
    result = initTable[string, string](max(16, loaded.ht.entries.len))
    for e in loaded.ht.entries:
        result[e.path] = headtree_entry_oid(e)

proc tracked_keys_for_clearing(ht: HeadTree, index: Table[string, IndexEntry]): HashSet[string] =
    result = initHashSet[string](max(16, ht.entries.len + index.len))
    for e in ht.entries:
        if not (index.hasKey(e.path) and index[e.path].action == actionDelete):
            result.incl(e.path)
    for path, entry in index.pairs:
        if entry.action == actionAdd: result.incl(path)

proc record_stat_delta(deltas: var seq[StatCacheDelta], forceSave: var bool,
        cache: SortedStatCache, scIdx: int, key: string, st: EntryStat, oid, mode: string) =
    if not st.ok or st.isDir or oid.len == 0:
        return
    var oidRaw: array[32, uint8]
    if not hex_to_raw32(oid, oidRaw):
        return
    let nextE = make_statcache_entry_raw(oidRaw, mode_to_byte(mode), st)
    if scIdx >= 0 and cache.entries[scIdx].entry == nextE:
        if is_racy_ts(cache.writtenSec, cache.writtenNsec, st):
            forceSave = true
        return
    deltas.add(StatCacheDelta(path: key, present: true, entry: nextE))

proc remove_stat_delta(deltas: var seq[StatCacheDelta], cache: SortedStatCache, key: string) =
    if find_statcache_entry(cache, key) >= 0:
        deltas.add(StatCacheDelta(path: key, present: false))

proc stage_missing_tracked(root: string, index: var Table[string, IndexEntry],
        cache: SortedStatCache, statDeltas: var seq[StatCacheDelta], ht: HeadTree, dirKey: string,
        seenHead: seq[bool] = @[], seenIndex: HashSet[string] = initHashSet[string](),
        useSeen: bool = false): bool {.discardable.} =
    for i, e in ht.entries:
        if dirKey != "." and not path_is_under(dirKey, e.path): continue
        if (if useSeen: seenHead[i] else: worktree_entry_exists(root, e.path)): continue
        stage_delete(index, e.path); remove_stat_delta(statDeltas, cache, e.path); result = true
    var staleNew: seq[string] = @[]
    for path, entry in index.pairs:
        if entry.action != actionAdd or find_headtree_entry(ht, path) >= 0 or
                (dirKey != "." and not path_is_under(dirKey, path)):
            continue
        if not (if useSeen: path in seenIndex else: worktree_entry_exists(root, path)):
            staleNew.add(path)
    for path in staleNew:
        index.del(path); remove_stat_delta(statDeltas, cache, path); result = true

proc collect_directory(root: string, matcher: ClearingMatcher, hasClearing: bool,
        index: var Table[string, IndexEntry], cache: SortedStatCache,
        statDeltas: var seq[StatCacheDelta], ht: HeadTree, dirKey: string,
        pending: var seq[WalkEntry], seenPending: var HashSet[string], dedup: bool): bool =
    let start = worktree_file(root, dirKey)
    if start.len == 0 or not is_real_dir(start): return true
    result = true
    let walked = walk_worktree_entries(root, dirKey, proc(d: string): bool = should_prune_dir(matcher, d))
    for err in walked.errors:
        echo err; result = false
    var seenHead = newSeq[bool](ht.entries.len)
    var seenIndex = initHashSet[string]()
    if not dedup and pending.len == 0 and not hasClearing:
        for item in walked.entries:
            let hIdx = find_headtree_entry(ht, item.key)
            if hIdx >= 0: seenHead[hIdx] = true
            if index.len > 0 and index.hasKey(item.key): seenIndex.incl(item.key)
        pending = walked.entries
    else:
        for item in walked.entries:
            let key = item.key
            let hIdx = find_headtree_entry(ht, key)
            if hIdx >= 0: seenHead[hIdx] = true
            if index.len > 0 and index.hasKey(key): seenIndex.incl(key)
            if key.len == 0 or key == "." or is_ignored(matcher, key, false): continue
            if dedup:
                if key in seenPending: continue
                seenPending.incl(key)
            pending.add(item)
    stage_missing_tracked(root, index, cache, statDeltas, ht, dirKey,
        seenHead, seenIndex, useSeen = (walked.errors.len == 0))

proc collect_add_one(root: string, matcher: ClearingMatcher, hasClearing: bool,
        index: var Table[string, IndexEntry], cache: SortedStatCache,
        statDeltas: var seq[StatCacheDelta], ht: HeadTree, raw: string,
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
        return collect_directory(root, matcher, hasClearing, index, cache, statDeltas, ht, key, pending, seenPending, dedup)
    if entry_exists(native):
        if not dedup or key notin seenPending:
            if dedup: seenPending.incl(key)
            pending.add(WalkEntry(key: key, native: native, mode: ""))
        return true
    if find_headtree_entry(ht, key) >= 0:
        stage_delete(index, key); remove_stat_delta(statDeltas, cache, key); return true
    if index.hasKey(key) and index[key].action == actionAdd:
        index.del(key); remove_stat_delta(statDeltas, cache, key); return true
    if not stage_missing_tracked(root, index, cache, statDeltas, ht, key):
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
    let loaded = load_baseline_headtree(repo, baseline_filters_for_add(root, paths))
    let ht = loaded.ht
    let hasHead = loaded.hasHead
    let conflictSet = toHashSet(read_merge_conflicts(repo))
    let hasClearing = has_clearing_file(repo)
    let matcher = if hasClearing: load_clearing_from(repo, tracked_keys_for_clearing(ht, index))
                  else: ClearingMatcher()
    let cache = load_statcache_sorted(repo)
    var batch = init_object_write_batch(repo)
    var pending: seq[WalkEntry] = @[]
    var statDeltas: seq[StatCacheDelta] = @[]
    var forceSave = false
    let dedup = paths.len > 1
    var seenPending = initHashSet[string]()
    var failed = false
    for raw in paths:
        if not collect_add_one(root, matcher, hasClearing, index, cache, statDeltas, ht, raw, pending, seenPending, dedup):
            failed = true
    var slots = newSeq[AddScanSlot](pending.len)
    var headIdx = newSeq[int32](pending.len)
    var scIndices = newSeq[int32](pending.len)
    for i, item in pending:
        let hIdx = if hasHead: find_headtree_entry(ht, item.key) else: -1
        headIdx[i] = int32(hIdx)
        let scIdx = find_statcache_entry(cache, item.key)
        scIndices[i] = int32(scIdx)
        slots[i] = AddScanSlot(
            nativePtr: pending[i].native.cstring, nativeLen: int32(pending[i].native.len),
            hasStat: scIdx >= 0, scEntry: (if scIdx >= 0: cache.entries[scIdx].entry else: StatCacheEntry()),
            hasHeadEntry: hIdx >= 0,
            headModeByte: (if hIdx >= 0: ht.entries[hIdx].modeByte else: ModeByteRegular),
            headOidRaw: (if hIdx >= 0: ht.entries[hIdx].oidRaw else: default(array[32, uint8])),
            inIndexOrConflict: (index.len > 0 and index.hasKey(item.key)) or
                (conflictSet.len > 0 and item.key in conflictSet))
    parallel_precheck_add(slots, batch.objectsDir, cache.writtenSec, cache.writtenNsec)
    var coldIndices: seq[int] = @[]
    for i in 0 ..< pending.len:
        case slots[i].outcome
        of addCleanSkip:
            continue
        of addStatHit:
            let key = pending[i].key
            let hIdx = int(headIdx[i])
            if hasHead and key notin conflictSet and hIdx >= 0 and
                    slots[i].scEntry.oidRaw == ht.entries[hIdx].oidRaw and
                    slots[i].scEntry.modeByte == ht.entries[hIdx].modeByte:
                if index.hasKey(key): index.del(key)
            else:
                index[key] = IndexEntry(action: actionAdd,
                    oid: entry_oid_hex(slots[i].scEntry), mode: entry_mode(slots[i].scEntry))
        of addCold:
            coldIndices.add(i)
    let coldTasks = hash_cold_items(pending, slots, coldIndices, batch)
    for pos, t in coldTasks:
        if t.error.len > 0:
            echo t.error; failed = true; continue
        let idxPos = coldIndices[pos]
        record_stat_delta(statDeltas, forceSave, cache, int(scIndices[idxPos]),
            t.key, t.st, t.oid, t.mode)
        apply_staged_add(index, t.key, t.oid, t.mode, hasHead, ht, int(headIdx[idxPos]), conflictSet)
    serialize_and_write_index(index, repo)
    apply_statcache_deltas_and_save(repo, cache, statDeltas, forceWrite = forceSave)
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
    let ht = load_baseline_headtree(repo).ht
    let matcher = if has_clearing_file(repo): load_clearing_from(repo, tracked_keys_for_clearing(ht, index))
                  else: ClearingMatcher()
    let root = worktree_root(repo)
    let cache = load_statcache_sorted(repo)

    var stagedNew, stagedModified, stagedDeleted: seq[string] = @[]
    for path, entry in index.pairs:
        if entry.action == actionDelete: stagedDeleted.add(path)
        else:
            let hIdx = find_headtree_entry(ht, path)
            if hIdx < 0: stagedNew.add(path)
            else:
                var oidRaw: array[32, uint8]
                let ok = hex_to_raw32(entry.oid, oidRaw)
                if (not ok) or ht.entries[hIdx].oidRaw != oidRaw or
                        ht.entries[hIdx].modeByte != mode_to_byte(entry.mode):
                    stagedModified.add(path)

    var unstagedModified, untracked: seq[string] = @[]
    var hadError = false
    let walked = walk_worktree_entries(root, ".", proc(d: string): bool = should_prune_dir(matcher, d))
    for err in walked.errors:
        echo err; hadError = true
    var seenHead = newSeq[bool](ht.entries.len)
    var seenIndex = initHashSet[string]()
    var trackedWalkIdx = newSeqOfCap[int](walked.entries.len)
    var trackedHeadIdx = newSeqOfCap[int32](walked.entries.len)
    var trackedScIdx = newSeqOfCap[int32](walked.entries.len)
    var slots = newSeqOfCap[TrackedScanSlot](walked.entries.len)
    for wi, item in walked.entries:
        let path = item.key
        let hIdx = find_headtree_entry(ht, path)
        if hIdx >= 0: seenHead[hIdx] = true
        let inIndex = index.len > 0 and index.hasKey(path)
        if inIndex: seenIndex.incl(path)
        if path.len == 0 or path == "." or is_ignored(matcher, path, false): continue
        let isTracked = (inIndex and index[path].action != actionDelete) or ((not inIndex) and hIdx >= 0)
        if not isTracked:
            when defined(posix):
                if item.mode == modeRegular and access(item.native.cstring, R_OK) != 0:
                    echo "cannot read " & path & ": permission denied"
                    hadError = true; continue
            untracked.add(path); continue
        var tRaw: array[32, uint8]
        var tMode = ModeByteRegular
        var hasRaw = false
        if inIndex:
            let e = index[path]
            hasRaw = hex_to_raw32(e.oid, tRaw)
            tMode = mode_to_byte(e.mode)
        else:
            hasRaw = true
            tRaw = ht.entries[hIdx].oidRaw
            tMode = ht.entries[hIdx].modeByte
        let scIdx = find_statcache_entry(cache, path)
        trackedWalkIdx.add(wi)
        trackedHeadIdx.add(int32(hIdx))
        trackedScIdx.add(int32(scIdx))
        slots.add(TrackedScanSlot(
            pathPtr: walked.entries[wi].native.cstring, pathLen: int32(walked.entries[wi].native.len),
            dirIdx: -1'i32, hasTargetRaw: hasRaw, targetModeByte: tMode, targetOidRaw: tRaw,
            hasStat: scIdx >= 0, scEntry: (if scIdx >= 0: cache.entries[scIdx].entry else: StatCacheEntry()),
            outcome: scanNeedHash))
    parallel_scan_tracked(slots, "", useJoinRoot = false, cache.writtenSec, cache.writtenNsec)
    var statDeltas: seq[StatCacheDelta] = @[]
    var forceSave = false
    for si in 0 ..< slots.len:
        let outcome = slots[si].outcome
        if outcome == scanClean: continue
        let item = walked.entries[trackedWalkIdx[si]]
        let path = item.key
        if outcome == scanMissing:
            echo "cannot read " & path & ": file not found"; hadError = true; continue
        if outcome == scanDirtyStatHit:
            if not slots[si].hasTargetRaw and index.hasKey(path):
                let e = index[path]
                if e.oid == entry_oid_hex(slots[si].scEntry) and
                        normalize_mode(e.mode) == entry_mode(slots[si].scEntry):
                    continue
            unstagedModified.add(path); continue
        try:
            let h = hash_worktree_entry(item.native)
            record_stat_delta(statDeltas, forceSave, cache, int(trackedScIdx[si]),
                path, slots[si].st, h.oid, h.mode)
            if index.hasKey(path):
                let e = index[path]
                if e.oid != h.oid or normalize_mode(e.mode) != h.mode:
                    unstagedModified.add(path)
            else:
                let hIdx = int(trackedHeadIdx[si])
                var hRaw: array[32, uint8]
                let ok = hex_to_raw32(h.oid, hRaw)
                if (not ok) or ht.entries[hIdx].oidRaw != hRaw or
                        ht.entries[hIdx].modeByte != mode_to_byte(h.mode):
                    unstagedModified.add(path)
        except CatchableError as e:
            echo "cannot read " & path & ": " & e.msg; hadError = true

    var unstagedDeleted: seq[string] = @[]
    let useSeen = walked.errors.len == 0
    for i, e in ht.entries:
        if (if useSeen: seenHead[i] else: worktree_entry_exists(root, e.path)): continue
        if not (index.hasKey(e.path) and index[e.path].action == actionDelete):
            unstagedDeleted.add(e.path)
    for path, entry in index.pairs:
        if entry.action != actionAdd or find_headtree_entry(ht, path) >= 0: continue
        if not (if useSeen: path in seenIndex else: worktree_entry_exists(root, path)):
            unstagedDeleted.add(path)

    apply_statcache_deltas_and_save(repo, cache, statDeltas, forceWrite = forceSave)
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
