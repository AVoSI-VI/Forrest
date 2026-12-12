when compileOption("threads"):
    import std/[atomics, cpuinfo, typedthreads]

import data
import ../lib/[filehasher, repopath, statcache]
import ../TYPEDEFS/indexObj

const
    MaxStageWorkers* = 16
    ParallelMinTasks = 5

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

proc process_cold_task_direct(task: var StageTask, objectsDir: string,
        compressOn: bool, pid, workerId, seqNo: int) {.gcsafe.} =
    ## Reads one regular file or symlink target, computes SHA3-256 OID, and writes
    ## its blob atomically if missing. Keeps raw and compressed buffers scoped to
    ## a single file so peak RSS stays bounded across worker threads.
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
        write_object_direct(objectsDir, oid, contents, compressOn, pid, workerId, seqNo)
    except CatchableError as e:
        task.error = e.msg
        return
    task.oid = oid
    task.mode = mode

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
        StageWorkerArg = object
            tasks: ptr UncheckedArray[StageTask]
            coldIndices: ptr UncheckedArray[int]
            coldCount: int
            nextIdx: ptr Atomic[int]
            chunkSize: int
            objectsDir: cstring
            compressOn: bool
            pid: int
            workerId: int

    proc stage_worker_proc(arg: StageWorkerArg) {.thread, gcsafe.} =
        let objDir = $arg.objectsDir
        var localSeq = 0
        while true:
            let start = arg.nextIdx[].fetchAdd(arg.chunkSize)
            if start >= arg.coldCount:
                break
            let stop = min(start + arg.chunkSize, arg.coldCount)
            for pos in start ..< stop:
                let taskIdx = arg.coldIndices[pos]
                inc localSeq
                process_cold_task_direct(
                    arg.tasks[taskIdx],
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
            var nextIdx: Atomic[int]
            nextIdx.store(0)
            let chunkSize = clamp(coldCount div (workers * 4), 1, 32)
            let tasksPtr = cast[ptr UncheckedArray[StageTask]](addr result[0])
            let coldPtr = cast[ptr UncheckedArray[int]](addr coldIndices[0])
            let objDirCstr = batch.objectsDir.cstring
            var threads = newSeq[Thread[StageWorkerArg]](workers)
            for w in 0 ..< workers:
                let arg = StageWorkerArg(
                    tasks: tasksPtr,
                    coldIndices: coldPtr,
                    coldCount: coldCount,
                    nextIdx: addr nextIdx,
                    chunkSize: chunkSize,
                    objectsDir: objDirCstr,
                    compressOn: batch.compressOn,
                    pid: batch.pid,
                    workerId: w + 1)
                createThread(threads[w], stage_worker_proc, arg)
            joinThreads(threads)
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
