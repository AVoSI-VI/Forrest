import std/[locks, monotimes, os, times]

import binio, lmdbabi, lmdbstore

proc acquire_reader(env: LmdbEnv) {.gcsafe.} =
    {.cast(gcsafe).}:
        withLock env.gate:
            while env.resizing:
                wait(env.cond, env.gate)
            inc env.active

proc release_reader(env: LmdbEnv) {.gcsafe.} =
    {.cast(gcsafe).}:
        withLock env.gate:
            dec env.active
            broadcast(env.cond)

proc acquire_writer(env: LmdbEnv) {.gcsafe.} =
    let t0 = getMonoTime()
    {.cast(gcsafe).}:
        withLock env.gate:
            while env.resizing or env.writerBusy:
                wait(env.cond, env.gate)
            env.writerBusy = true
            inc env.active
    env.stats.writerWaitNs += (getMonoTime() - t0).inNanoseconds
    if env.pauseMs > 0:
        let ms = env.pauseMs
        env.pauseMs = 0
        sleep(ms)

proc drop_active(env: LmdbEnv) {.gcsafe.} =
    {.cast(gcsafe).}:
        withLock env.gate:
            dec env.active
            broadcast(env.cond)

proc release_writer(env: LmdbEnv) {.gcsafe.} =
    {.cast(gcsafe).}:
        withLock env.gate:
            env.writerBusy = false
            if env.active > 0:
                dec env.active
            broadcast(env.cond)

proc begin_quiesce(env: LmdbEnv) {.gcsafe.} =
    {.cast(gcsafe).}:
        withLock env.gate:
            env.resizing = true
            while env.active > 0:
                wait(env.cond, env.gate)

proc end_quiesce(env: LmdbEnv) {.gcsafe.} =
    {.cast(gcsafe).}:
        withLock env.gate:
            env.resizing = false
            broadcast(env.cond)

proc set_val(s: string): MdbVal {.inline.} =
    result.mv_size = csize_t(s.len)
    if s.len > 0:
        result.mv_data = unsafeAddr s[0]

proc take_val(v: MdbVal): string =
    let n = int(v.mv_size)
    if n <= 0:
        return ""
    result = newString(n)
    copyMem(addr result[0], v.mv_data, n)

proc put_filled(txn: pointer, dbi: cuint, key, val: string): cint =
    var k = set_val(key)
    if val.len == 0:
        var d = set_val(val)
        return mdb_put(txn, dbi, addr k, addr d, 0)
    var d: MdbVal
    d.mv_size = csize_t(val.len)
    result = mdb_put(txn, dbi, addr k, addr d, MDB_RESERVE)
    if result != MDB_SUCCESS:
        return result
    copyMem(d.mv_data, unsafeAddr val[0], val.len)
    return MDB_SUCCESS

proc apply_op(txn: pointer, env: LmdbEnv, op: LmdbOp): cint =
    if not env.dbReady[op.db]:
        return MDB_NOTFOUND
    var k = set_val(op.key)
    if op.delete:
        let rc = mdb_del(txn, env.dbis[op.db], addr k, nil)
        return if rc == MDB_NOTFOUND: MDB_SUCCESS else: rc
    else:
        put_filled(txn, env.dbis[op.db], op.key, op.val)

proc clear_dbis(env: LmdbEnv) =
    for kind in DbKind:
        env.dbReady[kind] = false

proc open_dbis(env: LmdbEnv, txn: pointer, create: bool): cint =
    let flags = if create: MDB_CREATE else: 0.cuint
    for kind in DbKind:
        var dbi: cuint
        result = mdb_dbi_open(txn, db_name(kind), flags, addr dbi)
        if result != MDB_SUCCESS:
            clear_dbis(env)
            return result
        env.dbis[kind] = dbi
        env.dbReady[kind] = true
    return MDB_SUCCESS

proc read_schema(env: LmdbEnv, txn: pointer): tuple[found: bool, rev: uint32, err: string] =
    if not env.dbReady[dbMeta]:
        return (false, 0, MsgIncomplete)
    var k = set_val(SchemaKey)
    var d: MdbVal
    let rc = mdb_get(txn, env.dbis[dbMeta], addr k, addr d)
    if rc == MDB_NOTFOUND:
        return (false, 0, "")
    if rc != MDB_SUCCESS:
        return (false, 0, lmdb_error(rc))
    let raw = take_val(d)
    if raw.len != 4:
        return (false, 0, MsgIncomplete)
    var pos = 0
    try:
        (true, read_u32(raw, pos), "")
    except CatchableError:
        (false, 0, MsgIncomplete)

proc map_full_or_resized(rc: cint): bool {.inline.} =
    rc == MDB_MAP_FULL or rc == MDB_MAP_RESIZED

proc next_map_size(current, pending, page: uint64): tuple[size: uint64, err: string] =
    if page == 0 or current == 0:
        return (0'u64, "map size cannot grow current " & $current & " page " & $page)
    if current > high(uint64) div 2:
        return (0'u64, "map size overflow")
    var target = current * 2
    if pending > high(uint64) - current - page:
        return (0'u64, "map size overflow")
    let need = current + pending + page
    if need > target:
        target = need
    let rem = target mod page
    if rem != 0:
        let add = page - rem
        if target > high(uint64) - add:
            return (0'u64, "map size overflow")
        target += add
    if target <= current:
        return (0'u64, "map size cannot grow")
    (target, "")

proc recover_map(env: LmdbEnv, reason: cint, pending: uint64): string =
    begin_quiesce(env)
    let held = acquire_resize_lock(env.canon)
    if not held.ok:
        end_quiesce(env)
        return "failed to lock storage/resize.lock"
    defer:
        release_resize_lock(held)
        end_quiesce(env)
    let before = read_map_size(env)
    if before > 0:
        env.mapSize = before
    if reason == MDB_MAP_RESIZED:
        let adopted = apply_map_size(env, 0)
        if adopted.len > 0:
            return adopted
        if env.mapSize > before:
            inc env.stats.resizeRetries
            return ""
    let base = if env.mapSize > 0: env.mapSize else: before
    let nxt = next_map_size(base, pending, env.pageSize)
    if nxt.err.len > 0:
        return nxt.err
    result = apply_map_size(env, nxt.size)
    if result.len == 0 and env.mapSize <= before:
        result = "map size cannot grow"
    elif result.len == 0:
        inc env.stats.resizeRetries

proc batch_limit_error(ops: openArray[LmdbOp]): string =
    if ops.len > MaxBatchRecords:
        return "batch exceeds record or byte limit"
    var n = 0
    for op in ops:
        if n > MaxBatchBytes - op.key.len - op.val.len and ops.len != 1:
            return "batch exceeds record or byte limit"
        n += op.key.len + op.val.len
    if n > MaxBatchBytes and ops.len != 1:
        return "batch exceeds record or byte limit"
    ""

proc pending_of(ops: openArray[LmdbOp]): uint64 =
    for op in ops:
        result += uint64(op.key.len + op.val.len) + 128
    if result < DefaultPage:
        result = DefaultPage

proc attempt_write(env: LmdbEnv, ops: openArray[LmdbOp], commit: bool): cint =
    var txn: pointer
    result = mdb_txn_begin(env.handle, nil, 0, addr txn)
    if result != MDB_SUCCESS:
        return result
    let openedHere = not env.dbReady[dbMeta]
    if openedHere:
        result = open_dbis(env, txn, true)
        if result != MDB_SUCCESS:
            mdb_txn_abort(txn)
            return result
    for op in ops:
        result = apply_op(txn, env, op)
        if result != MDB_SUCCESS:
            mdb_txn_abort(txn)
            if openedHere:
                clear_dbis(env)
            return result
    if not commit:
        mdb_txn_abort(txn)
        if openedHere:
            clear_dbis(env)
        return MDB_SUCCESS
    result = mdb_txn_commit(txn)
    if result != MDB_SUCCESS:
        clear_dbis(env)
proc lmdb_write*(repoDir: string, ops: openArray[LmdbOp], commit = true): string {.gcsafe.} =
    let env = lookup_env(repoDir)
    if env == nil or not env.alive:
        return "repository storage is not open"
    let limited = batch_limit_error(ops)
    if limited.len > 0:
        return limited
    let pending = pending_of(ops)
    acquire_writer(env)
    var stalled = false
    var committed = false
    while true:
        let rc = attempt_write(env, ops, commit)
        if rc == MDB_SUCCESS:
            committed = commit
            break
        if not map_full_or_resized(rc):
            release_writer(env)
            return lmdb_error(rc)
        let before = env.mapSize
        drop_active(env)
        let recovered = recover_map(env, rc, pending)
        if recovered.len > 0:
            release_writer(env)
            return recovered
        if env.mapSize <= before:
            if stalled:
                release_writer(env)
                return "map growth made no progress"
            stalled = true
        else:
            stalled = false
        acquire_reader(env)
    if committed:
        env.stats.batches += 1
        env.stats.records += ops.len
        var nbytes = 0'i64
        for op in ops:
            nbytes += int64(op.key.len + op.val.len)
        env.stats.bytes += nbytes
    release_writer(env)
    ""
proc drop_unformatted(dir: string, env: LmdbEnv) =
    unregister_env(env)
    destroy_env(env)
    if not fileExists(format_path(dir)) and dirExists(storage_dir(dir)):
        try:
            removeDir(storage_dir(dir))
        except CatchableError:
            discard
proc open_existing(dir: string): string =
    let live = lookup_env(dir)
    if live != nil:
        return ""
    let opened = open_raw_env(dir, 0, false)
    if opened.err.len > 0:
        return MsgIncomplete & ": " & opened.err
    var txn: pointer
    acquire_reader(opened.env)
    var rc = mdb_txn_begin(opened.env.handle, nil, MDB_RDONLY, addr txn)
    if map_full_or_resized(rc):
        release_reader(opened.env)
        let recovered = recover_map(opened.env, rc, DefaultPage)
        if recovered.len > 0:
            destroy_env(opened.env)
            return recovered
        rc = mdb_txn_begin(opened.env.handle, nil, MDB_RDONLY, addr txn)
        if rc != MDB_SUCCESS:
            destroy_env(opened.env)
            return MsgIncomplete & ": " & lmdb_error(rc)
        acquire_reader(opened.env)
    elif rc != MDB_SUCCESS:
        release_reader(opened.env)
        destroy_env(opened.env)
        return MsgIncomplete & ": " & lmdb_error(rc)
    rc = open_dbis(opened.env, txn, false)
    var schemaOk = false
    var schemaErr = ""
    if rc == MDB_SUCCESS:
        let schema = read_schema(opened.env, txn)
        schemaOk = schema.found and schema.rev == SchemaRevision and schema.err.len == 0
        schemaErr = schema.err
    if rc != MDB_SUCCESS or not schemaOk:
        mdb_txn_abort(txn)
        release_reader(opened.env)
        destroy_env(opened.env)
        if schemaErr.len > 0: schemaErr else: MsgIncomplete
    else:
        # Commit even a read txn so named DBI handles stay valid.
        let committed = mdb_txn_commit(txn)
        release_reader(opened.env)
        if committed != MDB_SUCCESS:
            destroy_env(opened.env)
            lmdb_error(committed)
        else:
            let published = register_env(opened.env)
            if published != opened.env:
                destroy_env(opened.env)
            ""
proc create_fresh(dir: string, mapSize: uint64): string =
    let size = if mapSize == 0: DefaultMapSize else: mapSize
    let opened = open_raw_env(dir, size, true)
    if opened.err.len > 0:
        drop_unformatted(dir, nil)
        return opened.err
    let published = register_env(opened.env)
    if published != opened.env:
        destroy_env(opened.env)
    let err = lmdb_write(dir, [LmdbOp(db: dbMeta, key: SchemaKey, val: schema_bytes())])
    if err.len > 0:
        drop_unformatted(dir, published)
        return err
    try:
        write_format_file(dir)
    except CatchableError as e:
        return e.msg
    ""
proc prepare_v2_repo*(repoDir: string, mapSize: uint64 = 0): string {.gcsafe.} =
    let dir = repo_canon(repoDir)
    case classify_repo_files(dir)
    of rfUnsupported: MsgUnsupported
    of rfIncomplete: MsgIncomplete
    of rfUnknownRev: MsgUnknownRev
    of rfV2: open_existing(dir)
    of rfFresh: create_fresh(dir, mapSize)
proc repo_support_error*(repoDir: string): string {.gcsafe.} =
    let dir = repo_canon(repoDir)
    case classify_repo_files(dir)
    of rfFresh: "not a Forrest repository"
    of rfUnsupported: MsgUnsupported
    of rfIncomplete: MsgIncomplete
    of rfUnknownRev: MsgUnknownRev
    of rfV2: open_existing(dir)
proc lmdb_get*(repoDir: string, db: DbKind, key: string): tuple[found: bool, val, err: string] {.gcsafe.} =
    let env = lookup_env(repoDir)
    if env == nil:
        return (false, "", "repository storage is not open")
    var attempts = 0
    while attempts < 8:
        inc attempts
        acquire_reader(env)
        var txn: pointer
        let rc = mdb_txn_begin(env.handle, nil, MDB_RDONLY, addr txn)
        if map_full_or_resized(rc):
            release_reader(env)
            let recovered = recover_map(env, rc, DefaultPage)
            if recovered.len > 0:
                return (false, "", recovered)
            continue
        if rc != MDB_SUCCESS:
            release_reader(env)
            return (false, "", lmdb_error(rc))
        if not env.dbReady[db]:
            mdb_txn_abort(txn)
            release_reader(env)
            return (false, "", MsgIncomplete)
        var k = set_val(key)
        var d: MdbVal
        let gr = mdb_get(txn, env.dbis[db], addr k, addr d)
        if gr == MDB_SUCCESS:
            result.found = true
            result.val = take_val(d)
        elif gr != MDB_NOTFOUND:
            result.err = lmdb_error(gr)
        mdb_txn_abort(txn)
        release_reader(env)
        return
    (false, "", "map growth made no progress")
proc lmdb_pairs*(repoDir: string, db: DbKind): tuple[rows: seq[tuple[key, val: string]], err: string] {.gcsafe.} =
    let env = lookup_env(repoDir)
    if env == nil:
        return (@[], "repository storage is not open")
    acquire_reader(env)
    var txn: pointer
    let rc = mdb_txn_begin(env.handle, nil, MDB_RDONLY, addr txn)
    if rc != MDB_SUCCESS:
        release_reader(env)
        if map_full_or_resized(rc):
            let recovered = recover_map(env, rc, DefaultPage)
            if recovered.len > 0:
                return (@[], recovered)
            return lmdb_pairs(repoDir, db)
        return (@[], lmdb_error(rc))
    if not env.dbReady[db]:
        mdb_txn_abort(txn)
        release_reader(env)
        return (@[], MsgIncomplete)
    var cursor: pointer
    let oc = mdb_cursor_open(txn, env.dbis[db], addr cursor)
    if oc != MDB_SUCCESS:
        mdb_txn_abort(txn)
        release_reader(env)
        return (@[], lmdb_error(oc))
    var k, d: MdbVal
    var rows: seq[tuple[key, val: string]] = @[]
    var step = mdb_cursor_get(cursor, addr k, addr d, MDB_FIRST)
    while step == MDB_SUCCESS:
        rows.add((take_val(k), take_val(d)))
        step = mdb_cursor_get(cursor, addr k, addr d, MDB_NEXT)
    mdb_cursor_close(cursor)
    mdb_txn_abort(txn)
    release_reader(env)
    if step != MDB_NOTFOUND and step != MDB_SUCCESS:
        return (@[], lmdb_error(step))
    return (rows: rows, err: "")
proc lmdb_stats*(repoDir: string): LmdbStats {.gcsafe.} =
    let env = lookup_env(repoDir)
    if env != nil:
        result = env.stats
proc lmdb_fail_next_resize*(repoDir: string, n: int) {.gcsafe.} =
    let env = lookup_env(repoDir)
    if env != nil:
        env.failGrows = n
proc lmdb_pause_writer*(repoDir: string, ms: int) {.gcsafe.} =
    let env = lookup_env(repoDir)
    if env != nil:
        env.pauseMs = ms
proc lmdb_writer_busy*(repoDir: string): bool {.gcsafe.} =
    let env = lookup_env(repoDir)
    env != nil and env.writerBusy

type LmdbView* = object
    env*: LmdbEnv
    txn*: pointer
proc lmdb_with_read*(repoDir: string, body: proc(view: LmdbView): string {.gcsafe.}): string {.gcsafe.} =
    let env = lookup_env(repoDir)
    if env == nil:
        return "repository storage is not open"
    acquire_reader(env)
    var txn: pointer
    let rc = mdb_txn_begin(env.handle, nil, MDB_RDONLY, addr txn)
    if rc != MDB_SUCCESS:
        release_reader(env)
        return lmdb_error(rc)
    let view = LmdbView(env: env, txn: txn)
    try:
        result = body(view)
    finally:
        mdb_txn_abort(txn)
        release_reader(env)
proc view_get*(view: LmdbView, db: DbKind, key: string): tuple[found: bool, val: string] {.gcsafe.} =
    if view.txn.isNil or not view.env.dbReady[db]:
        return
    var k = set_val(key)
    var d: MdbVal
    let rc = mdb_get(view.txn, view.env.dbis[db], addr k, addr d)
    if rc == MDB_SUCCESS:
        (true, take_val(d))
    else:
        (false, "")
proc snapshot_repo*(srcDir, dstDir: string): string {.gcsafe.} =
    let src = repo_canon(srcDir)
    let dst = repo_canon(dstDir)
    if src == dst:
        return "cannot snapshot a repository onto itself"
    let support = repo_support_error(src)
    if support.len > 0:
        return support
    let env = lookup_env(src)
    if env == nil:
        return MsgIncomplete
    close_lmdb(dst)
    begin_quiesce(env)
    let held = acquire_resize_lock(src)
    if not held.ok:
        end_quiesce(env)
        return "failed to lock storage/resize.lock"
    try:
        copy_repo_files(src, dst)
        result = replace_storage_from(env, dst)
    except CatchableError as e:
        result = e.msg
    release_resize_lock(held)
    end_quiesce(env)
