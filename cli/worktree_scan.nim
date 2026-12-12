import std/[algorithm, os, tables]

when defined(posix):
    import std/posix

when compileOption("threads"):
    import std/[atomics, cpuinfo, typedthreads, typetraits]

import ../TYPEDEFS/indexObj
import ../lib/[indexcodec, repopath, statcache]

const
    MaxStageWorkers* = 16
    ParallelMinTasks* = 5
    ParallelLstatMin* = 256
    ScanHexDigits = "0123456789abcdef"

type
    ScanOutcome* = enum
        scanClean, scanDirtyStatHit, scanNeedHash, scanMissing, scanBlocked

    AddScanOutcome* = enum
        addCleanSkip, addStatHit, addCold

    TrackedScanSlot* = object
        pathPtr*: cstring
        pathLen*: int32
        dirIdx*: int32
        hasTargetRaw*: bool
        targetModeByte*: uint8
        targetOidRaw*: array[32, uint8]
        hasStat*: bool
        scEntry*: StatCacheEntry
        st*: EntryStat
        outcome*: ScanOutcome

    AddScanSlot* = object
        nativePtr*: cstring
        nativeLen*: int32
        hasStat*: bool
        scEntry*: StatCacheEntry
        hasHeadEntry*: bool
        headModeByte*: uint8
        headOidRaw*: array[32, uint8]
        inIndexOrConflict*: bool
        st*: EntryStat
        outcome*: AddScanOutcome

    SymlinkAncestorMemo* = object
        worktree*: string
        lastParent: string
        lastBlocked: bool
        dirBlocked: Table[string, bool]

    DirAncestryTable* = object
        dirs*: seq[string]
        parentIdx*: seq[int32]
        dirMap: Table[string, int32]
        lastParent: string
        lastDirIdx: int32

    SortedIndexEntry* = object
        path*: string
        entry*: IndexEntry

proc effective_worker_count*(taskCount: int, maxWorkers: int = 0,
        minTasks: int = ParallelMinTasks): int =
    when compileOption("threads"):
        let threshold = if maxWorkers > 0: ParallelMinTasks else: minTasks
        if taskCount < threshold: return 1
        let cap = if maxWorkers > 0: min(maxWorkers, MaxStageWorkers)
                  else: clamp(countProcessors(), 1, MaxStageWorkers)
        min(max(1, cap), taskCount)
    else:
        discard taskCount; discard maxWorkers; discard minTasks
        1

proc sort_index_entries*(index: Table[string, IndexEntry]): seq[SortedIndexEntry] =
    result = newSeqOfCap[SortedIndexEntry](index.len)
    for path, entry in index.pairs:
        result.add(SortedIndexEntry(path: path, entry: entry))
    result.sort(proc(a, b: SortedIndexEntry): int = cmp(a.path, b.path))

proc cstr_to_str(p: cstring, n: int): string {.inline, gcsafe.} =
    if p.isNil or n <= 0: return ""
    result = newString(n)
    copyMem(addr result[0], cast[pointer](p), n)

proc lstat_full_cstr(path: cstring, pathLen: int): EntryStat {.inline, gcsafe.} =
    if path.isNil or pathLen <= 0: return EntryStat(ok: false)
    when defined(posix): lstat_cstr(path)
    else: lstat_entry(cstr_to_str(path, pathLen))

proc lstat_join_root(root: cstring, rootLen: int, rel: cstring, relLen: int): EntryStat {.gcsafe.} =
    ## Calls `lstat` on `root / rel` (stripping a leading `./`), using a stack
    ## buffer on POSIX for zero heap allocations on normal-length paths.
    if root.isNil or rootLen <= 0 or rel.isNil or relLen <= 0:
        return EntryStat(ok: false)
    let off = if relLen >= 2 and rel[0] == '.' and rel[1] == '/': 2 else: 0
    let rem = relLen - off
    if rem <= 0:
        return lstat_full_cstr(root, rootLen)
    let needsSep = root[rootLen - 1] != '/' and root[rootLen - 1] != '\\'
    let sepLen = if needsSep: 1 else: 0
    let total = rootLen + sepLen + rem
    when defined(posix):
        if total < 4096:
            var buf: array[4096, char]
            copyMem(addr buf[0], cast[pointer](root), rootLen)
            var pos = rootLen
            if needsSep: buf[pos] = '/'; inc pos
            copyMem(addr buf[pos], cast[pointer](cast[uint](rel) + uint(off)), rem)
            buf[pos + rem] = '\0'
            return lstat_cstr(cast[cstring](addr buf[0]))
        var joined = newString(total)
        copyMem(addr joined[0], cast[pointer](root), rootLen)
        var pos = rootLen
        if needsSep: joined[pos] = '/'; inc pos
        copyMem(addr joined[pos], cast[pointer](cast[uint](rel) + uint(off)), rem)
        lstat_cstr(joined.cstring)
    else:
        var joined = newString(total)
        copyMem(addr joined[0], cast[pointer](root), rootLen)
        var pos = rootLen
        if needsSep: joined[pos] = '\\'; inc pos
        for i in 0 ..< rem:
            let ch = rel[off + i]
            joined[pos + i] = if ch == '/': '\\' else: ch
        lstat_entry(joined)

proc write_hex_bytes(dst: ptr UncheckedArray[char], pos: var int,
        src: array[32, uint8], startByte, countBytes: int) {.inline, gcsafe.} =
    for i in startByte ..< startByte + countBytes:
        let b = src[i]
        dst[pos] = ScanHexDigits[int(b shr 4)]
        dst[pos + 1] = ScanHexDigits[int(b and 0x0f'u8)]
        pos += 2

when defined(posix):
    proc regular_or_link_exists_cstr(path: cstring): bool {.inline, gcsafe.} =
        var st: Stat
        stat(path, st) == 0 and not S_ISDIR(st.st_mode)

proc has_object_raw32_cstr*(objectsDir: cstring, objectsDirLen: int,
        oidRaw: array[32, uint8]): bool {.gcsafe.} =
    ## Checks `.Forrest/objects/<aa>/<62-hex>` (then legacy `objects/<64-hex>`)
    ## from a raw 32-byte OID without heap allocations on POSIX.
    if objectsDir.isNil or objectsDirLen <= 0:
        return false
    let needsSep = objectsDir[objectsDirLen - 1] != '/' and objectsDir[objectsDirLen - 1] != '\\'
    let sepLen = if needsSep: 1 else: 0
    when defined(posix):
        if objectsDirLen + sepLen + 65 < 512:
            var buf: array[512, char]
            let p = cast[ptr UncheckedArray[char]](addr buf[0])
            copyMem(addr buf[0], cast[pointer](objectsDir), objectsDirLen)
            var pos = objectsDirLen
            if needsSep: p[pos] = '/'; inc pos
            let hexStart = pos
            write_hex_bytes(p, pos, oidRaw, 0, 1)
            p[pos] = '/'; inc pos
            write_hex_bytes(p, pos, oidRaw, 1, 31)
            p[pos] = '\0'
            if regular_or_link_exists_cstr(cast[cstring](addr buf[0])):
                return true
            pos = hexStart
            write_hex_bytes(p, pos, oidRaw, 0, 32)
            p[pos] = '\0'
            return regular_or_link_exists_cstr(cast[cstring](addr buf[0]))
    let baseDir = cstr_to_str(objectsDir, objectsDirLen)
    let hex = raw32_to_hex(oidRaw)
    fileExists(baseDir / hex[0 .. 1] / hex[2 .. ^1]) or fileExists(baseDir / hex)

proc has_object_raw32*(objectsDir: string, oidRaw: array[32, uint8]): bool {.inline, gcsafe.} =
    objectsDir.len > 0 and has_object_raw32_cstr(objectsDir.cstring, objectsDir.len, oidRaw)

proc last_slash_pos(s: string): int {.inline, gcsafe.} =
    for i in countdown(s.len - 1, 0):
        if s[i] == '/' or s[i] == '\\': return i
    -1

proc needs_fallback_key*(key: string): bool {.inline, gcsafe.} =
    for i in 0 ..< key.len:
        let ch = key[i]
        if ch == '\\': return true
        if ch == '/' and i + 1 < key.len and (key[i + 1] == '/' or key[i + 1] == '.'): return true
    false

proc parent_slice_equals(key: string, slash: int, cached: string): bool {.inline, gcsafe.} =
    slash == cached.len and (slash == 0 or equalMem(unsafeAddr key[0], unsafeAddr cached[0], slash))

proc init_symlink_ancestor_memo*(worktree: string): SymlinkAncestorMemo =
    SymlinkAncestorMemo(worktree: worktree, dirBlocked: initTable[string, bool]())

proc is_blocked*(memo: var SymlinkAncestorMemo, key: string): bool =
    ## O(1) zero-allocation symlink-ancestor check across sorted sibling paths.
    if needs_fallback_key(key):
        return has_symlink_ancestor(memo.worktree, key)
    let slash = last_slash_pos(key)
    if slash <= 1: return false
    if parent_slice_equals(key, slash, memo.lastParent):
        return memo.lastBlocked
    let parentKey = key[0 ..< slash]
    if memo.dirBlocked.hasKey(parentKey):
        memo.lastParent = parentKey
        memo.lastBlocked = memo.dirBlocked[parentKey]
        return memo.lastBlocked
    let startPos = if parentKey.len >= 2 and parentKey[0] == '.' and parentKey[1] == '/': 2 else: 0
    var blocked = false
    var i = startPos
    while i < parentKey.len:
        var j = i
        while j < parentKey.len and parentKey[j] != '/': inc j
        let prefix = parentKey[0 ..< j]
        if memo.dirBlocked.hasKey(prefix):
            blocked = memo.dirBlocked[prefix]
        else:
            if not blocked:
                let st = lstat_join_root(memo.worktree.cstring, memo.worktree.len,
                    prefix.cstring, prefix.len)
                if st.ok and st.isSymlink: blocked = true
            memo.dirBlocked[prefix] = blocked
        i = j + 1
    memo.lastParent = parentKey
    memo.lastBlocked = blocked
    blocked

proc init_dir_ancestry*(): DirAncestryTable =
    DirAncestryTable(dirMap: initTable[string, int32](), lastDirIdx: -1'i32)

proc intern_parent*(t: var DirAncestryTable, key: string): int32 =
    ## Interns all ancestor directory prefixes of `key` in topological order
    ## (`parentIdx[i] < i`), hitting an O(1) zero-alloc path for sorted siblings.
    let slash = last_slash_pos(key)
    if slash <= 1: return -1'i32
    if parent_slice_equals(key, slash, t.lastParent):
        return t.lastDirIdx
    let parentKey = key[0 ..< slash]
    if t.dirMap.hasKey(parentKey):
        let idx = t.dirMap[parentKey]
        t.lastParent = parentKey; t.lastDirIdx = idx
        return idx
    let startPos = if parentKey.len >= 2 and parentKey[0] == '.' and parentKey[1] == '/': 2 else: 0
    var prevIdx = -1'i32
    var i = startPos
    while i < parentKey.len:
        var j = i
        while j < parentKey.len and parentKey[j] != '/': inc j
        let prefix = parentKey[0 ..< j]
        if t.dirMap.hasKey(prefix):
            prevIdx = t.dirMap[prefix]
        else:
            let nextIdx = int32(t.dirs.len)
            t.dirs.add(prefix)
            t.parentIdx.add(prevIdx)
            t.dirMap[prefix] = nextIdx
            prevIdx = nextIdx
        i = j + 1
    t.lastParent = parentKey; t.lastDirIdx = prevIdx
    prevIdx

proc eval_tracked_slot(slot: var TrackedScanSlot, root: cstring, rootLen: int,
        useJoinRoot: bool, writtenSec: int64, writtenNsec: int32) {.inline, gcsafe.} =
    if slot.outcome == scanBlocked: return
    let st = if useJoinRoot: lstat_join_root(root, rootLen, slot.pathPtr, int(slot.pathLen))
             else: lstat_full_cstr(slot.pathPtr, int(slot.pathLen))
    slot.st = st
    if not st.ok or st.isDir:
        slot.outcome = scanMissing
        return
    if slot.hasStat and (not is_racy_ts(writtenSec, writtenNsec, st)) and
            stat_entry_matches(slot.scEntry, st):
        if slot.hasTargetRaw and slot.scEntry.oidRaw == slot.targetOidRaw and
                slot.scEntry.modeByte == slot.targetModeByte:
            slot.outcome = scanClean
        else:
            slot.outcome = scanDirtyStatHit
    else:
        slot.outcome = scanNeedHash

proc eval_add_slot(slot: var AddScanSlot, objectsDir: cstring, objectsDirLen: int,
        writtenSec: int64, writtenNsec: int32) {.inline, gcsafe.} =
    let st = lstat_full_cstr(slot.nativePtr, int(slot.nativeLen))
    slot.st = st
    if slot.hasStat and (not is_racy_ts(writtenSec, writtenNsec, st)) and
            stat_entry_matches(slot.scEntry, st) and
            has_object_raw32_cstr(objectsDir, objectsDirLen, slot.scEntry.oidRaw):
        if slot.hasHeadEntry and (not slot.inIndexOrConflict) and
                slot.scEntry.oidRaw == slot.headOidRaw and
                slot.scEntry.modeByte == slot.headModeByte:
            slot.outcome = addCleanSkip
        else:
            slot.outcome = addStatHit
    else:
        slot.outcome = addCold

when compileOption("threads"):
    type
        DirCheckSlot = object
            relPtr: cstring
            relLen: int32
            isSymlink: bool

        DirWorkerArg = object
            slots: ptr UncheckedArray[DirCheckSlot]
            count: int
            nextIdx: ptr Atomic[int]
            chunkSize: int
            root: cstring
            rootLen: int

        TrackedWorkerArg = object
            slots: ptr UncheckedArray[TrackedScanSlot]
            count: int
            nextIdx: ptr Atomic[int]
            chunkSize: int
            root: cstring
            rootLen: int
            useJoinRoot: bool
            writtenSec: int64
            writtenNsec: int32

        AddWorkerArg = object
            slots: ptr UncheckedArray[AddScanSlot]
            count: int
            nextIdx: ptr Atomic[int]
            chunkSize: int
            objectsDir: cstring
            objectsDirLen: int
            writtenSec: int64
            writtenNsec: int32

    static:
        doAssert supportsCopyMem(DirCheckSlot)
        doAssert supportsCopyMem(DirWorkerArg)
        doAssert supportsCopyMem(TrackedScanSlot)
        doAssert supportsCopyMem(TrackedWorkerArg)
        doAssert supportsCopyMem(AddScanSlot)
        doAssert supportsCopyMem(AddWorkerArg)

    proc dir_worker_proc(arg: DirWorkerArg) {.thread, gcsafe.} =
        while true:
            let start = arg.nextIdx[].fetchAdd(arg.chunkSize)
            if start >= arg.count: break
            for i in start ..< min(start + arg.chunkSize, arg.count):
                let st = lstat_join_root(arg.root, arg.rootLen,
                    arg.slots[i].relPtr, int(arg.slots[i].relLen))
                arg.slots[i].isSymlink = st.ok and st.isSymlink

    proc tracked_worker_proc(arg: TrackedWorkerArg) {.thread, gcsafe.} =
        while true:
            let start = arg.nextIdx[].fetchAdd(arg.chunkSize)
            if start >= arg.count: break
            for i in start ..< min(start + arg.chunkSize, arg.count):
                eval_tracked_slot(arg.slots[i], arg.root, arg.rootLen,
                    arg.useJoinRoot, arg.writtenSec, arg.writtenNsec)

    proc add_worker_proc(arg: AddWorkerArg) {.thread, gcsafe.} =
        while true:
            let start = arg.nextIdx[].fetchAdd(arg.chunkSize)
            if start >= arg.count: break
            for i in start ..< min(start + arg.chunkSize, arg.count):
                eval_add_slot(arg.slots[i], arg.objectsDir, arg.objectsDirLen,
                    arg.writtenSec, arg.writtenNsec)

proc resolve_blocked_dirs*(t: DirAncestryTable, worktree: string,
        maxWorkers: int = 0): seq[bool] =
    ## Evaluates `isSymlink` across unique ancestor directories (in parallel when
    ## large) and propagates blocked flags top-down in O(D).
    let n = t.dirs.len
    if n == 0: return @[]
    var isLink = newSeq[bool](n)
    let workers = effective_worker_count(n, maxWorkers, ParallelLstatMin)
    let rootCstr = if worktree.len > 0: worktree.cstring else: nil
    when compileOption("threads"):
        if workers > 1:
            var slots = newSeq[DirCheckSlot](n)
            for i in 0 ..< n:
                slots[i] = DirCheckSlot(relPtr: t.dirs[i].cstring, relLen: int32(t.dirs[i].len))
            var nextIdx: Atomic[int]
            nextIdx.store(0)
            let chunkSize = clamp(n div (workers * 8), 16, 256)
            let slotsPtr = cast[ptr UncheckedArray[DirCheckSlot]](addr slots[0])
            var threads = newSeq[Thread[DirWorkerArg]](workers)
            for w in 0 ..< workers:
                createThread(threads[w], dir_worker_proc, DirWorkerArg(
                    slots: slotsPtr, count: n, nextIdx: addr nextIdx,
                    chunkSize: chunkSize, root: rootCstr, rootLen: worktree.len))
            joinThreads(threads)
            for i in 0 ..< n: isLink[i] = slots[i].isSymlink
        else:
            for i in 0 ..< n:
                let st = lstat_join_root(rootCstr, worktree.len, t.dirs[i].cstring, t.dirs[i].len)
                isLink[i] = st.ok and st.isSymlink
    else:
        for i in 0 ..< n:
            let st = lstat_join_root(rootCstr, worktree.len, t.dirs[i].cstring, t.dirs[i].len)
            isLink[i] = st.ok and st.isSymlink
    result = newSeq[bool](n)
    for i in 0 ..< n:
        let p = t.parentIdx[i]
        result[i] = isLink[i] or (p >= 0'i32 and result[p])

proc parallel_scan_tracked*(slots: var seq[TrackedScanSlot], worktree: string,
        useJoinRoot: bool, writtenSec: int64, writtenNsec: int32,
        maxWorkers: int = 0) =
    let n = slots.len
    if n == 0: return
    let rootCstr = if worktree.len > 0: worktree.cstring else: nil
    let workers = effective_worker_count(n, maxWorkers, ParallelLstatMin)
    when compileOption("threads"):
        if workers > 1:
            var nextIdx: Atomic[int]
            nextIdx.store(0)
            let chunkSize = clamp(n div (workers * 8), 16, 512)
            let slotsPtr = cast[ptr UncheckedArray[TrackedScanSlot]](addr slots[0])
            var threads = newSeq[Thread[TrackedWorkerArg]](workers)
            for w in 0 ..< workers:
                createThread(threads[w], tracked_worker_proc, TrackedWorkerArg(
                    slots: slotsPtr, count: n, nextIdx: addr nextIdx, chunkSize: chunkSize,
                    root: rootCstr, rootLen: worktree.len, useJoinRoot: useJoinRoot,
                    writtenSec: writtenSec, writtenNsec: writtenNsec))
            joinThreads(threads)
            return
    for i in 0 ..< n:
        eval_tracked_slot(slots[i], rootCstr, worktree.len, useJoinRoot, writtenSec, writtenNsec)

proc parallel_precheck_add*(slots: var seq[AddScanSlot], objectsDir: string,
        writtenSec: int64, writtenNsec: int32, maxWorkers: int = 0) =
    let n = slots.len
    if n == 0: return
    let objCstr = if objectsDir.len > 0: objectsDir.cstring else: nil
    let workers = effective_worker_count(n, maxWorkers, ParallelLstatMin)
    when compileOption("threads"):
        if workers > 1:
            var nextIdx: Atomic[int]
            nextIdx.store(0)
            let chunkSize = clamp(n div (workers * 8), 16, 512)
            let slotsPtr = cast[ptr UncheckedArray[AddScanSlot]](addr slots[0])
            var threads = newSeq[Thread[AddWorkerArg]](workers)
            for w in 0 ..< workers:
                createThread(threads[w], add_worker_proc, AddWorkerArg(
                    slots: slotsPtr, count: n, nextIdx: addr nextIdx, chunkSize: chunkSize,
                    objectsDir: objCstr, objectsDirLen: objectsDir.len,
                    writtenSec: writtenSec, writtenNsec: writtenNsec))
            joinThreads(threads)
            return
    for i in 0 ..< n:
        eval_add_slot(slots[i], objCstr, objectsDir.len, writtenSec, writtenNsec)
