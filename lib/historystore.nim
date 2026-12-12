import std/[algorithm, os, sets, strutils, tables]

when compileOption("threads"):
    import std/[atomics, cpuinfo, typedthreads, typetraits]

import jsony

import ../TYPEDEFS/[commitObj, indexObj]
import filehasher, indexcodec, objectcodec, repopath, serializeinteractions, treestore

const
    HistoryParallelMinOps* = 64
    MaxHistoryWorkers* = 16
    HistoryWorkerErrMax = 256

type
    HistoryShard* = object
        path*: string
        oids*, modes*: seq[string]

    HistoryWriteOp* = object
        pathKey*, shardOid*, newOid*, newMode*, prevOid*, prevMode*: string
        isDelete*, forceWrite*: bool

    HistoryWriteBatch* = object
        repoDir*, historiesDir*: string
        ensuredShards*: set[uint8]
        legacyExists*: bool
        legacyMap: Table[string, seq[string]]
        pid*: int
        ops*: seq[HistoryWriteOp]

proc history_shard_oid*(pathKey: string): string {.gcsafe.} =
    hash_contents_for_OID("path:" & pathKey)

proc history_shard_path*(repoDir, pathKey: string): string {.gcsafe.} =
    let h = history_shard_oid(pathKey)
    resolve_repo_dir(repoDir) / "histories" / h[0 .. 1] / h[2 .. ^1]

proc read_history_shard_at(dest, pathKey: string): tuple[found: bool, shard: HistoryShard] {.gcsafe.} =
    if not fileExists(dest):
        return (false, HistoryShard())
    try:
        let raw = readFile(dest).strip()
        if raw.len == 0:
            return (false, HistoryShard())
        let parsed = raw.fromJson(HistoryShard)
        if parsed.path.len > 0 and parsed.path != pathKey:
            return (false, HistoryShard())
        (true, parsed)
    except CatchableError:
        (false, HistoryShard())

proc read_history_shard*(repoDir, pathKey: string): tuple[found: bool, shard: HistoryShard] {.gcsafe.} =
    read_history_shard_at(history_shard_path(repoDir, pathKey), pathKey)

proc write_history_shard*(repoDir, pathKey: string, oids: seq[string],
        modes: seq[string] = @[]) {.gcsafe.} =
    let rec = HistoryShard(path: pathKey, oids: oids, modes: modes)
    write_file_atomic(history_shard_path(repoDir, pathKey), rec.toJson() & "\n")

proc write_shard_atomic_direct(dest, payload: string, pid, workerId, seqNo: int) {.gcsafe.} =
    ## Atomically replaces a mutable history shard assuming its shard directory already exists.
    let tmp = dest & ".tmp." & $pid & "." & $workerId & "." & $seqNo
    try:
        writeFile(tmp, payload)
        moveFile(tmp, dest)
    except CatchableError:
        if fileExists(tmp):
            try: removeFile(tmp)
            except CatchableError: discard
        raise

proc legacy_forrest_path*(repoDir: string): string {.gcsafe.} =
    resolve_repo_dir(repoDir) / "serialized" / "Forrest.json"

proc has_any_history_source*(repoDir: string): bool {.gcsafe.} =
    ## True when either legacy `serialized/Forrest.json` or any file under `.Forrest/histories/` exists.
    let dir = resolve_repo_dir(repoDir)
    if fileExists(legacy_forrest_path(dir)):
        return true
    let histDir = dir / "histories"
    if not dirExists(histDir):
        return false
    for kind, path in walkDir(histDir):
        if kind == pcFile: return true
        if kind == pcDir:
            for subKind, _ in walkDir(path):
                if subKind == pcFile: return true
    false

proc legacy_path_history(repoDir, pathKey: string): seq[string] {.gcsafe.} =
    if not fileExists(legacy_forrest_path(repoDir)):
        return @[]
    let m = return_forrest_as_table(repoDir)
    if m.hasKey(pathKey): m[pathKey] else: @[]

proc get_path_history*(repoDir, pathKey: string, tipOid: string = ""): seq[string] {.gcsafe.} =
    ## Reads ordered OID history for `pathKey` from `.Forrest/histories/`, falling back
    ## to legacy `serialized/Forrest.json`, then `tipOid` or `HEAD`'s Merkle tree (lazy 1-rev).
    let dir = resolve_repo_dir(repoDir)
    let sh = read_history_shard(dir, pathKey)
    if sh.found and sh.shard.oids.len > 0:
        return sh.shard.oids
    let legacy = legacy_path_history(dir, pathKey)
    if legacy.len > 0:
        return legacy
    if tipOid.len > 0:
        return @[tipOid]
    let head = load_head_commit_raw(dir)
    if head.ok:
        let found = lookup_commit_entry(dir, head.commit, pathKey)
        if found.found and found.oid.len > 0:
            return @[found.oid]
    @[]

proc get_path_history_at_commit*(repoDir: string, c: COMMIT, pathKey,
        tipOid: string): seq[string] {.gcsafe.} =
    ## Returns the OID history for `pathKey` up to `tipOid` at commit `c` so viewing an
    ## older ref never leaks future revisions from `HEAD`.
    let dir = resolve_repo_dir(repoDir)
    var hist: seq[string] = @[]
    if c.treeOid.len == 0 and c.commitContent.hasKey(pathKey) and c.commitContent[pathKey].len > 0:
        hist = c.commitContent[pathKey]
    else:
        let sh = read_history_shard(dir, pathKey)
        hist = if sh.found and sh.shard.oids.len > 0: sh.shard.oids
               else: legacy_path_history(dir, pathKey)
    if tipOid.len == 0:
        return hist
    if hist.len == 0:
        return @[tipOid]
    for i in countdown(hist.high, 0):
        if hist[i] == tipOid:
            return hist[0 .. i]
    @[tipOid]

proc get_path_history_len*(repoDir, pathKey, tipOid: string): int {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    let sh = read_history_shard(dir, pathKey)
    if sh.found and sh.shard.oids.len > 0:
        return sh.shard.oids.len
    if fileExists(legacy_forrest_path(dir)):
        let legacy = legacy_path_history(dir, pathKey)
        if legacy.len > 0:
            return legacy.len
    if tipOid.len > 0: 1 else: 0

proc apply_history_op_direct(dest, pathKey, newOid, newMode, prevOid, prevMode: string,
        isDelete, forceWrite: bool, legacyOids: seq[string],
        pid, workerId, seqNo: int) {.gcsafe.} =
    let sh = read_history_shard_at(dest, pathKey)
    if isDelete:
        if prevOid.len == 0 or (sh.found and sh.shard.oids.len > 0):
            return
        let rec = if legacyOids.len > 0: HistoryShard(path: pathKey, oids: legacyOids, modes: @[])
                  else: HistoryShard(path: pathKey, oids: @[prevOid], modes: @[normalize_mode(prevMode)])
        write_shard_atomic_direct(dest, rec.toJson() & "\n", pid, workerId, seqNo)
        return
    if newOid.len == 0:
        return
    let normNewMode = normalize_mode(newMode)
    if sh.found and sh.shard.oids.len > 0:
        var oids = sh.shard.oids
        var modes = sh.shard.modes
        if oids[^1] != newOid:
            oids.add(newOid)
            if modes.len == oids.len - 1:
                modes.add(normNewMode)
            write_shard_atomic_direct(dest,
                HistoryShard(path: pathKey, oids: oids, modes: modes).toJson() & "\n",
                pid, workerId, seqNo)
        return
    if legacyOids.len > 0:
        var oids = legacyOids
        if oids[^1] != newOid:
            oids.add(newOid)
        write_shard_atomic_direct(dest,
            HistoryShard(path: pathKey, oids: oids, modes: @[]).toJson() & "\n",
            pid, workerId, seqNo)
        return
    if prevOid.len > 0 and prevOid != newOid:
        write_shard_atomic_direct(dest,
            HistoryShard(path: pathKey, oids: @[prevOid, newOid],
                modes: @[normalize_mode(prevMode), normNewMode]).toJson() & "\n",
            pid, workerId, seqNo)
        return
    if forceWrite:
        write_shard_atomic_direct(dest,
            HistoryShard(path: pathKey, oids: @[newOid], modes: @[normNewMode]).toJson() & "\n",
            pid, workerId, seqNo)

proc run_single_history_op(repoDir, pathKey, newOid, newMode, prevOid, prevMode: string,
        isDelete, forceWrite: bool) {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    let dest = history_shard_path(dir, pathKey)
    createDir(parentDir(dest))
    apply_history_op_direct(dest, pathKey, newOid, newMode, prevOid, prevMode,
        isDelete, forceWrite, legacy_path_history(dir, pathKey),
        getCurrentProcessId(), 0, next_tmp_seq())

proc append_path_history*(repoDir, pathKey, newOid: string, newMode: string = modeRegular,
        prevOid: string = "", prevMode: string = modeRegular,
        forceWrite: bool = false) {.gcsafe.} =
    ## Lazily materializes `.Forrest/histories/<aa>/<62-hex>` when a path reaches 2+
    ## revisions, already has a shard/legacy entry, or `forceWrite` is true.
    if newOid.len > 0:
        run_single_history_op(repoDir, pathKey, newOid, newMode, prevOid, prevMode, false, forceWrite)

proc preserve_deleted_history*(repoDir, pathKey, prevOid: string,
        prevMode: string = modeRegular) {.gcsafe.} =
    ## Materializes a shard for a deleted path so `show_oid_history` / `roll_back_file`
    ## retain its prior OID after it leaves `HEAD`'s Merkle tree.
    if prevOid.len > 0:
        run_single_history_op(repoDir, pathKey, "", "", prevOid, prevMode, true, false)

proc init_history_write_batch*(repoDir: string): HistoryWriteBatch =
    let dir = resolve_repo_dir(repoDir)
    let legExists = fileExists(legacy_forrest_path(dir))
    HistoryWriteBatch(
        repoDir: dir, historiesDir: dir / "histories", ensuredShards: {},
        legacyExists: legExists,
        legacyMap: if legExists: return_forrest_as_table(dir) else: initTable[string, seq[string]](),
        pid: getCurrentProcessId(), ops: @[])

proc queue_history_append*(batch: var HistoryWriteBatch, pathKey, newOid: string,
        newMode: string = modeRegular, prevOid: string = "", prevMode: string = modeRegular,
        forceWrite: bool = false) =
    if newOid.len > 0:
        batch.ops.add(HistoryWriteOp(
            pathKey: pathKey, newOid: newOid, newMode: normalize_mode(newMode),
            prevOid: prevOid, prevMode: normalize_mode(prevMode),
            isDelete: false, forceWrite: forceWrite))

proc queue_history_preserve_deleted*(batch: var HistoryWriteBatch, pathKey, prevOid: string,
        prevMode: string = modeRegular) =
    if prevOid.len > 0:
        batch.ops.add(HistoryWriteOp(
            pathKey: pathKey, prevOid: prevOid, prevMode: normalize_mode(prevMode),
            isDelete: true, forceWrite: false))

proc ensure_history_shard(batch: var HistoryWriteBatch, shardOid: string) =
    let sb = oid_shard_byte(shardOid)
    if sb >= 0:
        let b = uint8(sb)
        if b notin batch.ensuredShards:
            createDir(batch.historiesDir / shardOid[0 .. 1])
            batch.ensuredShards.incl(b)
    else:
        createDir(batch.historiesDir)

when compileOption("threads"):
    type
        # Pure POD slot (no Nim string/seq/ref) so worker-allocated strings stay
        # strictly on each worker's thread-local allocator under --mm:orc.
        HistoryWorkerSlot = object
            pathKey, shardOid, newOid, newMode, prevOid, prevMode: cstring
            isDelete, forceWrite: bool
            errLen: uint16
            errBuf: array[HistoryWorkerErrMax, char]

        HistoryWorkerArg = object
            slots: ptr UncheckedArray[HistoryWorkerSlot]
            opCount, chunkSize, pid, workerId: int
            nextIdx: ptr Atomic[int]
            historiesDir: cstring

    static:
        doAssert supportsCopyMem(HistoryWorkerSlot)
        doAssert supportsCopyMem(HistoryWorkerArg)

    proc copy_err_fixed(dst: var array[HistoryWorkerErrMax, char], src: string): uint16 {.inline, gcsafe.} =
        let n = min(src.len, HistoryWorkerErrMax)
        if n > 0: copyMem(addr dst[0], unsafeAddr src[0], n)
        uint16(n)

    proc read_err_fixed(src: array[HistoryWorkerErrMax, char], n: int): string {.inline.} =
        if n <= 0: return ""
        result = newString(n)
        copyMem(addr result[0], unsafeAddr src[0], n)

    proc history_worker_proc(arg: HistoryWorkerArg) {.thread, gcsafe.} =
        let histDir = $arg.historiesDir
        var localSeq = 0
        while true:
            let start = arg.nextIdx[].fetchAdd(arg.chunkSize)
            if start >= arg.opCount:
                break
            let stop = min(start + arg.chunkSize, arg.opCount)
            for pos in start ..< stop:
                inc localSeq
                let slot = addr arg.slots[pos]
                try:
                    let h = $slot.shardOid
                    let dest = histDir / h[0 .. 1] / h[2 .. ^1]
                    apply_history_op_direct(dest, $slot.pathKey, $slot.newOid, $slot.newMode,
                        $slot.prevOid, $slot.prevMode, slot.isDelete, slot.forceWrite,
                        @[], arg.pid, arg.workerId, localSeq)
                except CatchableError as e:
                    slot.errLen = copy_err_fixed(slot.errBuf, e.msg)

proc history_worker_count(opCount: int, maxWorkers: int = 0): int =
    when compileOption("threads"):
        if opCount < HistoryParallelMinOps:
            return 1
        let cap = if maxWorkers > 0: min(maxWorkers, MaxHistoryWorkers)
                  else: clamp(countProcessors(), 1, MaxHistoryWorkers)
        min(max(1, cap), opCount)
    else:
        discard opCount; discard maxWorkers; 1

proc has_duplicate_paths(ops: seq[HistoryWriteOp]): bool =
    var seen = initHashSet[string](max(16, ops.len))
    for op in ops:
        if op.pathKey in seen: return true
        seen.incl(op.pathKey)
    false

proc flush_history_batch*(batch: var HistoryWriteBatch, maxWorkers: int = 0) =
    if batch.ops.len == 0:
        return
    for i in 0 ..< batch.ops.len:
        let h = history_shard_oid(batch.ops[i].pathKey)
        batch.ops[i].shardOid = h
        ensure_history_shard(batch, h)

    let useParallel = (not batch.legacyExists) and
        batch.ops.len >= HistoryParallelMinOps and
        (not has_duplicate_paths(batch.ops))
    let workers = if useParallel: history_worker_count(batch.ops.len, maxWorkers) else: 1

    when compileOption("threads"):
        if workers > 1:
            var slots = newSeq[HistoryWorkerSlot](batch.ops.len)
            for i in 0 ..< batch.ops.len:
                slots[i] = HistoryWorkerSlot(
                    pathKey: batch.ops[i].pathKey.cstring, shardOid: batch.ops[i].shardOid.cstring,
                    newOid: batch.ops[i].newOid.cstring, newMode: batch.ops[i].newMode.cstring,
                    prevOid: batch.ops[i].prevOid.cstring, prevMode: batch.ops[i].prevMode.cstring,
                    isDelete: batch.ops[i].isDelete, forceWrite: batch.ops[i].forceWrite)
            var nextIdx: Atomic[int]
            nextIdx.store(0)
            let chunkSize = clamp(batch.ops.len div (workers * 4), 1, 32)
            let slotsPtr = cast[ptr UncheckedArray[HistoryWorkerSlot]](addr slots[0])
            let histDirCstr = batch.historiesDir.cstring
            var threads = newSeq[Thread[HistoryWorkerArg]](workers)
            for w in 0 ..< workers:
                createThread(threads[w], history_worker_proc, HistoryWorkerArg(
                    slots: slotsPtr, opCount: batch.ops.len, chunkSize: chunkSize,
                    pid: batch.pid, workerId: w + 1, nextIdx: addr nextIdx,
                    historiesDir: histDirCstr))
            joinThreads(threads)
            for i in 0 ..< slots.len:
                if slots[i].errLen > 0'u16:
                    let msg = read_err_fixed(slots[i].errBuf, int(slots[i].errLen))
                    batch.ops.setLen(0)
                    raise newException(IOError, msg)
            batch.ops.setLen(0)
            return

    for op in batch.ops:
        let dest = batch.historiesDir / op.shardOid[0 .. 1] / op.shardOid[2 .. ^1]
        let legacyOids = if batch.legacyExists and batch.legacyMap.hasKey(op.pathKey):
            batch.legacyMap[op.pathKey] else: @[]
        apply_history_op_direct(dest, op.pathKey, op.newOid, op.newMode,
            op.prevOid, op.prevMode, op.isDelete, op.forceWrite,
            legacyOids, batch.pid, 0, next_tmp_seq())
    batch.ops.setLen(0)

proc copy_path_history*(repoDir, srcKey, dstKey, newOid: string,
        newMode: string = modeRegular, srcTipOid: string = "") {.gcsafe.} =
    ## Copies `srcKey`'s OID history chain to `dstKey` (used by `Forrest mv`).
    let dir = resolve_repo_dir(repoDir)
    var chain = get_path_history(dir, srcKey, srcTipOid)
    if newOid.len > 0 and (chain.len == 0 or chain[^1] != newOid):
        chain.add(newOid)
    if chain.len > 0:
        write_history_shard(dir, dstKey, chain)

proc merge_v1_histories_to_shards*(repoDir: string,
        snapshot: Table[string, seq[string]]) {.gcsafe.} =
    ## Persists multi-revision v1 `commitContent` histories into sharded history files.
    let dir = resolve_repo_dir(repoDir)
    for path, hist in snapshot.pairs:
        if hist.len == 0:
            continue
        let sh = read_history_shard(dir, path)
        if sh.found and sh.shard.oids.len > 0:
            var cur = sh.shard.oids
            var changed = false
            for oid in hist:
                if oid.len > 0 and oid notin cur:
                    cur.add(oid)
                    changed = true
            if changed:
                write_history_shard(dir, path, cur)
        elif hist.len > 1:
            write_history_shard(dir, path, hist)

proc update_deleted_incremental*(repoDir: string, addedPaths,
        deletedPaths: openArray[string]) {.gcsafe.} =
    ## Incrementally updates `serialized/deleted.json` for changed paths without
    ## scanning the entire tracked tree.
    if addedPaths.len == 0 and deletedPaths.len == 0:
        return
    let dir = resolve_repo_dir(repoDir)
    var delSet = toHashSet(return_deleted(dir))
    var changed = false
    for p in addedPaths:
        if p in delSet:
            delSet.excl(p); changed = true
    for p in deletedPaths:
        if p notin delSet:
            delSet.incl(p); changed = true
    if not changed:
        return
    var ordered = newSeqOfCap[string](delSet.len)
    for p in delSet: ordered.add(p)
    ordered.sort()
    serialize_and_write_deleted(ordered, dir)

proc resolve_history_key*(repoDir, rawInput: string): string {.gcsafe.} =
    ## Normalizes a user path for `show_oid_history` / `roll_back_file`, checking
    ## worktree-relative normalization first and falling back to legacy `Forrest.json`.
    let dir = resolve_repo_dir(repoDir)
    let root = worktree_root(dir)
    let classed = classify_repo_path(rawInput, root)
    if classed.kind == pathOk and classed.key != ".":
        let candidate = classed.key
        if read_history_shard(dir, candidate).found:
            return candidate
        let head = load_head_commit_raw(dir)
        if head.ok and lookup_commit_entry(dir, head.commit, candidate).found:
            return candidate
        if fileExists(legacy_forrest_path(dir)):
            let objMap = return_forrest_as_table(dir)
            if objMap.hasKey(candidate): return candidate
            var keys = newSeqOfCap[string](objMap.len)
            for k in objMap.keys(): keys.add(k)
            return resolve_repo_path(keys, rawInput, root)
        return candidate
    let bare = normalize_bare_repo_path(rawInput)
    if bare.kind == pathOk and bare.key != ".": bare.key else: rawInput
