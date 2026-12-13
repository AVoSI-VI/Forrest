import std/tables

when compileOption("threads"):
    import std/[atomics, typedthreads, typetraits]

import data, worktree_scan
import ../lib/[filehasher, indexcodec, objectcodec, repopath, statcache, workerutil]
import ../TYPEDEFS/indexObj

export MaxStageWorkers, effective_worker_count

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
    stage_object(batch, oid, contents)
    if batch.records.error.len > 0:
        task.error = batch.records.error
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
            payOff: int32
            payLen: int32
            hasOid: bool
            isSymlink: bool
            overflow: bool
            errIdx: int16

        StageWorkerArg = object
            slots: ptr UncheckedArray[WorkerSlot]
            errs: ptr PodErrTable
            coldCount: int
            nextIdx: ptr Atomic[int]
            chunkSize: int
            arena: ptr UncheckedArray[char]
            arenaCap: int
            bump: ptr Atomic[int]
            compressOn: bool

    static:
        doAssert supportsCopyMem(WorkerSlot)
        doAssert supportsCopyMem(StageWorkerArg)

    proc read_stage_err(errs: PodErrTable, idx: int16, fallbackPath: string): string {.inline.} =
        let msg = read_pod_err(errs, idx)
        if msg.len == 0: "cannot read " & fallbackPath else: msg

    proc stage_worker_proc(arg: StageWorkerArg) {.thread, gcsafe.} =
        while true:
            let start = arg.nextIdx[].fetchAdd(arg.chunkSize)
            if start >= arg.coldCount:
                break
            let stop = min(start + arg.chunkSize, arg.coldCount)
            for pos in start ..< stop:
                let slot = addr arg.slots[pos]
                let nativePath = $slot.native
                let target = openable_path(nativePath)
                var contents = ""
                var mode = modeRegular
                try:
                    let entry = read_worktree_entry_bytes(target)
                    contents = entry.data
                    mode = entry.mode
                except CatchableError as e:
                    slot.errIdx = record_pod_err(arg.errs, "cannot read " & nativePath & ": " & e.msg)
                    continue
                let oid = hash_contents_for_OID(contents)
                if not hex_to_raw32(oid, slot.oidRaw):
                    slot.errIdx = record_pod_err(arg.errs, "invalid oid")
                    continue
                let encoded = encode_object(contents, arg.compressOn)
                let n = encoded.len
                if n > 0:
                    let off = arg.bump[].fetchAdd(n)
                    if off < 0 or off > high(int32) - n or off + n > arg.arenaCap or arg.arena.isNil:
                        slot.overflow = true
                        continue
                    copyMem(addr arg.arena[off], unsafeAddr encoded[0], n)
                    slot.payOff = int32(off)
                    slot.payLen = int32(n)
                slot.hasOid = true
                slot.isSymlink = is_symlink_mode(mode)

proc hash_cold_worktree_entries*(tasks: var seq[StageTask], coldIndices: seq[int],
        batch: var ObjectWriteBatch, maxWorkers: int = 0) =
    let coldCount = coldIndices.len
    if coldCount == 0:
        return
    let workers = effective_worker_count(coldCount, maxWorkers)
    when compileOption("threads"):
        if workers > 1:
            const WaveCap = 8 * 1024 * 1024
            var waveStart = 0
            while waveStart < coldCount:
                var waveBytes = 0
                var waveStop = waveStart
                while waveStop < coldCount:
                    let sz = max(int(tasks[coldIndices[waveStop]].st.size), 1)
                    if waveStop > waveStart and waveBytes + sz > WaveCap:
                        break
                    waveBytes += sz
                    inc waveStop
                let n = waveStop - waveStart
                var need = 4096
                for absPos in waveStart ..< waveStop:
                    need += max(int(tasks[coldIndices[absPos]].st.size), 1) + 64
                var arena = newString(need)
                var slots = newSeq[WorkerSlot](n)
                var localSlot = 0
                for absPos in waveStart ..< waveStop:
                    slots[localSlot] = WorkerSlot(
                        native: tasks[coldIndices[absPos]].native.cstring, errIdx: -1'i16)
                    inc localSlot
                var errs: PodErrTable
                reset_pod_err(errs)
                var nextIdx: Atomic[int]
                nextIdx.store(0)
                var bump: Atomic[int]
                bump.store(0)
                let chunkSize = clamp(n div (workers * 4), 1, 32)
                let slotsPtr = cast[ptr UncheckedArray[WorkerSlot]](addr slots[0])
                let arenaPtr = cast[ptr UncheckedArray[char]](addr arena[0])
                var threads = newSeq[Thread[StageWorkerArg]](workers)
                for w in 0 ..< workers:
                    createThread(threads[w], stage_worker_proc, StageWorkerArg(
                        slots: slotsPtr, errs: addr errs, coldCount: n,
                        nextIdx: addr nextIdx, chunkSize: chunkSize,
                        arena: arenaPtr, arenaCap: arena.len, bump: addr bump,
                        compressOn: batch.compressOn))
                joinThreads(threads)
                for local in 0 ..< n:
                    let taskIdx = coldIndices[waveStart + local]
                    if slots[local].overflow:
                        process_cold_task_seq(tasks[taskIdx], batch)
                    elif slots[local].errIdx != -1'i16:
                        tasks[taskIdx].error = read_stage_err(
                            errs, slots[local].errIdx, tasks[taskIdx].native)
                    elif slots[local].hasOid:
                        var encoded = ""
                        let pay = int(slots[local].payLen)
                        if pay > 0:
                            encoded = newString(pay)
                            copyMem(addr encoded[0], addr arena[int(slots[local].payOff)], pay)
                        stage_encoded_object(batch, slots[local].oidRaw, encoded)
                        tasks[taskIdx].oid = raw32_to_hex(slots[local].oidRaw)
                        tasks[taskIdx].mode = if slots[local].isSymlink: modeSymlink else: modeRegular
                let flushed = flush_object_batch(batch)
                if flushed.len > 0:
                    for absPos in waveStart ..< waveStop:
                        let taskIdx = coldIndices[absPos]
                        if tasks[taskIdx].error.len == 0:
                            tasks[taskIdx].error = flushed
                waveStart = waveStop
            return
    for idx in coldIndices:
        process_cold_task_seq(tasks[idx], batch)
    let flushed = flush_object_batch(batch)
    if flushed.len > 0:
        for idx in coldIndices:
            if tasks[idx].error.len == 0:
                tasks[idx].error = flushed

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
    parallel_precheck_add(scanSlots, batch.repoDir, cache.writtenSec,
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
