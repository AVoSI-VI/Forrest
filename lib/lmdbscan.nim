## Cursor scans for LMDB named databases. Keys are copied out before the txn ends.

import lmdbabi, lmdbstore, lmdbtxn, binio

proc open_scan(repoDir: string, db: DbKind): tuple[env: LmdbEnv, txn, cursor: pointer, err: string] =
    result.env = lookup_env(repoDir)
    if result.env == nil:
        return (nil, nil, nil, "repository storage is not open")
    acquire_reader(result.env)
    let rc = mdb_txn_begin(result.env.handle, nil, MDB_RDONLY, addr result.txn)
    if rc != MDB_SUCCESS:
        release_reader(result.env)
        if map_full_or_resized(rc):
            let recovered = recover_map(result.env, rc, DefaultPage)
            if recovered.len > 0:
                return (nil, nil, nil, recovered)
            return open_scan(repoDir, db)
        return (nil, nil, nil, lmdb_error(rc))
    if not result.env.dbReady[db]:
        mdb_txn_abort(result.txn)
        release_reader(result.env)
        return (nil, nil, nil, MsgIncomplete)
    let oc = mdb_cursor_open(result.txn, result.env.dbis[db], addr result.cursor)
    if oc != MDB_SUCCESS:
        mdb_txn_abort(result.txn)
        release_reader(result.env)
        return (nil, nil, nil, lmdb_error(oc))

proc close_scan(env: LmdbEnv, txn, cursor: pointer) =
    if not cursor.isNil:
        mdb_cursor_close(cursor)
    if not txn.isNil:
        mdb_txn_abort(txn)
    if not env.isNil:
        release_reader(env)

proc scan_each(cursor: pointer, body: proc(key, val: string): string {.gcsafe.}): string {.gcsafe.} =
    var k, d: MdbVal
    var step = mdb_cursor_get(cursor, addr k, addr d, MDB_FIRST)
    while step == MDB_SUCCESS:
        let key = take_val(k)
        let val = take_val(d)
        let err = body(key, val)
        if err.len > 0:
            return err
        step = mdb_cursor_get(cursor, addr k, addr d, MDB_NEXT)
    if step != MDB_NOTFOUND and step != MDB_SUCCESS:
        return lmdb_error(step)

proc view_each*(view: LmdbView, db: DbKind,
        body: proc(key, val: string): string {.gcsafe.}): string {.gcsafe.} =
    ## Copies each pair out before `body` runs. `body` returns an error to stop.
    if view.txn.isNil or view.env == nil or not view.env.dbReady[db]:
        return MsgIncomplete
    var cursor: pointer
    let oc = mdb_cursor_open(view.txn, view.env.dbis[db], addr cursor)
    if oc != MDB_SUCCESS:
        return lmdb_error(oc)
    defer: mdb_cursor_close(cursor)
    scan_each(cursor, body)

proc lmdb_each*(repoDir: string, db: DbKind,
        body: proc(key, val: string): string {.gcsafe.}): string {.gcsafe.} =
    let opened = open_scan(repoDir, db)
    if opened.err.len > 0:
        return opened.err
    result = scan_each(opened.cursor, body)
    close_scan(opened.env, opened.txn, opened.cursor)

proc lmdb_pairs*(repoDir: string, db: DbKind): tuple[rows: seq[tuple[key, val: string]], err: string] {.gcsafe.} =
    let opened = open_scan(repoDir, db)
    if opened.err.len > 0:
        return (@[], opened.err)
    var k, d: MdbVal
    var rows: seq[tuple[key, val: string]] = @[]
    var step = mdb_cursor_get(opened.cursor, addr k, addr d, MDB_FIRST)
    while step == MDB_SUCCESS:
        rows.add((take_val(k), take_val(d)))
        step = mdb_cursor_get(opened.cursor, addr k, addr d, MDB_NEXT)
    close_scan(opened.env, opened.txn, opened.cursor)
    if step != MDB_NOTFOUND and step != MDB_SUCCESS:
        return (@[], lmdb_error(step))
    (rows: rows, err: "")

proc lmdb_count*(repoDir: string, db: DbKind): tuple[n: int, err: string] {.gcsafe.} =
    let opened = open_scan(repoDir, db)
    if opened.err.len > 0:
        return (0, opened.err)
    var k, d: MdbVal
    var step = mdb_cursor_get(opened.cursor, addr k, addr d, MDB_FIRST)
    while step == MDB_SUCCESS:
        inc result.n
        step = mdb_cursor_get(opened.cursor, addr k, addr d, MDB_NEXT)
    close_scan(opened.env, opened.txn, opened.cursor)
    if step != MDB_NOTFOUND and step != MDB_SUCCESS:
        return (0, lmdb_error(step))

proc raw_has_hex_prefix(key, prefix: string): bool =
    let need = (prefix.len + 1) div 2
    if key.len < need:
        return false
    let fullBytes = prefix.len div 2
    for i in 0 ..< fullBytes:
        let hi = hex_nibble(prefix[i * 2])
        let lo = hex_nibble(prefix[i * 2 + 1])
        if hi < 0 or lo < 0 or uint8(key[i]) != uint8((hi shl 4) or lo):
            return false
    if prefix.len mod 2 == 1:
        let hi = hex_nibble(prefix[^1])
        if hi < 0 or int(uint8(key[fullBytes]) shr 4) != hi:
            return false
    true

proc prefix_start_key(prefix: string): string =
    result = newString(32)
    var i = 0
    var o = 0
    while i + 1 < prefix.len and o < 32:
        let hi = hex_nibble(prefix[i])
        let lo = hex_nibble(prefix[i + 1])
        if hi < 0 or lo < 0:
            return ""
        result[o] = chr((hi shl 4) or lo)
        i += 2
        inc o
    if i < prefix.len and o < 32:
        let hi = hex_nibble(prefix[i])
        if hi < 0:
            return ""
        result[o] = chr(hi shl 4)

proc lmdb_prefix_hex*(repoDir: string, db: DbKind, prefix: string): tuple[hexes: seq[string], err: string] {.gcsafe.} =
    ## Keys are raw bytes. `prefix` is a hex digit string. Scan stops past the range.
    if prefix.len == 0:
        return
    let start = prefix_start_key(prefix)
    if start.len != 32:
        return (@[], "invalid oid prefix")
    let opened = open_scan(repoDir, db)
    if opened.err.len > 0:
        return (@[], opened.err)
    var k = set_val(start)
    var d: MdbVal
    var step = mdb_cursor_get(opened.cursor, addr k, addr d, MDB_SET_RANGE)
    while step == MDB_SUCCESS:
        let key = take_val(k)
        if not raw_has_hex_prefix(key, prefix):
            break
        if key.len == 32:
            var raw: array[32, uint8]
            copyMem(addr raw[0], unsafeAddr key[0], 32)
            result.hexes.add(raw32_to_hex(raw))
        step = mdb_cursor_get(opened.cursor, addr k, addr d, MDB_NEXT)
    close_scan(opened.env, opened.txn, opened.cursor)
    if step != MDB_NOTFOUND and step != MDB_SUCCESS:
        return (@[], lmdb_error(step))

type
    NamedCount* = object
        name*: string
        entries*: int

    LmdbCapacity* = object
        mapBytes*: uint64
        usedBytes*: uint64
        counts*: seq[NamedCount]
        err*: string

proc lmdb_capacity*(repoDir: string): LmdbCapacity {.gcsafe.} =
    ## Map capacity and per-database entry counts from LMDB headers. Does not walk keys.
    let env = lookup_env(repoDir)
    if env == nil or not env.alive or env.handle.isNil:
        return LmdbCapacity(err: "repository storage is not open")
    var info: MdbEnvInfo
    if mdb_env_info(env.handle, addr info) != MDB_SUCCESS:
        return LmdbCapacity(err: "mdb_env_info failed")
    result.mapBytes = uint64(info.me_mapsize)
    let page = if env.pageSize > 0: env.pageSize else: DefaultPage
    result.usedBytes = (uint64(info.me_last_pgno) + 1) * page
    acquire_reader(env)
    var txn: pointer
    let rc = mdb_txn_begin(env.handle, nil, MDB_RDONLY, addr txn)
    if rc != MDB_SUCCESS:
        release_reader(env)
        result.err = lmdb_error(rc)
        return
    for kind in DbKind:
        if not env.dbReady[kind]:
            continue
        var stat: MdbStat
        let sc = mdb_stat(txn, env.dbis[kind], addr stat)
        if sc != MDB_SUCCESS:
            mdb_txn_abort(txn)
            release_reader(env)
            result.err = lmdb_error(sc)
            return
        result.counts.add(NamedCount(name: $db_name(kind), entries: int(stat.ms_entries)))
    mdb_txn_abort(txn)
    release_reader(env)
