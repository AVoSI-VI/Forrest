when compileOption("threads"):
    import std/[atomics, cpuinfo, typedthreads, typetraits]

import data
import ../lib/[filehasher, repopath, statcache]
import ../TYPEDEFS/indexObj

const
    MaxStageWorkers* = 16
    ParallelMinTasks = 5
    WorkerErrMax = 256

type
    StageTask* = object
        key*: string
        native*: string
        st*: EntryStat
        oid*: string
        mode*: string
        error*: string
        fromCache*: bool

proc effective_worker_count*(coldCount: int, maxWorkers: int = 0): int =
    when compileOption("threads"):
        if coldCount < ParallelMinTasks:
            return 1
        let cap = if maxWorkers > 0: min(maxWorkers, MaxStageWorkers)
                  else: clamp(countProcessors(), 1, MaxStageWorkers)
        min(max(1, cap), coldCount)
    else:
        discard coldCount
        discard maxWorkers
        1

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
        # Pure POD slot (no Nim string/seq/ref) so worker-allocated strings are
        # always freed on the worker's own thread-local allocator before exit.
        WorkerSlot = object
            native: cstring
            oidBuf: array[64, char]
            oidLen: uint8
            isSymlink: bool
            errLen: uint16
            errBuf: array[WorkerErrMax, char]

        StageWorkerArg = object
            slots: ptr UncheckedArray[WorkerSlot]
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

    proc copy_to_fixed[N: static[int]](dst: var array[N, char], src: string): int {.inline, gcsafe.} =
        let n = min(src.len, N)
        if n > 0:
            copyMem(addr dst[0], unsafeAddr src[0], n)
        n

    proc from_fixed[N: static[int]](src: array[N, char], n: int): string {.inline.} =
        if n <= 0:
            return ""
        result = newString(n)
        copyMem(addr result[0], unsafeAddr src[0], n)

    proc process_worker_slot(slot: var WorkerSlot, objectsDir: string,
            compressOn: bool, pid, workerId, seqNo: int) {.gcsafe.} =
        ## Reads one regular file or symlink target, computes SHA3-256 OID, and
        ## writes its blob atomically if missing. All Nim strings stay local to
        ## this worker thread and are destroyed before returning.
        let nativePath = $slot.native
        let target = openable_path(nativePath)
        var contents = ""
        var mode = modeRegular
        try:
            let entry = read_worktree_entry_bytes(target)
            contents = entry.data
            mode = entry.mode
        except CatchableError as e:
            let msg = "cannot read " & nativePath & ": " & e.msg
            slot.errLen = uint16(copy_to_fixed(slot.errBuf, msg))
            return
        let oid = hash_contents_for_OID(contents)
        try:
            write_object_direct(objectsDir, oid, contents, compressOn, pid, workerId, seqNo)
        except CatchableError as e:
            slot.errLen = uint16(copy_to_fixed(slot.errBuf, e.msg))
            return
        slot.oidLen = uint8(copy_to_fixed(slot.oidBuf, oid))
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
                    arg.slots[pos],
                    objDir,
                    arg.compressOn,
                    arg.pid,
                    arg.workerId,
                    localSeq)

proc hash_worktree_batch*(items: seq[WalkEntry], cache: var StatCache,
        batch: var ObjectWriteBatch, maxWorkers: int = 0): seq[StageTask] =
    ## Resolves a batch of worktree entries, skipping disk reads on non-racy
    ## `statcache.bin` hits whose blob already exists, and hashing/compressing
    ## cold entries in parallel across `--mm:orc`-safe worker threads.
    result = newSeq[StageTask](items.len)
    if items.len == 0:
        return
    var coldIndices = newSeqOfCap[int](items.len)
    for i, item in items:
        let st = lstat_entry(item.native)
        result[i] = StageTask(key: item.key, native: item.native, st: st)
        let hit = stat_matches(cache, item.key, st)
        if hit.hit and batch_has_object(batch.objectsDir, hit.oid):
            result[i].oid = hit.oid
            result[i].mode = hit.mode
            result[i].fromCache = true
        else:
            coldIndices.add(i)

    let coldCount = coldIndices.len
    if coldCount == 0:
        return

    let workers = effective_worker_count(coldCount, maxWorkers)
    when compileOption("threads"):
        if workers > 1:
            ensure_all_object_shards(batch)
            var slots = newSeq[WorkerSlot](coldCount)
            for pos, taskIdx in coldIndices:
                slots[pos].native = result[taskIdx].native.cstring
            var nextIdx: Atomic[int]
            nextIdx.store(0)
            let chunkSize = clamp(coldCount div (workers * 4), 1, 32)
            let slotsPtr = cast[ptr UncheckedArray[WorkerSlot]](addr slots[0])
            let objDirCstr = batch.objectsDir.cstring
            var threads = newSeq[Thread[StageWorkerArg]](workers)
            for w in 0 ..< workers:
                let arg = StageWorkerArg(
                    slots: slotsPtr,
                    coldCount: coldCount,
                    nextIdx: addr nextIdx,
                    chunkSize: chunkSize,
                    objectsDir: objDirCstr,
                    compressOn: batch.compressOn,
                    pid: batch.pid,
                    workerId: w + 1)
                createThread(threads[w], stage_worker_proc, arg)
            joinThreads(threads)
            for pos, taskIdx in coldIndices:
                if slots[pos].errLen > 0'u16:
                    result[taskIdx].error = from_fixed(slots[pos].errBuf, int(slots[pos].errLen))
                elif slots[pos].oidLen > 0'u8:
                    result[taskIdx].oid = from_fixed(slots[pos].oidBuf, int(slots[pos].oidLen))
                    result[taskIdx].mode = if slots[pos].isSymlink: modeSymlink else: modeRegular
        else:
            for idx in coldIndices:
                process_cold_task_seq(result[idx], batch)
    else:
        for idx in coldIndices:
            process_cold_task_seq(result[idx], batch)

    for idx in coldIndices:
        if result[idx].error.len == 0 and result[idx].oid.len > 0:
            record_stat_from(cache, result[idx].key, result[idx].st,
                result[idx].oid, result[idx].mode)
