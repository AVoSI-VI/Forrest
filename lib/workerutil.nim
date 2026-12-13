when compileOption("threads"):
    import std/[atomics, cpuinfo]

const
    PodErrMax* = 256
    PodErrSlots* = 64

when compileOption("threads"):
    type
        PodErrTable* = object
            nextErr*: Atomic[int]
            lens*: array[PodErrSlots, uint16]
            bufs*: array[PodErrSlots, array[PodErrMax, char]]

    proc reset_pod_err*(errs: var PodErrTable) {.inline.} =
        errs.nextErr.store(0)

    proc record_pod_err*(errs: ptr PodErrTable, msg: string): int16 {.inline, gcsafe.} =
        ## Copies `msg` into a fixed buffer. Returns `-2` when the table is full.
        let slot = errs[].nextErr.fetchAdd(1)
        if slot >= PodErrSlots:
            return -2'i16
        let n = min(msg.len, PodErrMax)
        if n > 0:
            copyMem(addr errs[].bufs[slot][0], unsafeAddr msg[0], n)
        errs[].lens[slot] = uint16(n)
        int16(slot)

    proc read_pod_err*(errs: PodErrTable, idx: int16): string {.inline.} =
        if idx < 0'i16:
            return ""
        let n = int(errs.lens[int(idx)])
        if n <= 0:
            return ""
        result = newString(n)
        copyMem(addr result[0], unsafeAddr errs.bufs[int(idx)][0], n)

proc worker_count*(taskCount, maxWorkers, minTasks, maxCap: int): int =
    ## Honors `minTasks` even when `maxWorkers` is set. Returns 1 without threads.
    when compileOption("threads"):
        if taskCount < minTasks:
            return 1
        let cap = if maxWorkers > 0: min(maxWorkers, maxCap)
                  else: clamp(countProcessors(), 1, maxCap)
        min(max(1, cap), taskCount)
    else:
        discard taskCount
        discard maxWorkers
        discard minTasks
        discard maxCap
        1
