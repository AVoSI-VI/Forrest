import std/[algorithm, os, sets, strutils, tables]

import base, commitbase, data, stage
import ../lib/[clearing, filehasher, headcache, historystore, repopath, serializeinteractions, statcache, treestore]
import ../TYPEDEFS/[commitObj, indexObj]

proc fail(message: string) =
    echo message
    quit(QuitFailure)

proc fs(repo, key: string): string =
    worktree_file(worktree_root(repo), key)

proc head_state(repo: string, filters: seq[string] = @[]): tuple[hasHead: bool,
        tips, modes: Table[string, string]] =
    result.tips = initTable[string, string]()
    result.modes = initTable[string, string]()
    let oid = current_commit_oid(repo)
    if oid.len == 0:
        return
    let loaded = load_commit(oid, repo)
    if loaded.error.len > 0:
        fail(loaded.error)
    let st =
        if is_unscoped_filters(filters) and loaded.commit.treeOid.len > 0:
            headtree_to_tips_and_modes(load_or_build_headtree(repo, loaded.commit.treeOid))
        else:
            commit_tips_and_modes(repo, loaded.commit, filters)
    result.hasHead = true
    result.tips = st.tips
    result.modes = st.modes

proc legacy_map_if_unborn(repo: string, hasHead: bool): Table[string, seq[string]] =
    if hasHead:
        return initTable[string, seq[string]]()
    return_forrest_as_table(repo)

proc is_tracked_key(key: string, headTips: Table[string, string],
        objectMap: Table[string, seq[string]], deleted: HashSet[string],
        index: Table[string, IndexEntry]): bool =
    if index.hasKey(key):
        return index[key].action == actionAdd
    if headTips.hasKey(key):
        return true
    objectMap.hasKey(key) and key notin deleted

proc all_tracked_keys(headTips: Table[string, string],
        objectMap: Table[string, seq[string]], deleted: HashSet[string],
        index: Table[string, IndexEntry]): seq[string] =
    var seen = initHashSet[string](max(16, headTips.len + index.len))
    for k in headTips.keys():
        if not (index.hasKey(k) and index[k].action == actionDelete):
            seen.incl(k)
    for k in objectMap.keys():
        if k notin deleted and not (index.hasKey(k) and index[k].action == actionDelete):
            seen.incl(k)
    for k, entry in index.pairs:
        if entry.action == actionAdd:
            seen.incl(k)
    for k in seen:
        result.add(k)
    result.sort()

proc join_repo_key(baseKey, relSuffix: string): string =
    let cleanRel = relSuffix.replace('\\', '/').strip(chars = {'/'})
    if baseKey == "." or baseKey == "./":
        if cleanRel.len == 0:
            return "."
        return "./" & cleanRel
    if cleanRel.len == 0:
        return baseKey
    baseKey & "/" & cleanRel

proc relative_under(dirKey, fullKey: string): string =
    var d = dirKey.replace('\\', '/')
    var f = fullKey.replace('\\', '/')
    if d.startsWith("./"):
        d = d[2 .. ^1]
    if f.startsWith("./"):
        f = f[2 .. ^1]
    if d == "." or d.len == 0:
        return f
    if f == d:
        return ""
    if f.startsWith(d & "/"):
        return f[d.len + 1 .. ^1]
    ""

proc check_rm_safe(repo, key: string, cached: bool,
        headTips, headModes: Table[string, string],
        index: Table[string, IndexEntry], cache: var StatCache,
        dirCache: var Table[string, bool]): string =
    let root = worktree_root(repo)
    let inHead = headTips.hasKey(key)
    let headOid = if inHead: headTips[key] else: ""
    let headMode = if inHead: mode_of(headModes, key) else: ""
    let hasIdx = index.hasKey(key)
    let idxEntry = if hasIdx: index[key] else: IndexEntry()
    let idxMode = normalize_mode(idxEntry.mode)
    let native = fs(repo, key)
    var onDisk = false
    var diskOid = ""
    var diskMode = modeRegular
    if not cached_has_symlink_ancestor(root, key, dirCache):
        let st = lstat_entry(native)
        if st.ok and not st.isDir:
            onDisk = true
            let res = resolve_worktree_oid(cache, key, native, st)
            if res.error.len > 0:
                return res.error
            diskOid = res.oid
            diskMode = res.mode
    let idxDiffersHead = hasIdx and idxEntry.action == actionAdd and
        (idxEntry.oid != headOid or idxMode != headMode)
    if cached:
        if idxDiffersHead:
            if (not onDisk) or idxEntry.oid != diskOid or idxMode != diskMode:
                return "file has staged changes differing from HEAD and worktree: " & key & " (use --force)"
        return ""
    if not inHead:
        return "file has staged changes not in HEAD: " & key & " (use --force or --cached)"
    if idxDiffersHead:
        return "file has staged changes: " & key & " (use --force or --cached)"
    if onDisk and (diskOid != headOid or diskMode != headMode):
        return "file has local modifications: " & key & " (use --force or --cached)"
    ""

proc run_rm*(paths: seq[string], cached: bool = false, force: bool = false, recursive: bool = false) =
    discard recursive
    let repo = open_repo()
    if paths.len == 0:
        fail("requires a path")
    let root = worktree_root(repo)
    var normInputs: seq[string] = @[]
    var filters: seq[string] = @[]
    var hasDot = false
    for raw in paths:
        let classed = classify_repo_path(raw, root)
        if classed.kind == pathOutside:
            fail("path is outside the repository: " & raw)
        if classed.kind == pathInvalid:
            fail("path is invalid: " & raw)
        normInputs.add(classed.key)
        if classed.key == ".":
            hasDot = true
        else:
            filters.add(classed.key)
    let head = head_state(repo, if hasDot: @[] else: filters)
    let headTips = head.tips
    let objectMap = legacy_map_if_unborn(repo, head.hasHead)
    let deleted = if head.hasHead: initHashSet[string]() else: toHashSet(return_deleted(repo))
    var index = return_index_as_table(repo)
    let tracked = all_tracked_keys(headTips, objectMap, deleted, index)

    var targetSet = initHashSet[string]()
    for key in normInputs:
        var matched: seq[string] = @[]
        if key != "." and is_tracked_key(key, headTips, objectMap, deleted, index):
            matched.add(key)
        else:
            for k in tracked:
                if path_is_under(key, k):
                    matched.add(k)
        if matched.len == 0:
            fail("path did not match any tracked files: " & key)
        for k in matched:
            targetSet.incl(k)

    var targets: seq[string] = @[]
    for k in targetSet:
        targets.add(k)
    targets.sort()

    var cache = load_statcache(repo)
    var dirCache = initTable[string, bool]()
    if not force:
        for key in targets:
            let err = check_rm_safe(repo, key, cached, headTips, head.modes, index, cache, dirCache)
            if err.len > 0:
                if cache.dirty:
                    save_statcache(repo, cache)
                fail(err)

    for key in targets:
        if headTips.hasKey(key) or (objectMap.hasKey(key) and key notin deleted):
            stage.stage_delete(index, key)
        elif index.hasKey(key):
            index.del(key)
        if not cached:
            if worktree_entry_exists(root, key):
                let native = fs(repo, key)
                remove_worktree_entry(native)
                remove_empty_parents(root, native)
            remove_stat(cache, key)
        echo "rm '" & key & "'"
    serialize_and_write_index(index, repo)
    if cache.dirty:
        save_statcache(repo, cache)

proc run_mv*(args: seq[string], force: bool = false) =
    let repo = open_repo()
    if args.len < 2:
        fail("mv requires a source and destination")
    let root = worktree_root(repo)
    let head = head_state(repo)
    let headTips = head.tips
    let objectMap = legacy_map_if_unborn(repo, head.hasHead)
    let deletedSet = if head.hasHead: initHashSet[string]() else: toHashSet(return_deleted(repo))
    var index = return_index_as_table(repo)
    let tracked = all_tracked_keys(headTips, objectMap, deletedSet, index)

    let dstRaw = args[^1]
    let dstClassed = classify_repo_path(dstRaw, root)
    if dstClassed.kind == pathOutside:
        fail("path is outside the repository: " & dstRaw)
    if dstClassed.kind == pathInvalid:
        fail("path is invalid: " & dstRaw)
    let dstKey = dstClassed.key
    let dstNative = fs(repo, dstKey)
    let dstIsDir = (dstKey == ".") or is_real_dir(dstNative)
    if args.len > 2 and not dstIsDir:
        fail("destination must be an existing directory when moving multiple sources")

    var moves: seq[tuple[srcKey, dstKey: string]] = @[]
    var destSeen = initHashSet[string]()
    for i in 0 ..< args.len - 1:
        let srcRaw = args[i]
        let srcClassed = classify_repo_path(srcRaw, root)
        if srcClassed.kind == pathOutside:
            fail("path is outside the repository: " & srcRaw)
        if srcClassed.kind == pathInvalid or srcClassed.key == ".":
            fail("path is invalid: " & srcRaw)
        let srcKey = srcClassed.key
        let srcNative = fs(repo, srcKey)
        if is_real_dir(srcNative):
            let baseDst = if dstIsDir: join_repo_key(dstKey, extractFilename(srcNative)) else: dstKey
            var dirFiles: seq[string] = @[]
            for k in tracked:
                if path_is_under(srcKey, k):
                    dirFiles.add(k)
            if dirFiles.len == 0:
                fail("source directory has no tracked files: " & srcKey)
            for k in dirFiles:
                let suffix = relative_under(srcKey, k)
                let target = join_repo_key(baseDst, suffix)
                moves.add((k, target))
        else:
            if not entry_exists(srcNative):
                fail("source does not exist: " & srcKey)
            if not is_tracked_key(srcKey, headTips, objectMap, deletedSet, index):
                fail("source is not tracked: " & srcKey)
            let target = if dstIsDir: join_repo_key(dstKey, extractFilename(srcNative)) else: dstKey
            moves.add((srcKey, target))

    for item in moves:
        if item.srcKey == item.dstKey:
            fail("source and destination are the same: " & item.srcKey)
        let checkDst = classify_repo_path(fs(repo, item.dstKey), root)
        if checkDst.kind != pathOk or checkDst.key == ".":
            fail("invalid destination: " & item.dstKey)
        if item.dstKey in destSeen:
            fail("multiple sources target the same destination: " & item.dstKey)
        destSeen.incl(item.dstKey)
        let targetNative = fs(repo, item.dstKey)
        if is_real_dir(targetNative):
            fail("destination is a directory: " & item.dstKey)
        if entry_exists(targetNative) and not force:
            fail("destination already exists: " & item.dstKey & " (use --force to overwrite)")

    var cache = load_statcache(repo)
    var newDeleted: seq[string] = @[]
    for item in moves:
        let srcNative = fs(repo, item.srcKey)
        let targetNative = fs(repo, item.dstKey)
        let parent = parentDir(targetNative)
        if parent.len > 0:
            createDir(parent)
        if symlinkExists(srcNative):
            let linkTarget = read_symlink_target(srcNative)
            let err = base.write_worktree_entry(repo, item.dstKey, linkTarget, modeSymlink)
            if err.len > 0:
                fail(err)
            remove_worktree_entry(srcNative)
        else:
            if entry_exists(targetNative) and force:
                remove_worktree_entry(targetNative)
            moveFile(srcNative, targetNative)
        remove_empty_parents(root, srcNative)
        remove_stat(cache, item.srcKey)

        if headTips.hasKey(item.srcKey) or (objectMap.hasKey(item.srcKey) and item.srcKey notin deletedSet):
            stage.stage_delete(index, item.srcKey)
        elif index.hasKey(item.srcKey):
            index.del(item.srcKey)

        let hashed = data.hash_entry_object(targetNative, repo)
        if hashed.error.len > 0:
            fail(hashed.error)
        let newOid = hashed.oid
        index[item.dstKey] = IndexEntry(action: actionAdd, oid: newOid, mode: hashed.mode)
        record_stat(cache, item.dstKey, targetNative, newOid, hashed.mode)

        let srcTip = if headTips.hasKey(item.srcKey): headTips[item.srcKey] else: ""
        copy_path_history(repo, item.srcKey, item.dstKey, newOid, hashed.mode, srcTip)
        if not headTips.hasKey(item.dstKey):
            newDeleted.add(item.dstKey)
        echo "mv '" & item.srcKey & "' -> '" & item.dstKey & "'"

    update_deleted_incremental(repo, @[], newDeleted)
    serialize_and_write_index(index, repo)
    if cache.dirty:
        save_statcache(repo, cache)

type
    CleanTarget = object
        key: string
        native: string
        isDir: bool

proc filter_allows(filters: seq[string], key: string): bool =
    if filters.len == 0:
        return true
    for fk in filters:
        if path_is_under(fk, key):
            return true
    false

proc filter_descends(filters: seq[string], dirKey: string): bool =
    if filters.len == 0:
        return true
    for fk in filters:
        if path_is_under(fk, dirKey) or path_is_under(dirKey, fk):
            return true
    false

proc scan_clean_dir(nativeDir, dirKey: string, matcher: ClearingMatcher,
        trackedSet, trackedDirs: HashSet[string], filters: seq[string],
        dirs, ignored: bool, targets: var seq[CleanTarget]): bool =
    ## Returns true when `nativeDir` contains at least one entry that must stay.
    ## Never descends into directory symlinks (`pcLinkToDir`); treats them as leaf entries.
    var entries: seq[tuple[kind: PathComponent, path: string]] = @[]
    try:
        for kind, path in walkDir(nativeDir):
            entries.add((kind, path))
    except CatchableError:
        return true
    entries.sort(proc(a, b: tuple[kind: PathComponent, path: string]): int = cmp(a.path, b.path))

    var preserved = false
    for entry in entries:
        let baseName = extractFilename(entry.path)
        if baseName == ".Forrest" or baseName == ".git":
            preserved = true
            continue
        let key = if dirKey == ".": "./" & baseName else: dirKey & "/" & baseName
        if entry.kind == pcDir and not symlinkExists(entry.path):
            if (not ignored) and is_ignored(matcher, key, true):
                preserved = true
                continue
            let isTrackedDir = key in trackedDirs
            if not isTrackedDir:
                if not dirs:
                    preserved = true
                    continue
                if not filter_descends(filters, key):
                    preserved = true
                    continue
                if filter_allows(filters, key):
                    var subTargets: seq[CleanTarget] = @[]
                    let subPreserved = scan_clean_dir(entry.path, key, matcher,
                        trackedSet, trackedDirs, filters, dirs, ignored, subTargets)
                    if not subPreserved:
                        targets.add(CleanTarget(key: key & "/", native: entry.path, isDir: true))
                    else:
                        preserved = true
                        for t in subTargets:
                            targets.add(t)
                else:
                    preserved = true
                    discard scan_clean_dir(entry.path, key, matcher,
                        trackedSet, trackedDirs, filters, dirs, ignored, targets)
            else:
                preserved = true
                if filter_descends(filters, key):
                    discard scan_clean_dir(entry.path, key, matcher,
                        trackedSet, trackedDirs, filters, dirs, ignored, targets)
        else:
            if key in trackedSet:
                preserved = true
                continue
            if (not ignored) and is_ignored(matcher, key, false):
                preserved = true
                continue
            if not filter_allows(filters, key):
                preserved = true
                continue
            targets.add(CleanTarget(key: key, native: entry.path, isDir: false))
    preserved

proc run_clean*(paths: seq[string], dryRun: bool = false, force: bool = false,
        dirs: bool = false, ignored: bool = false) =
    if (not dryRun) and (not force):
        fail("clean requires --force or --dryRun")
    let repo = open_repo()
    let root = worktree_root(repo)
    let selected = user_path_keys(paths, root)
    if selected.error.len > 0:
        fail(selected.error)
    let head = head_state(repo)
    let objectMap = legacy_map_if_unborn(repo, head.hasHead)
    let deleted = if head.hasHead: initHashSet[string]() else: toHashSet(return_deleted(repo))
    let index = return_index_as_table(repo)
    let tracked = all_tracked_keys(head.tips, objectMap, deleted, index)
    var trackedSet = initHashSet[string](max(16, tracked.len))
    for k in tracked:
        trackedSet.incl(k)
    let matcher = load_clearing_from(repo, trackedSet)
    let trackedDirs = if matcher.trackedDirs.len > 0: matcher.trackedDirs else: build_tracked_dirs(trackedSet)

    var targets: seq[CleanTarget] = @[]
    discard scan_clean_dir(root, ".", matcher, trackedSet, trackedDirs,
        selected.keys, dirs, ignored, targets)
    targets.sort(proc(a, b: CleanTarget): int = cmp(a.key, b.key))

    for target in targets:
        if dryRun:
            echo "Would remove " & target.key
        else:
            if target.isDir:
                remove_dir_safe(target.native)
            else:
                remove_worktree_entry(target.native)
            echo "Removing " & target.key
