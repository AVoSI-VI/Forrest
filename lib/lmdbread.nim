## Included by lmdbtxn. Short read transactions and copied-out values.

type
    LmdbWriteState* = ref object
        rc*: cint
        touched*: int
        bytes*: int64

    LmdbView* = object
        env*: LmdbEnv
        txn*: pointer
        writeState*: LmdbWriteState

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

proc view_fetch*(view: LmdbView, db: DbKind, key: string): tuple[found: bool, val, err: string] {.gcsafe.} =
    ## Copies the value out. A missing key is not an error. Other LMDB failures are.
    if view.txn.isNil or not view.env.dbReady[db]:
        return (false, "", MsgIncomplete)
    var k = set_val(key)
    var d: MdbVal
    let rc = mdb_get(view.txn, view.env.dbis[db], addr k, addr d)
    if rc == MDB_SUCCESS:
        (true, take_val(d), "")
    elif rc == MDB_NOTFOUND:
        (false, "", "")
    else:
        (false, "", lmdb_error(rc))

proc view_get*(view: LmdbView, db: DbKind, key: string): tuple[found: bool, val: string] {.gcsafe.} =
    let got = view_fetch(view, db, key)
    (got.found, got.val)

proc view_exists*(view: LmdbView, db: DbKind, key: string): tuple[found: bool, err: string] {.gcsafe.} =
    ## Presence only. A missing key is not an error. The value is not copied.
    if view.txn.isNil or view.env == nil or not view.env.dbReady[db]:
        return (false, MsgIncomplete)
    var k = set_val(key)
    var d: MdbVal
    let rc = mdb_get(view.txn, view.env.dbis[db], addr k, addr d)
    if rc == MDB_SUCCESS:
        (true, "")
    elif rc == MDB_NOTFOUND:
        (false, "")
    else:
        (false, lmdb_error(rc))

proc lmdb_exists*(repoDir: string, db: DbKind, key: string): tuple[found: bool, err: string] {.gcsafe.} =
    ## One short read transaction. Does not copy the value.
    let env = lookup_env(repoDir)
    if env == nil:
        return (false, "repository storage is not open")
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
                return (false, recovered)
            continue
        if rc != MDB_SUCCESS:
            release_reader(env)
            return (false, lmdb_error(rc))
        if not env.dbReady[db]:
            mdb_txn_abort(txn)
            release_reader(env)
            return (false, MsgIncomplete)
        var k = set_val(key)
        var d: MdbVal
        let gr = mdb_get(txn, env.dbis[db], addr k, addr d)
        if gr == MDB_SUCCESS:
            result.found = true
        elif gr != MDB_NOTFOUND:
            result.err = lmdb_error(gr)
        mdb_txn_abort(txn)
        release_reader(env)
        return
    (false, "map growth made no progress")

type
    BlobProbe* = object
        envHandle*: pointer
        dbi*: cuint
        live*: bool

proc open_blob_probe*(repoDir: string): BlobProbe {.gcsafe.} =
    ## Opens the environment if needed and returns a POD handle for worker probes.
    if repo_support_error(repoDir).len > 0:
        return
    let env = lookup_env(repoDir)
    if env == nil or env.handle.isNil or not env.dbReady[dbObjects]:
        return
    BlobProbe(envHandle: env.handle, dbi: env.dbis[dbObjects], live: true)

proc pin_blob_readers*(repoDir: string, n: int) {.gcsafe.} =
    ## Holds `n` reader slots so a map resize waits until workers finish.
    if n <= 0:
        return
    let env = lookup_env(repoDir)
    if env == nil:
        return
    for _ in 0 ..< n:
        acquire_reader(env)

proc unpin_blob_readers*(repoDir: string, n: int) {.gcsafe.} =
    if n <= 0:
        return
    let env = lookup_env(repoDir)
    if env == nil:
        return
    for _ in 0 ..< n:
        release_reader(env)

proc begin_probe_txn*(probe: BlobProbe): pointer {.gcsafe.} =
    ## Caller already pinned a reader slot. Returns nil on failure.
    if not probe.live or probe.envHandle.isNil:
        return nil
    var txn: pointer
    if mdb_txn_begin(probe.envHandle, nil, MDB_RDONLY, addr txn) != MDB_SUCCESS:
        return nil
    txn

proc end_probe_txn*(txn: pointer) {.gcsafe.} =
    if not txn.isNil:
        mdb_txn_abort(txn)

proc probe_has_raw*(txn: pointer, dbi: cuint, oidRaw: array[32, uint8]): int {.gcsafe.} =
    ## 1 present, 0 absent, -1 I/O. Does not copy the value.
    if txn.isNil:
        return -1
    var key = oidRaw
    var k: MdbVal
    k.mv_size = 32
    k.mv_data = addr key[0]
    var d: MdbVal
    let rc = mdb_get(txn, dbi, addr k, addr d)
    if rc == MDB_SUCCESS: 1
    elif rc == MDB_NOTFOUND: 0
    else: -1
