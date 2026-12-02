import std/[algorithm, os, sets, strutils, tables]

import commitbase, data, stage
import ../lib/[clearing, filehasher, repopath, serializeinteractions]
import ../TYPEDEFS/indexObj

proc fail(message: string) =
    echo message
    quit(QuitFailure)

proc fs(repo, key: string): string =
    worktree_file(worktree_root(repo), key)

proc head_tips(repo: string): Table[string, string] =
    result = initTable[string, string]()
    let oid = current_commit_oid(repo)
    if oid.len == 0:
        return
    let loaded = load_commit(oid, repo)
    if loaded.error.len > 0:
        fail(loaded.error)
    for path, history in loaded.commit.commitContent.pairs:
        if history.len > 0:
            result[path] = history[^1]

proc is_tracked_key(key: string, headTips: Table[string, string],
        objectMap: Table[string, seq[string]], deleted: seq[string],
        index: Table[string, IndexEntry]): bool =
    if index.hasKey(key):
        return index[key].action == actionAdd
    if headTips.hasKey(key):
        return true
    objectMap.hasKey(key) and key notin deleted

proc all_tracked_keys(headTips: Table[string, string],
        objectMap: Table[string, seq[string]], deleted: seq[string],
        index: Table[string, IndexEntry]): seq[string] =
    var seen = initHashSet[string]()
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

proc remove_empty_parents(worktree, filePath: string) =
    let root = canonical_path(worktree)
    var dir = parentDir(canonical_path(filePath))
    while dir.len > 0 and dir != root and isRelativeTo(dir, root):
        if not dirExists(dir):
            break
        var hasEntry = false
        for kind, path in walkDir(dir):
            discard kind
            discard path
            hasEntry = true
            break
        if hasEntry:
            break
        try:
            removeDir(dir)
        except CatchableError:
            break
        dir = parentDir(dir)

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

proc check_rm_safe(repo, key: string, cached: bool, headTips: Table[string, string],
        index: Table[string, IndexEntry]): string =
    let inHead = headTips.hasKey(key)
    let headOid = if inHead: headTips[key] else: ""
    let hasIdx = index.hasKey(key)
    let idxEntry = if hasIdx: index[key] else: IndexEntry()
    let native = fs(repo, key)
    let onDisk = native.len > 0 and fileExists(native)
    let diskOid = if onDisk: hash_file_contents_for_OID(native) else: ""
    if cached:
        if hasIdx and idxEntry.action == actionAdd and idxEntry.oid != headOid:
            if (not onDisk) or idxEntry.oid != diskOid:
                return "file has staged changes differing from HEAD and worktree: " & key & " (use --force)"
        return ""
    if not inHead:
        return "file has staged changes not in HEAD: " & key & " (use --force or --cached)"
    if hasIdx and idxEntry.action == actionAdd and idxEntry.oid != headOid:
        return "file has staged changes: " & key & " (use --force or --cached)"
    if onDisk and diskOid != headOid:
        return "file has local modifications: " & key & " (use --force or --cached)"
    ""

proc run_rm*(paths: seq[string], cached: bool = false, force: bool = false, recursive: bool = false) =
    discard recursive
    let repo = open_repo()
    if paths.len == 0:
        fail("requires a path")
    let root = worktree_root(repo)
    let headTips = head_tips(repo)
    let objectMap = return_forrest_as_table(repo)
    let deleted = return_deleted(repo)
    var index = return_index_as_table(repo)
    let tracked = all_tracked_keys(headTips, objectMap, deleted, index)

    var targetSet = initHashSet[string]()
    for raw in paths:
        let classed = classify_repo_path(raw, root)
        if classed.kind == pathOutside:
            fail("path is outside the repository: " & raw)
        if classed.kind == pathInvalid:
            fail("path is invalid: " & raw)
        let key = classed.key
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

    if not force:
        for key in targets:
            let err = check_rm_safe(repo, key, cached, headTips, index)
            if err.len > 0:
                fail(err)

    for key in targets:
        if headTips.hasKey(key) or (objectMap.hasKey(key) and key notin deleted):
            stage.stage_delete(index, key)
        elif index.hasKey(key):
            index.del(key)
        if not cached:
            let native = fs(repo, key)
            if native.len > 0 and fileExists(native):
                removeFile(native)
                remove_empty_parents(root, native)
        echo "rm '" & key & "'"
    serialize_and_write_index(index, repo)

proc run_mv*(args: seq[string], force: bool = false) =
    let repo = open_repo()
    if args.len < 2:
        fail("mv requires a source and destination")
    let root = worktree_root(repo)
    let headTips = head_tips(repo)
    var objectMap = return_forrest_as_table(repo)
    var deleted = return_deleted(repo)
    var index = return_index_as_table(repo)
    let tracked = all_tracked_keys(headTips, objectMap, deleted, index)

    let dstRaw = args[^1]
    let dstClassed = classify_repo_path(dstRaw, root)
    if dstClassed.kind == pathOutside:
        fail("path is outside the repository: " & dstRaw)
    if dstClassed.kind == pathInvalid:
        fail("path is invalid: " & dstRaw)
    let dstKey = dstClassed.key
    let dstNative = fs(repo, dstKey)
    let dstIsDir = (dstKey == ".") or dirExists(dstNative)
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
        if dirExists(srcNative):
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
            if not fileExists(srcNative):
                fail("source does not exist: " & srcKey)
            if not is_tracked_key(srcKey, headTips, objectMap, deleted, index):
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
        if dirExists(targetNative):
            fail("destination is a directory: " & item.dstKey)
        if fileExists(targetNative) and not force:
            fail("destination already exists: " & item.dstKey & " (use --force to overwrite)")

    for item in moves:
        let srcNative = fs(repo, item.srcKey)
        let targetNative = fs(repo, item.dstKey)
        let parent = parentDir(targetNative)
        if parent.len > 0:
            createDir(parent)
        if fileExists(targetNative) and force:
            removeFile(targetNative)
        moveFile(srcNative, targetNative)
        remove_empty_parents(root, srcNative)

        if headTips.hasKey(item.srcKey) or (objectMap.hasKey(item.srcKey) and item.srcKey notin deleted):
            stage.stage_delete(index, item.srcKey)
        elif index.hasKey(item.srcKey):
            index.del(item.srcKey)

        let newOid = data.hash_object(targetNative, repo)
        index[item.dstKey] = IndexEntry(action: actionAdd, oid: newOid)

        var chain: seq[string] = @[]
        if objectMap.hasKey(item.srcKey):
            chain = objectMap[item.srcKey]
        elif headTips.hasKey(item.srcKey):
            chain = @[headTips[item.srcKey]]
        if chain.len == 0 or chain[^1] != newOid:
            chain.add(newOid)
        let dstWasTracked = objectMap.hasKey(item.dstKey) and item.dstKey notin deleted
        objectMap[item.dstKey] = chain
        if (not dstWasTracked) and item.dstKey notin deleted:
            deleted.add(item.dstKey)
        echo "mv '" & item.srcKey & "' -> '" & item.dstKey & "'"

    serialize_and_write_forrest(objectMap, repo)
    serialize_and_write_deleted(deleted, repo)
    serialize_and_write_index(index, repo)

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

proc build_tracked_dirs(tracked: seq[string]): HashSet[string] =
    result = initHashSet[string]()
    result.incl(".")
    for key in tracked:
        var cur = key.replace('\\', '/')
        if cur.startsWith("./"):
            cur = cur[2 .. ^1]
        let parts = cur.split('/')
        var prefix = ""
        for i in 0 ..< parts.len - 1:
            prefix = if prefix.len == 0: parts[i] else: prefix & "/" & parts[i]
            result.incl("./" & prefix)

proc scan_clean_dir(nativeDir, root: string, matcher: ClearingMatcher,
        trackedSet, trackedDirs: HashSet[string], filters: seq[string],
        dirs, ignored: bool, targets: var seq[CleanTarget]): bool =
    ## Returns true when `nativeDir` contains at least one entry that must stay.
    var entries: seq[tuple[kind: PathComponent, path: string]] = @[]
    for kind, path in walkDir(nativeDir):
        entries.add((kind, path))
    entries.sort(proc(a, b: tuple[kind: PathComponent, path: string]): int = cmp(a.path, b.path))

    var preserved = false
    for entry in entries:
        let base = extractFilename(entry.path)
        if base == ".Forrest" or base == ".git":
            preserved = true
            continue
        let key = normalize_repo_path(entry.path, root)
        if key.len == 0 or key == ".":
            preserved = true
            continue
        if entry.kind == pcDir:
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
                    let subPreserved = scan_clean_dir(entry.path, root, matcher,
                        trackedSet, trackedDirs, filters, dirs, ignored, subTargets)
                    if not subPreserved:
                        targets.add(CleanTarget(key: key & "/", native: entry.path, isDir: true))
                    else:
                        preserved = true
                        for t in subTargets:
                            targets.add(t)
                else:
                    preserved = true
                    discard scan_clean_dir(entry.path, root, matcher,
                        trackedSet, trackedDirs, filters, dirs, ignored, targets)
            else:
                preserved = true
                if filter_descends(filters, key):
                    discard scan_clean_dir(entry.path, root, matcher,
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
    let headTips = head_tips(repo)
    let objectMap = return_forrest_as_table(repo)
    let deleted = return_deleted(repo)
    let index = return_index_as_table(repo)
    let tracked = all_tracked_keys(headTips, objectMap, deleted, index)
    var trackedSet = initHashSet[string]()
    for k in tracked:
        trackedSet.incl(k)
    let trackedDirs = build_tracked_dirs(tracked)
    let matcher = load_clearing(repo)

    var targets: seq[CleanTarget] = @[]
    discard scan_clean_dir(root, root, matcher, trackedSet, trackedDirs,
        selected.keys, dirs, ignored, targets)
    targets.sort(proc(a, b: CleanTarget): int = cmp(a.key, b.key))

    for target in targets:
        if dryRun:
            echo "Would remove " & target.key
        else:
            if target.isDir:
                removeDir(target.native)
            else:
                removeFile(target.native)
            echo "Removing " & target.key
