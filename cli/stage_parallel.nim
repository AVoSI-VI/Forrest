import std/tables

when compileOption("threads"):
    import std/[atomics, typedthreads, typetraits]

import data, worktree_scan
import ../lib/[filehasher, indexcodec, repopath, statcache]
import ../TYPEDEFS/indexObj

export MaxStageWorkers, effective_worker_count

const
    WorkerErrMax = 256
    MaxRecordedWorkerErrs = 64

type
    StageTask* = object
        key*: string
        native*: string
        st*: EntryStat
        oid*: string
        mode*: string
        error*: string
        fromCache*: bool

proc process_cold_task_seq(task: var StageTask, batch: var ObjectWriteBatch) =
    let target = openable_path(task.native)
    var contents = ""
    var mode = modeRegular
    try:
        let entry = read_worktree_entry_bytes(target)
        contents = entry.data
        mode = entry.mode
    except CatchableError as e:
        task.error = "cannot read " & task.native & ": " & e.msg
        return
    let oid = hash_contents_for_OID(contents)
    try:
        batch_write_object(batch, oid, contents, 0)
    except CatchableError as e:
        task.error = e.msg
        return
    task.oid = oid
    task.mode = mode

when compileOption("threads"):
    type
        # Compact 48-byte pure-POD slot (raw 32-byte OID + shared side-table error
        # index) saving ~150 MiB of RSS across 524k cold worktree entries vs inline
        # 256-byte error buffers, while keeping zero cross-thread Nim heap strings.
        WorkerSlot = object
            native: cstring
            oidRaw: array[32, uint8]
            hasOid: bool
            isSymlink: bool
            errIdx: int16

        StageErrTable = object
            nextErr: Atomic[int]
            lens: array[MaxRecordedWorkerErrs, uint16]
            bufs: array[MaxRecordedWorkerErrs, array[WorkerErrMax, char]]

        StageWorkerArg = object
            slots: ptr UncheckedArray[WorkerSlot]
            errs: ptr StageErrTable
            coldCount: int
            nextIdx: ptr Atomic[int]
            chunkSize: int
            objectsDir: cstring
            compressOn: bool
            pid: int
            workerId: int

    static:
        doAssert supportsCopyMem(WorkerSlot)
        doAssert supportsCopyMem(StageWorkerArg)

    proc record_worker_err(errs: ptr StageErrTable, msg: string): int16 {.inline, gcsafe.} =
        let slot = errs[].nextErr.fetchAdd(1)
        if slot >= MaxRecordedWorkerErrs:
            return -2'i16
        let n = min(msg.len, WorkerErrMax)
        if n > 0:
            copyMem(addr errs[].bufs[slot][0], unsafeAddr msg[0], n)
        errs[].lens[slot] = uint16(n)
        int16(slot)

    proc read_worker_err(errs: StageErrTable, idx: int16, fallbackPath: string): string {.inline.} =
        if idx < 0'i16:
            return "cannot read " & fallbackPath
        let n = int(errs.lens[int(idx)])
        if n <= 0:
            return "cannot read " & fallbackPath
        result = newString(n)
        copyMem(addr result[0], unsafeAddr errs.bufs[int(idx)][0], n)

    proc process_worker_slot(slot: var WorkerSlot, errs: ptr StageErrTable,
            objectsDir: string, compressOn: bool, pid, workerId, seqNo: int) {.gcsafe.} =
        let nativePath = $slot.native
        let target = openable_path(nativePath)
        var contents = ""
        var mode = modeRegular
        try:
            let entry = read_worktree_entry_bytes(target)
            contents = entry.data
            mode = entry.mode
        except CatchableError as e:
            slot.errIdx = record_worker_err(errs, "cannot read " & nativePath & ": " & e.msg)
            return
        let oid = hash_contents_for_OID(contents)
        try:
            write_object_direct(objectsDir, oid, contents, compressOn, pid, workerId, seqNo)
        except CatchableError as e:
            slot.errIdx = record_worker_err(errs, e.msg)
            return
        slot.hasOid = hex_to_raw32(oid, slot.oidRaw)
        slot.isSymlink = is_symlink_mode(mode)

    proc stage_worker_proc(arg: StageWorkerArg) {.thread, gcsafe.} =
        let objDir = $arg.objectsDir
        var localSeq = 0
        while true:
            let start = arg.nextIdx[].fetchAdd(arg.chunkSize)
            if start >= arg.coldCount:
                break
            let stop = min(start + arg.chunkSize, arg.coldCount)
            for pos in start ..< stop:
                inc localSeq
                process_worker_slot(
                    arg.slots[pos], arg.errs, objDir, arg.compressOn,
                    arg.pid, arg.workerId, localSeq)

proc hash_cold_worktree_entries*(tasks: var seq[StageTask], coldIndices: seq[int],
        batch: var ObjectWriteBatch, maxWorkers: int = 0) =
    let coldCount = coldIndices.len
    if coldCount == 0:
        return
    let workers = effective_worker_count(coldCount, maxWorkers)
    when compileOption("threads"):
        if workers > 1:
            ensure_all_object_shards(batch)
            var slots = newSeq[WorkerSlot](coldCount)
            for pos, taskIdx in coldIndices:
                slots[pos] = WorkerSlot(native: tasks[taskIdx].native.cstring, errIdx: -1'i16)
            var errs: StageErrTable
            errs.nextErr.store(0)
            var nextIdx: Atomic[int]
            nextIdx.store(0)
            let chunkSize = clamp(coldCount div (workers * 4), 1, 32)
            let slotsPtr = cast[ptr UncheckedArray[WorkerSlot]](addr slots[0])
            let objDirCstr = batch.objectsDir.cstring
            var threads = newSeq[Thread[StageWorkerArg]](workers)
            for w in 0 ..< workers:
                createThread(threads[w], stage_worker_proc, StageWorkerArg(
                    slots: slotsPtr, errs: addr errs, coldCount: coldCount,
                    nextIdx: addr nextIdx, chunkSize: chunkSize, objectsDir: objDirCstr,
                    compressOn: batch.compressOn, pid: batch.pid, workerId: w + 1))
            joinThreads(threads)
            for pos, taskIdx in coldIndices:
                if slots[pos].errIdx != -1'i16:
                    tasks[taskIdx].error = read_worker_err(errs, slots[pos].errIdx, tasks[taskIdx].native)
                elif slots[pos].hasOid:
                    tasks[taskIdx].oid = raw32_to_hex(slots[pos].oidRaw)
                    tasks[taskIdx].mode = if slots[pos].isSymlink: modeSymlink else: modeRegular
            return
    for idx in coldIndices:
        process_cold_task_seq(tasks[idx], batch)

proc hash_cold_items*(items: seq[WalkEntry], scanSlots: seq[AddScanSlot],
        coldIndices: seq[int], batch: var ObjectWriteBatch,
        maxWorkers: int = 0): seq[StageTask] =
    let n = coldIndices.len
    if n == 0:
        return @[]
    result = newSeq[StageTask](n)
    var localIdx = newSeq[int](n)
    for pos, itemIdx in coldIndices:
        result[pos] = StageTask(
            key: items[itemIdx].key,
            native: items[itemIdx].native,
            st: scanSlots[itemIdx].st)
        localIdx[pos] = pos
    hash_cold_worktree_entries(result, localIdx, batch, maxWorkers)

proc hash_worktree_batch*(items: seq[WalkEntry], cache: var StatCache,
        batch: var ObjectWriteBatch, maxWorkers: int = 0): seq[StageTask] =
    result = newSeq[StageTask](items.len)
    if items.len == 0:
        return
    var scanSlots = newSeq[AddScanSlot](items.len)
    for i, item in items:
        let hasSt = cache.entries.hasKey(item.key)
        scanSlots[i] = AddScanSlot(
            nativePtr: items[i].native.cstring,
            nativeLen: int32(items[i].native.len),
            hasStat: hasSt,
            scEntry: (if hasSt: cache.entries[item.key] else: StatCacheEntry()))
    parallel_precheck_add(scanSlots, batch.objectsDir, cache.writtenSec,
        cache.writtenNsec, maxWorkers)
    var coldIndices = newSeqOfCap[int](items.len)
    for i, item in items:
        result[i] = StageTask(key: item.key, native: item.native, st: scanSlots[i].st)
        if scanSlots[i].outcome == addStatHit:
            result[i].oid = entry_oid_hex(scanSlots[i].scEntry)
            result[i].mode = entry_mode(scanSlots[i].scEntry)
            result[i].fromCache = true
        else:
            coldIndices.add(i)
    hash_cold_worktree_entries(result, coldIndices, batch, maxWorkers)
    for idx in coldIndices:
        if result[idx].error.len == 0 and result[idx].oid.len > 0:
            record_stat_from(cache, result[idx].key, result[idx].st,
                result[idx].oid, result[idx].mode)
