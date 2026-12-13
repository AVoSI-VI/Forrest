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

proc view_put*(view: LmdbView, db: DbKind, key, val: string, flags: cuint = 0): cint {.gcsafe.} =
    ## Copies `val` into the write transaction. Map-full is latched on `writeState`.
    if view.writeState != nil and map_full_or_resized(view.writeState.rc):
        return view.writeState.rc
    if view.txn.isNil or view.env == nil or not view.env.dbReady[db] or key.len == 0:
        return MDB_BAD_VALSIZE
    var k = set_val(key)
    if val.len == 0:
        var d = set_val(val)
        result = mdb_put(view.txn, view.env.dbis[db], addr k, addr d, flags)
    else:
        var d: MdbVal
        d.mv_size = csize_t(val.len)
        result = mdb_put(view.txn, view.env.dbis[db], addr k, addr d, flags or MDB_RESERVE)
        if result == MDB_SUCCESS:
            copyMem(d.mv_data, unsafeAddr val[0], val.len)
    if view.writeState != nil:
        if result == MDB_SUCCESS:
            inc view.writeState.touched
            view.writeState.bytes += int64(key.len + val.len)
        elif map_full_or_resized(result):
            view.writeState.rc = result

proc view_del*(view: LmdbView, db: DbKind, key: string): cint {.gcsafe.} =
    ## Deletes one key. `MDB_NOTFOUND` is returned as-is so the caller can ignore a replay.
    if view.writeState != nil and map_full_or_resized(view.writeState.rc):
        return view.writeState.rc
    if view.txn.isNil or view.env == nil or not view.env.dbReady[db] or key.len == 0:
        return MDB_BAD_VALSIZE
    var k = set_val(key)
    result = mdb_del(view.txn, view.env.dbis[db], addr k, nil)
    if view.writeState != nil and map_full_or_resized(result):
        view.writeState.rc = result

proc view_clear*(view: LmdbView, db: DbKind): cint {.gcsafe.} =
    ## Empties `db` and keeps the handle. Rolls back with the transaction.
    if view.writeState != nil and map_full_or_resized(view.writeState.rc):
        return view.writeState.rc
    if view.txn.isNil or view.env == nil or not view.env.dbReady[db]:
        return MDB_BAD_VALSIZE
    result = mdb_drop(view.txn, view.env.dbis[db], 0)
    if view.writeState != nil and map_full_or_resized(result):
        view.writeState.rc = result

proc lmdb_fill*(repoDir: string, pending: uint64,
        fill: proc(view: LmdbView): string {.gcsafe.}): tuple[err: string, wrote: bool, records: int] {.gcsafe.} =
    ## One write transaction. `fill` puts directly and must be safe to run again
    ## after map growth. An error or a zero-record fill commits nothing.
    let env = lookup_env(repoDir)
    if env == nil or not env.alive:
        return ("repository storage is not open", false, 0)
    let room = if pending == 0: DefaultPage else: pending
    acquire_writer(env)
    defer: release_writer(env)
    var stalled = false
    while true:
        var txn: pointer
        var rc = mdb_txn_begin(env.handle, nil, 0, addr txn)
        if rc != MDB_SUCCESS:
            if not map_full_or_resized(rc):
                return (lmdb_error(rc), false, 0)
            let grew = resume_after_map(env, rc, room, stalled)
            if grew.len > 0:
                return (grew, false, 0)
            continue
        let openedHere = not env.dbReady[dbMeta]
        if openedHere:
            rc = open_dbis(env, txn, true)
            if rc != MDB_SUCCESS:
                mdb_txn_abort(txn)
                return (lmdb_error(rc), false, 0)
        let state = LmdbWriteState()
        let view = LmdbView(env: env, txn: txn, writeState: state)
        var fillErr = ""
        try:
            fillErr = fill(view)
        except CatchableError as e:
            mdb_txn_abort(txn)
            if openedHere: clear_dbis(env)
            return (e.msg, false, 0)
        if map_full_or_resized(state.rc):
            mdb_txn_abort(txn)
            if openedHere: clear_dbis(env)
            let grew = resume_after_map(env, state.rc, room, stalled)
            if grew.len > 0:
                return (grew, false, 0)
            continue
        if fillErr.len > 0 or state.touched == 0:
            mdb_txn_abort(txn)
            if openedHere: clear_dbis(env)
            return (fillErr, false, 0)
        if env.failWrites > 0:
            dec env.failWrites
            mdb_txn_abort(txn)
            if openedHere: clear_dbis(env)
            return ("injected write failure", false, 0)
        rc = mdb_txn_commit(txn)
        if rc != MDB_SUCCESS:
            clear_dbis(env)
            if not map_full_or_resized(rc):
                return (lmdb_error(rc), false, 0)
            let grew = resume_after_map(env, rc, room, stalled)
            if grew.len > 0:
                return (grew, false, 0)
            continue
        env.stats.batches += 1
        env.stats.records += state.touched
        env.stats.bytes += state.bytes
        return ("", true, state.touched)
