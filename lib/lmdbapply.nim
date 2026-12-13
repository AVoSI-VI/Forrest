## Included by lmdbtxn. One write transaction that re-reads, then puts, then commits.
## On map growth the builder runs again. It must not touch refs, hooks, or other files.

proc resume_after_map(env: LmdbEnv, rc: cint, pending: uint64, stalled: var bool): string =
    let before = env.mapSize
    drop_active(env)
    result = recover_map(env, rc, pending)
    if result.len > 0:
        return
    if env.mapSize <= before:
        if stalled:
            return "map growth made no progress"
        stalled = true
    else:
        stalled = false
    acquire_reader(env)

proc lmdb_apply*(repoDir: string, build: proc(view: LmdbView): tuple[ops: seq[LmdbOp], err: string] {.gcsafe.}): tuple[err: string, wrote: bool] {.gcsafe.} =
    ## Runs `build` inside the write transaction. An empty op list commits nothing.
    let env = lookup_env(repoDir)
    if env == nil or not env.alive:
        return ("repository storage is not open", false)
    acquire_writer(env)
    defer: release_writer(env)
    var stalled = false
    while true:
        var txn: pointer
        var rc = mdb_txn_begin(env.handle, nil, 0, addr txn)
        if rc != MDB_SUCCESS:
            if not map_full_or_resized(rc):
                return (lmdb_error(rc), false)
            let grew = resume_after_map(env, rc, DefaultPage, stalled)
            if grew.len > 0:
                return (grew, false)
            continue
        let openedHere = not env.dbReady[dbMeta]
        if openedHere:
            rc = open_dbis(env, txn, true)
            if rc != MDB_SUCCESS:
                mdb_txn_abort(txn)
                return (lmdb_error(rc), false)
        let view = LmdbView(env: env, txn: txn)
        var built: tuple[ops: seq[LmdbOp], err: string]
        try:
            built = build(view)
        except CatchableError as e:
            mdb_txn_abort(txn)
            if openedHere: clear_dbis(env)
            return (e.msg, false)
        if built.err.len > 0 or built.ops.len == 0:
            mdb_txn_abort(txn)
            if openedHere: clear_dbis(env)
            return (built.err, false)
        let limited = batch_limit_error(built.ops)
        if limited.len > 0:
            mdb_txn_abort(txn)
            if openedHere: clear_dbis(env)
            return (limited, false)
        var grewMid = false
        for op in built.ops:
            rc = apply_op(txn, env, op)
            if rc != MDB_SUCCESS:
                mdb_txn_abort(txn)
                if openedHere: clear_dbis(env)
                if not map_full_or_resized(rc):
                    return (lmdb_error(rc), false)
                let grew = resume_after_map(env, rc, pending_of(built.ops), stalled)
                if grew.len > 0:
                    return (grew, false)
                grewMid = true
                break
        if grewMid:
            continue
        if env.failWrites > 0:
            dec env.failWrites
            mdb_txn_abort(txn)
            if openedHere: clear_dbis(env)
            return ("injected write failure", false)
        rc = mdb_txn_commit(txn)
        if rc != MDB_SUCCESS:
            clear_dbis(env)
            if not map_full_or_resized(rc):
                return (lmdb_error(rc), false)
            let grew = resume_after_map(env, rc, pending_of(built.ops), stalled)
            if grew.len > 0:
                return (grew, false)
            continue
        env.stats.batches += 1
        env.stats.records += built.ops.len
        var nbytes = 0'i64
        for op in built.ops:
            nbytes += int64(op.key.len + op.val.len)
        env.stats.bytes += nbytes
        return ("", true)
