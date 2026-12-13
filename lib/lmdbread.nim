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
