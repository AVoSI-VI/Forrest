import std/typetraits

import binio, lmdbstore, oidstore, treemerge, workerutil

when compileOption("threads"):
    import std/[atomics, typedthreads]

const
    TreeParallelMinNodes* = 16
    MaxTreeWorkers* = 16
    LevelArenaBudget = 8192

type
    NodeState* = object
        hasBase*: bool
        baseOidRaw*: array[32, uint8]
        rawOff*: int32
        rawLen*: int32
        hasOwnRaw*: bool
        hasOid*: bool
        isEmpty*: bool
        outOidRaw*: array[32, uint8]
        errIdx*: int16
        errBeforeChildren*: bool
        blocked*: bool
        overflow*: bool

    ChildPod* = object
        name*: cstring
        nameLen*: int32
        nodeIdx*: int32

static:
    doAssert supportsCopyMem(NodeState)
    doAssert supportsCopyMem(ChildPod)

proc blank_node_state*(): NodeState {.inline.} =
    result.errIdx = -1

proc tree_level_workers*(n, maxWorkers: int): int {.inline.} =
    worker_count(n, maxWorkers, TreeParallelMinNodes, MaxTreeWorkers)

proc grow_arena*(arena: var string, need: int) {.gcsafe.} =
    if need <= arena.len:
        return
    var bigger = newString(need)
    if arena.len > 0:
        copyMem(addr bigger[0], unsafeAddr arena[0], arena.len)
    arena = bigger

proc push_err(errMsgs: var seq[string], msg: string): int16 {.inline.} =
    result = int16(errMsgs.len)
    errMsgs.add(if msg.len > 0: msg else: "tree write failed")

proc copy_arena*(arena: string, off, n: int): string {.inline, gcsafe.} =
    if n <= 0:
        return ""
    result = newString(n)
    copyMem(addr result[0], unsafeAddr arena[off], n)

when compileOption("threads"):
    type
        ResolveSlot = object
            nodeIdx: int32
            childBegin, childEnd: int32
            hasBase: bool
            baseOidRaw: array[32, uint8]
            rawOff, rawLen: int32
            overflow: bool
            errIdx: int16

        ResolveArg = object
            slots: ptr UncheckedArray[ResolveSlot]
            states: ptr UncheckedArray[NodeState]
            childPods: ptr UncheckedArray[ChildPod]
            errs: ptr PodErrTable
            count, chunkSize, arenaCap: int
            nextIdx: ptr Atomic[int]
            bump: ptr Atomic[int]
            arenaData: ptr UncheckedArray[char]
            repoDir: cstring

        MatSlot = object
            nodeIdx: int32
            leafBegin, leafEnd: int32
            childBegin, childEnd: int32
            prefix: cstring
            prefixLen: int32
            ownRaw: cstring
            ownLen: int32
            hasOwn: bool
            rawOff, rawLen: int32
            hasOid, isEmpty, overflow: bool
            outOidRaw: array[32, uint8]
            payOff, payLen: int32
            errIdx: int16

        MatArg = object
            slots: ptr UncheckedArray[MatSlot]
            states: ptr UncheckedArray[NodeState]
            leaves: ptr UncheckedArray[LeafWork]
            childPods: ptr UncheckedArray[ChildPod]
            changes: ptr UncheckedArray[ChangePod]
            errs: ptr PodErrTable
            count, chunkSize, arenaCap, outCap: int
            nextIdx: ptr Atomic[int]
            outBump: ptr Atomic[int]
            arenaData: ptr UncheckedArray[char]
            outData: ptr UncheckedArray[char]
            compressOn, collectChanges: bool

    static:
        doAssert supportsCopyMem(ResolveSlot)
        doAssert supportsCopyMem(ResolveArg)
        doAssert supportsCopyMem(MatSlot)
        doAssert supportsCopyMem(MatArg)

    proc resolve_worker(arg: ResolveArg) {.thread, gcsafe.} =
        while true:
            let start = arg.nextIdx[].fetchAdd(arg.chunkSize)
            if start >= arg.count:
                break
            let stop = min(start + arg.chunkSize, arg.count)
            for pos in start ..< stop:
                let slot = addr arg.slots[pos]
                if not slot.hasBase or slot.errIdx >= 0 or slot.rawLen <= 0:
                    continue
                var baseRaw = newString(int(slot.rawLen))
                copyMem(addr baseRaw[0], addr arg.arenaData[int(slot.rawOff)], int(slot.rawLen))
                let parsed = parse_tree_spans(baseRaw)
                if parsed.error.len > 0:
                    slot.errIdx = record_pod_err(arg.errs, parsed.error)
                    continue
                for ci in int(slot.childBegin) ..< int(slot.childEnd):
                    let link = arg.childPods[ci]
                    let found = lookup_dir_oid(baseRaw, parsed.entries, cstr_str(link.name, int(link.nameLen)))
                    if found.found:
                        let di = int(link.nodeIdx)
                        arg.states[di].hasBase = true
                        arg.states[di].baseOidRaw = found.oidRaw

    proc mat_worker(arg: MatArg) {.thread, gcsafe.} =
        while true:
            let start = arg.nextIdx[].fetchAdd(arg.chunkSize)
            if start >= arg.count:
                break
            let stop = min(start + arg.chunkSize, arg.count)
            for pos in start ..< stop:
                let slot = addr arg.slots[pos]
                let ni = int(slot.nodeIdx)
                if arg.states[ni].blocked or arg.states[ni].errIdx >= 0:
                    continue
                let leafN = int(slot.leafEnd - slot.leafBegin)
                var leaves = newSeq[LeafWork](leafN)
                for k in 0 ..< leafN:
                    leaves[k] = arg.leaves[int(slot.leafBegin) + k]
                let childN = int(slot.childEnd - slot.childBegin)
                var kids = newSeq[ChildIn](childN)
                for k in 0 ..< childN:
                    let src = arg.childPods[int(slot.childBegin) + k]
                    let st = arg.states[int(src.nodeIdx)]
                    kids[k] = ChildIn(
                        name: src.name, nameLen: src.nameLen,
                        hasOid: st.hasOid, isEmpty: st.isEmpty,
                        failed: st.errIdx >= 0 or st.blocked, oidRaw: st.outOidRaw)
                var baseRaw = ""
                if slot.hasOwn and slot.ownLen > 0:
                    baseRaw = cstr_str(slot.ownRaw, int(slot.ownLen))
                elif slot.rawLen > 0:
                    baseRaw = newString(int(slot.rawLen))
                    copyMem(addr baseRaw[0], addr arg.arenaData[int(slot.rawOff)], int(slot.rawLen))
                let chPtr = if arg.collectChanges: arg.changes else: nil
                let res = materialize_node(
                    baseRaw, leaves, kids, chPtr, slot.prefix, int(slot.prefixLen), arg.compressOn)
                if res.error.len > 0:
                    slot.errIdx = record_pod_err(arg.errs, res.error)
                elif res.hasOid:
                    slot.hasOid = true
                    slot.outOidRaw = res.oidRaw
                    let n = res.encoded.len
                    if n > 0:
                        let off = arg.outBump[].fetchAdd(n)
                        if off < 0 or off > high(int32) - n or off + n > arg.outCap:
                            slot.overflow = true
                            slot.hasOid = false
                        elif not arg.outData.isNil:
                            copyMem(addr arg.outData[off], unsafeAddr res.encoded[0], n)
                            slot.payOff = int32(off)
                            slot.payLen = int32(n)
                else:
                    slot.isEmpty = res.isEmpty

type RawBag = ref object
    hasBase: seq[bool]
    oids: seq[string]
    raws: seq[string]
    errs: seq[string]

proc prefetch_resolve_raws(repoDir: string, arena: var string, bump: var int,
        slots: var seq[ResolveSlot], states: var seq[NodeState], errMsgs: var seq[string]) =
    ## One read transaction copies base trees into `arena` before workers parse them.
    let bag = RawBag(
        hasBase: newSeq[bool](slots.len), oids: newSeq[string](slots.len),
        raws: newSeq[string](slots.len), errs: newSeq[string](slots.len))
    for pos, slot in slots:
        bag.hasBase[pos] = slot.hasBase
        if slot.hasBase:
            bag.oids[pos] = raw32_to_hex(slot.baseOidRaw)
    let readErr = with_record_read(repoDir, proc() {.gcsafe.} =
        for pos in 0 ..< bag.oids.len:
            if not bag.hasBase[pos]:
                continue
            try:
                bag.raws[pos] = get_tree_raw(repoDir, bag.oids[pos])
            except CatchableError as e:
                bag.errs[pos] = e.msg)
    if readErr.len > 0:
        for pos, slot in slots.mpairs:
            if slot.hasBase and bag.errs[pos].len == 0 and bag.raws[pos].len == 0:
                bag.errs[pos] = readErr
    var extra = 64
    for raw in bag.raws:
        extra += raw.len
    grow_arena(arena, bump + extra)
    for pos, slot in slots.mpairs:
        let i = int(slot.nodeIdx)
        if bag.errs[pos].len > 0:
            states[i].errIdx = push_err(errMsgs, bag.errs[pos])
            states[i].errBeforeChildren = true
            slot.errIdx = -3
            continue
        let raw = bag.raws[pos]
        if raw.len == 0:
            continue
        if bump > high(int32) - raw.len or bump + raw.len > arena.len:
            slot.overflow = true
            continue
        copyMem(addr arena[bump], unsafeAddr raw[0], raw.len)
        slot.rawOff = int32(bump)
        slot.rawLen = int32(raw.len)
        bump += raw.len

proc resolve_level_parallel*(repoDir: string, arena: var string, bump: var int,
        states: var seq[NodeState], childPods: seq[ChildPod], errMsgs: var seq[string],
        childBegin, childEnd: openArray[int32], targets: openArray[int32], workers: int) =
    ## Loads base trees for `targets` and publishes child base OIDs. Threads only parse.
    when compileOption("threads"):
        if targets.len == 0:
            return
        var slots = newSeq[ResolveSlot](targets.len)
        for pos, ni in targets:
            let i = int(ni)
            slots[pos] = ResolveSlot(
                nodeIdx: ni, childBegin: childBegin[i], childEnd: childEnd[i],
                hasBase: states[i].hasBase and not states[i].blocked,
                baseOidRaw: states[i].baseOidRaw, errIdx: -1)
        prefetch_resolve_raws(repoDir, arena, bump, slots, states, errMsgs)
        if arena.len == 0:
            grow_arena(arena, 64)
        var errs: PodErrTable
        reset_pod_err(errs)
        var nextIdx: Atomic[int]
        nextIdx.store(0)
        var atomicBump: Atomic[int]
        atomicBump.store(bump)
        let chunkSize = clamp(targets.len div (workers * 4), 1, 32)
        let slotsPtr = cast[ptr UncheckedArray[ResolveSlot]](addr slots[0])
        let statesPtr = cast[ptr UncheckedArray[NodeState]](addr states[0])
        let childPtr = if childPods.len == 0: nil
                       else: cast[ptr UncheckedArray[ChildPod]](addr childPods[0])
        let arenaPtr = cast[ptr UncheckedArray[char]](addr arena[0])
        let repoC = repoDir.cstring
        var threads = newSeq[Thread[ResolveArg]](workers)
        for w in 0 ..< workers:
            createThread(threads[w], resolve_worker, ResolveArg(
                slots: slotsPtr, states: statesPtr, childPods: childPtr, errs: addr errs,
                count: targets.len, chunkSize: chunkSize, arenaCap: arena.len,
                nextIdx: addr nextIdx, bump: addr atomicBump, arenaData: arenaPtr,
                repoDir: repoC))
        joinThreads(threads)
        for pos, ni in targets:
            let i = int(ni)
            if slots[pos].errIdx >= 0:
                states[i].errIdx = push_err(errMsgs, read_pod_err(errs, slots[pos].errIdx))
                states[i].errBeforeChildren = true
                states[i].overflow = false
            elif slots[pos].overflow:
                states[i].overflow = true
            elif slots[pos].hasBase and slots[pos].errIdx == -1:
                states[i].rawOff = slots[pos].rawOff
                states[i].rawLen = slots[pos].rawLen
                states[i].overflow = false
    else:
        discard repoDir
        discard arena
        discard bump
        discard states
        discard childPods
        discard errMsgs
        discard childBegin
        discard childEnd
        discard targets
        discard workers

proc materialize_level_parallel*(arena: string, states: var seq[NodeState],
        ownRaw: seq[string], leaves: seq[LeafWork], childPods: seq[ChildPod],
        changes: var seq[ChangePod], prefixes: seq[string], errMsgs: var seq[string],
        records: var RecordBatch, outArena: var string, compressOn, collectChanges: bool,
        leafBegin, leafEnd, childBegin, childEnd: openArray[int32],
        targets: openArray[int32], workers: int) =
    when compileOption("threads"):
        if targets.len == 0:
            return
        outArena.setLen(0)
        grow_arena(outArena, max(65536, targets.len * 8192))
        var outBump: Atomic[int]
        outBump.store(0)
        var slots = newSeq[MatSlot](targets.len)
        for pos, ni in targets:
            let i = int(ni)
            slots[pos] = MatSlot(
                nodeIdx: ni, leafBegin: leafBegin[i], leafEnd: leafEnd[i],
                childBegin: childBegin[i], childEnd: childEnd[i],
                prefix: prefixes[i].cstring, prefixLen: int32(prefixes[i].len),
                hasOwn: states[i].hasOwnRaw, rawOff: states[i].rawOff, rawLen: states[i].rawLen,
                errIdx: -1)
            if states[i].hasOwnRaw and i < ownRaw.len and ownRaw[i].len > 0:
                slots[pos].ownRaw = ownRaw[i].cstring
                slots[pos].ownLen = int32(ownRaw[i].len)
        var errs: PodErrTable
        reset_pod_err(errs)
        var nextIdx: Atomic[int]
        nextIdx.store(0)
        let chunkSize = clamp(targets.len div (workers * 4), 1, 32)
        let slotsPtr = cast[ptr UncheckedArray[MatSlot]](addr slots[0])
        let statesPtr = cast[ptr UncheckedArray[NodeState]](addr states[0])
        let leafPtr = if leaves.len == 0: nil else: cast[ptr UncheckedArray[LeafWork]](addr leaves[0])
        let childPtr = if childPods.len == 0: nil else: cast[ptr UncheckedArray[ChildPod]](addr childPods[0])
        let chPtr = if collectChanges and changes.len > 0:
                cast[ptr UncheckedArray[ChangePod]](addr changes[0]) else: nil
        let arenaPtr = if arena.len == 0: nil else: cast[ptr UncheckedArray[char]](addr arena[0])
        let outPtr = cast[ptr UncheckedArray[char]](addr outArena[0])
        var threads = newSeq[Thread[MatArg]](workers)
        for w in 0 ..< workers:
            createThread(threads[w], mat_worker, MatArg(
                slots: slotsPtr, states: statesPtr, leaves: leafPtr, childPods: childPtr,
                changes: chPtr, errs: addr errs, count: targets.len, chunkSize: chunkSize,
                arenaCap: arena.len, outCap: outArena.len, nextIdx: addr nextIdx,
                outBump: addr outBump, arenaData: arenaPtr, outData: outPtr,
                compressOn: compressOn, collectChanges: collectChanges))
        joinThreads(threads)
        for pos, ni in targets:
            let i = int(ni)
            if slots[pos].errIdx != -1:
                states[i].errIdx = push_err(errMsgs, read_pod_err(errs, slots[pos].errIdx))
                states[i].errBeforeChildren = false
            elif slots[pos].overflow:
                states[i].overflow = true
            elif not states[i].blocked and states[i].errIdx < 0:
                states[i].hasOid = slots[pos].hasOid
                states[i].isEmpty = slots[pos].isEmpty
                states[i].outOidRaw = slots[pos].outOidRaw
                if slots[pos].payLen > 0:
                    let enc = copy_arena(outArena, int(slots[pos].payOff), int(slots[pos].payLen))
                    remember_encoded(records, dbTrees, slots[pos].outOidRaw, enc)
    else:
        discard arena
        discard states
        discard ownRaw
        discard leaves
        discard childPods
        discard changes
        discard prefixes
        discard errMsgs
        discard records
        discard outArena
        discard compressOn
        discard collectChanges
        discard leafBegin
        discard leafEnd
        discard childBegin
        discard childEnd
        discard targets
        discard workers
