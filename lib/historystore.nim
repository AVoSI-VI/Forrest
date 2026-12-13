## Append-only per-file histories in LMDB (`histories`).
## Descriptor key: 32-byte path digest. Value: path + count.
## Revision key: digest + big-endian index. Value: raw OID + mode byte.

import std/[algorithm, sets, tables]

import ../TYPEDEFS/[commitObj, indexObj]
import historycodec, lmdbscan, lmdbstore, lmdbtxn, oidstore, repopath, serializeinteractions, treestore

export history_shard_oid

type
    HistoryWriteOp* = object
        pathKey*, newOid*, newMode*, prevOid*, prevMode*: string
        isDelete*, forceWrite*, dedupExisting*: bool

    HistoryWriteBatch* = object
        repoDir*: string
        ops*: seq[HistoryWriteOp]

    ChainBag = ref object
        path: string
        forWrite: bool
        stored: Stored

    LenBag = ref object
        commit: COMMIT
        keys, tips: seq[string]
        outp: seq[int]
        err: string

var
    flushOps {.threadvar.}: seq[HistoryWriteOp]
    flushKind {.threadvar.}: int
    chainPath {.threadvar.}: string
    chainOids {.threadvar.}: seq[string]
    chainModes {.threadvar.}: seq[string]
    planReady {.threadvar.}: bool
    planErr {.threadvar.}: string
    planOrder {.threadvar.}: seq[string]
    planOids {.threadvar.}: seq[seq[string]]
    planModes {.threadvar.}: seq[seq[string]]

proc must_open(repoDir: string): string {.gcsafe.} =
    result = resolve_repo_dir(repoDir)
    let err = repo_support_error(result)
    if err.len > 0:
        raise newException(IOError, err)

proc fold_ops(chain: var Stored, pathOps: seq[HistoryWriteOp]): string {.gcsafe.} =
    for op in pathOps:
        if op.isDelete:
            if op.prevOid.len == 0 or chain.found:
                continue
            chain.found = true
            result = push_rev(chain, op.prevOid, op.prevMode)
            if result.len > 0: return
            continue
        if op.newOid.len == 0:
            continue
        let mode = normalize_mode(op.newMode)
        if chain.found and chain.oids.len > 0:
            if chain.oids[^1] != op.newOid and
                    (not op.dedupExisting or op.newOid notin chain.oids):
                result = push_rev(chain, op.newOid, mode)
                if result.len > 0: return
            continue
        if op.prevOid.len > 0 and op.prevOid != op.newOid:
            chain.found = true
            result = push_rev(chain, op.prevOid, op.prevMode)
            if result.len > 0: return
            result = push_rev(chain, op.newOid, mode)
            if result.len > 0: return
            continue
        if op.forceWrite:
            chain.found = true
            result = push_rev(chain, op.newOid, mode)
            if result.len > 0: return

proc reset_plan() =
    planReady = false
    planErr = ""
    planOrder.setLen(0)
    planOids.setLen(0)
    planModes.setLen(0)

proc build_plan(view: LmdbView) {.gcsafe.} =
    ## Fold the owned op log once. Later chunks only prefix-resume that chain.
    if planReady:
        return
    var order: seq[string] = @[]
    var byPath = initTable[string, seq[HistoryWriteOp]]()
    for op in flushOps:
        if op.pathKey notin byPath:
            order.add(op.pathKey)
            byPath[op.pathKey] = @[]
        byPath[op.pathKey].add(op)
    for path in order:
        let stored = load_chain(view, path, true)
        if stored.err.len > 0:
            planErr = stored.err
            planReady = true
            return
        var desired = stored
        let folded = fold_ops(desired, byPath[path])
        if folded.len > 0:
            planErr = folded
            planReady = true
            return
        if not desired.found:
            continue
        planOrder.add(path)
        planOids.add(desired.oids)
        planModes.add(desired.modes)
    planReady = true

proc plan_batch(view: LmdbView): tuple[ops: seq[LmdbOp], err: string] {.gcsafe.} =
    build_plan(view)
    if planErr.len > 0:
        return (@[], planErr)
    var nbytes = 0
    for i in 0 ..< planOrder.len:
        let stored = load_chain(view, planOrder[i], true)
        if stored.err.len > 0:
            return (@[], stored.err)
        let want = planOids[i]
        if stored.found and int(stored.count) > want.len:
            return (@[], "history revision conflict")
        var diverged = false
        for k in 0 ..< int(stored.count):
            if k >= stored.oids.len or stored.oids[k] != want[k]:
                diverged = true
                break
        if diverged:
            return (@[], "history revision conflict")
        let emitted = emit_suffix(view, planOrder[i], stored.digest, stored.count, want,
            planModes[i], result.ops, nbytes)
        if emitted.err.len > 0:
            return (@[], emitted.err)
        if emitted.stop:
            break

proc plan_chain(view: LmdbView): tuple[ops: seq[LmdbOp], err: string] {.gcsafe.} =
    if chainOids.len == 0:
        return
    let stored = load_chain(view, chainPath, true)
    if stored.err.len > 0:
        return (@[], stored.err)
    if stored.found and int(stored.count) > chainOids.len:
        return (@[], "history revision conflict")
    for i in 0 ..< int(stored.count):
        if stored.oids[i] != chainOids[i]:
            return (@[], "history revision conflict")
    var modes = newSeq[string](chainOids.len)
    for i in 0 ..< chainOids.len:
        modes[i] = mode_for(i, chainOids.len, chainModes)
    var nbytes = 0
    let emitted = emit_suffix(view, chainPath, stored.digest, stored.count, chainOids,
        modes, result.ops, nbytes)
    if emitted.err.len > 0:
        return (@[], emitted.err)

proc hist_build(view: LmdbView): tuple[ops: seq[LmdbOp], err: string] {.gcsafe.} =
    if flushKind == 2: plan_chain(view)
    elif flushKind == 1: plan_batch(view)
    else: (@[], "")

proc run_apply_loop(dir: string) {.gcsafe.} =
    var spins = 0
    while true:
        inc spins
        if spins > 1024:
            raise newException(IOError, "history apply spun")
        let applied = lmdb_apply(dir, hist_build)
        if applied.err.len > 0:
            raise newException(IOError, applied.err)
        if not applied.wrote:
            break

proc guard_flush() {.gcsafe.} =
    if record_read_active():
        raise newException(IOError, "history flush inside a read transaction")

proc read_stored(repoDir, pathKey: string, forWrite: bool): Stored {.gcsafe.} =
    let bag = ChainBag(path: pathKey, forWrite: forWrite)
    if record_read_active():
        bag.stored = load_chain(current_record_view(), pathKey, forWrite)
        return bag.stored
    let dir = must_open(repoDir)
    let err = lmdb_with_read(dir, proc(view: LmdbView): string {.gcsafe.} =
        bag.stored = load_chain(view, bag.path, bag.forWrite)
        "")
    if err.len > 0 and bag.stored.err.len == 0:
        bag.stored.err = err
    bag.stored

proc raise_if(err: string) {.inline.} =
    if err.len > 0:
        raise newException(IOError, err)

proc truncate_tip(hist: seq[string], tipOid: string): seq[string] {.gcsafe.} =
    if tipOid.len == 0:
        return hist
    if hist.len == 0:
        return @[tipOid]
    for i in countdown(hist.high, 0):
        if hist[i] == tipOid:
            return hist[0 .. i]
    @[tipOid]

proc get_path_history*(repoDir, pathKey: string, tipOid: string = ""): seq[string] {.gcsafe.} =
    let stored = read_stored(repoDir, pathKey, false)
    raise_if(stored.err)
    if stored.found and stored.oids.len > 0:
        return stored.oids
    if tipOid.len > 0:
        return @[tipOid]
    let head = load_head_commit_raw(resolve_repo_dir(repoDir))
    if head.ok:
        let found = lookup_commit_entry(resolve_repo_dir(repoDir), head.commit, pathKey)
        if found.found and found.oid.len > 0:
            return @[found.oid]
    @[]

proc get_path_history_at_commit*(repoDir: string, c: COMMIT, pathKey, tipOid: string): seq[string] {.gcsafe.} =
    if c.treeOid.len == 0 and c.commitContent.hasKey(pathKey) and c.commitContent[pathKey].len > 0:
        return truncate_tip(c.commitContent[pathKey], tipOid)
    let stored = read_stored(repoDir, pathKey, false)
    raise_if(stored.err)
    let hist = if stored.found: stored.oids else: @[]
    truncate_tip(hist, tipOid)

proc tip_len(view: LmdbView, pathKey, tip: string): tuple[n: int, err: string] {.gcsafe.} =
    let desc = read_desc(view, pathKey, false)
    if desc.err.len > 0:
        return (0, desc.err)
    if not desc.found or desc.count == 0:
        result.n = if tip.len > 0: 1 else: 0
        return
    if tip.len == 0:
        return (int(desc.count), "")
    let last = read_one(view, desc.digest, desc.count - 1)
    if last.err.len > 0:
        return (0, last.err)
    if last.oid == tip:
        return (int(desc.count), "")
    var i = int(desc.count) - 2
    while i >= 0:
        let rev = read_one(view, desc.digest, uint32(i))
        if rev.err.len > 0:
            return (0, rev.err)
        if rev.oid == tip:
            return (i + 1, "")
        dec i
    (1, "")

proc history_lengths_at_commit*(repoDir: string, c: COMMIT, pathKeys, tipOids: seq[string]): seq[int] {.gcsafe.} =
    let bag = LenBag(commit: c, keys: pathKeys, tips: tipOids, outp: newSeq[int](pathKeys.len))
    proc fill(view: LmdbView) {.gcsafe.} =
        for i in 0 ..< bag.keys.len:
            if bag.commit.treeOid.len == 0 and bag.commit.commitContent.hasKey(bag.keys[i]) and
                    bag.commit.commitContent[bag.keys[i]].len > 0:
                bag.outp[i] = truncate_tip(bag.commit.commitContent[bag.keys[i]], bag.tips[i]).len
                continue
            let n = tip_len(view, bag.keys[i], bag.tips[i])
            if n.err.len > 0:
                bag.err = n.err
                return
            bag.outp[i] = n.n
    if pathKeys.len == 0:
        return bag.outp
    if record_read_active():
        fill(current_record_view())
    else:
        let err = lmdb_with_read(must_open(repoDir), proc(view: LmdbView): string {.gcsafe.} =
            fill(view)
            "")
        if err.len > 0 and bag.err.len == 0:
            bag.err = err
    raise_if(bag.err)
    bag.outp

proc history_tip_mode*(repoDir, pathKey: string): string {.gcsafe.} =
    let stored = read_stored(repoDir, pathKey, false)
    raise_if(stored.err)
    if stored.found and stored.modes.len > 0: stored.modes[^1] else: modeRegular

proc history_stored*(repoDir, pathKey: string): bool {.gcsafe.} =
    let stored = read_stored(repoDir, pathKey, false)
    raise_if(stored.err)
    stored.found and stored.oids.len > 0

proc history_path_count*(repoDir: string): int {.gcsafe.} =
    let pairs = lmdb_pairs(must_open(repoDir), dbHistories)
    raise_if(pairs.err)
    for row in pairs.rows:
        if row.key.len == 32:
            inc result

proc init_history_write_batch*(repoDir: string): HistoryWriteBatch {.gcsafe.} =
    HistoryWriteBatch(repoDir: resolve_repo_dir(repoDir), ops: @[])

proc queue_history_append*(batch: var HistoryWriteBatch, pathKey, newOid: string,
        newMode: string = modeRegular, prevOid: string = "", prevMode: string = modeRegular,
        forceWrite: bool = false, dedupExisting: bool = false) =
    if newOid.len > 0:
        batch.ops.add(HistoryWriteOp(
            pathKey: pathKey, newOid: newOid, newMode: normalize_mode(newMode),
            prevOid: prevOid, prevMode: normalize_mode(prevMode),
            isDelete: false, forceWrite: forceWrite, dedupExisting: dedupExisting))

proc queue_history_preserve_deleted*(batch: var HistoryWriteBatch, pathKey, prevOid: string,
        prevMode: string = modeRegular) =
    if prevOid.len > 0:
        batch.ops.add(HistoryWriteOp(
            pathKey: pathKey, prevOid: prevOid, prevMode: normalize_mode(prevMode),
            isDelete: true))

proc flush_history_batch*(batch: var HistoryWriteBatch) {.gcsafe.} =
    if batch.ops.len == 0:
        return
    guard_flush()
    let dir = must_open(batch.repoDir)
    flushOps = batch.ops
    flushKind = 1
    reset_plan()
    try:
        run_apply_loop(dir)
    finally:
        flushKind = 0
        flushOps.setLen(0)
        reset_plan()
    batch.ops.setLen(0)

proc write_history_shard*(repoDir, pathKey: string, oids: seq[string],
        modes: seq[string] = @[]) {.gcsafe.} =
    if oids.len == 0:
        return
    guard_flush()
    let dir = must_open(repoDir)
    chainPath = pathKey
    chainOids = oids
    chainModes = modes
    flushKind = 2
    try:
        run_apply_loop(dir)
    finally:
        flushKind = 0
        chainPath = ""
        chainOids.setLen(0)
        chainModes.setLen(0)

proc copy_path_history*(repoDir, srcKey, dstKey, newOid: string,
        newMode: string = modeRegular, srcTipOid: string = "") {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    var chain = get_path_history(dir, srcKey, srcTipOid)
    if newOid.len > 0 and (chain.len == 0 or chain[^1] != newOid):
        chain.add(newOid)
    if chain.len > 0:
        write_history_shard(dir, dstKey, chain, @[normalize_mode(newMode)])

proc merge_v1_histories_to_shards*(repoDir: string, snapshot: Table[string, seq[string]]) {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    for path, hist in snapshot.pairs:
        if hist.len == 0:
            continue
        let stored = read_stored(dir, path, false)
        raise_if(stored.err)
        if stored.found and stored.oids.len > 0:
            var cur = stored.oids
            var seen = toHashSet(cur)
            var changed = false
            for oid in hist:
                if oid.len > 0 and oid notin seen:
                    cur.add(oid)
                    seen.incl(oid)
                    changed = true
            if changed:
                write_history_shard(dir, path, cur)
        elif hist.len > 1:
            write_history_shard(dir, path, hist)

proc update_deleted_incremental*(repoDir: string, addedPaths, deletedPaths: openArray[string]) {.gcsafe.} =
    if addedPaths.len == 0 and deletedPaths.len == 0:
        return
    let dir = resolve_repo_dir(repoDir)
    var delSet = toHashSet(return_deleted(dir))
    var changed = false
    for p in addedPaths:
        if p in delSet:
            delSet.excl(p)
            changed = true
    for p in deletedPaths:
        if p notin delSet:
            delSet.incl(p)
            changed = true
    if not changed:
        return
    var ordered = newSeqOfCap[string](delSet.len)
    for p in delSet:
        ordered.add(p)
    ordered.sort()
    serialize_and_write_deleted(ordered, dir)

proc resolve_history_key*(repoDir, rawInput: string): string {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    let root = worktree_root(dir)
    let classed = classify_repo_path(rawInput, root)
    if classed.kind == pathOk and classed.key != ".":
        let candidate = classed.key
        if history_stored(dir, candidate):
            return candidate
        let head = load_head_commit_raw(dir)
        if head.ok and lookup_commit_entry(dir, head.commit, candidate).found:
            return candidate
        return candidate
    let bare = normalize_bare_repo_path(rawInput)
    if bare.kind == pathOk and bare.key != ".": bare.key else: rawInput
