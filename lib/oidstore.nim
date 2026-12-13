## Raw-OID tree and commit records in LMDB. One writer flushes owned batches.

import std/sets

import binio, filehasher, lmdbscan, lmdbstore, lmdbtxn, objectcodec, repopath

type
    RecordBatch* = object
        repoDir*: string
        pending*: seq[LmdbOp]
        seen*: HashSet[string]
        error*: string

var readView {.threadvar.}: LmdbView
var readDepth {.threadvar.}: int

proc record_read_active*(): bool {.inline, gcsafe.} =
    readDepth > 0

proc current_record_view*(): LmdbView {.inline, gcsafe.} =
    readView

proc borrow_record_view*(view: LmdbView, body: proc() {.gcsafe.}): string {.gcsafe.} =
    ## Runs `body` against an already-open transaction. Refuses a nested read.
    if readDepth > 0:
        return "head publish inside a read transaction"
    readView = view
    readDepth = 1
    try:
        body()
    finally:
        readDepth = 0
        readView = LmdbView()

proc raw_oid_key*(oid: string): tuple[ok: bool, key: string] {.gcsafe.} =
    var raw: array[32, uint8]
    if not hex_to_raw32(oid, raw):
        return
    result.ok = true
    result.key = newString(32)
    copyMem(addr result.key[0], unsafeAddr raw[0], 32)

proc oid_raw_key*(oidRaw: array[32, uint8]): string {.gcsafe.} =
    result = newString(32)
    copyMem(addr result[0], unsafeAddr oidRaw[0], 32)

proc seen_token(db: DbKind, key: string): string {.inline.} =
    chr(ord(db)) & key

proc opened_dir(repoDir: string): tuple[dir, err: string] =
    ## Opens the process-local environment when another process created the repo.
    result.dir = resolve_repo_dir(repoDir)
    if lookup_env(result.dir) == nil:
        result.err = repo_support_error(result.dir)

proc read_stored(repoDir: string, db: DbKind, oid: string): tuple[found: bool, stored, err: string] =
    let opened = opened_dir(repoDir)
    if opened.err.len > 0:
        return (false, "", opened.err)
    let keyed = raw_oid_key(oid)
    if not keyed.ok:
        return (false, "", "cannot open: " & oid)
    if readDepth > 0 and not readView.txn.isNil:
        let got = view_get(readView, db, keyed.key)
        return (got.found, got.val, "")
    let got = lmdb_get(opened.dir, db, keyed.key)
    (got.found, got.val, got.err)

proc has_db*(repoDir: string, db: DbKind, oid: string): bool {.gcsafe.} =
    ## Existence only. Does not copy the value. I/O errors are not "missing".
    let opened = opened_dir(repoDir)
    if opened.err.len > 0:
        return false
    let keyed = raw_oid_key(oid)
    if not keyed.ok:
        return false
    if readDepth > 0 and not readView.txn.isNil:
        let got = view_exists(readView, db, keyed.key)
        return got.err.len == 0 and got.found
    let got = lmdb_exists(opened.dir, db, keyed.key)
    got.err.len == 0 and got.found

proc get_logical*(repoDir: string, db: DbKind, oid: string): string {.gcsafe.} =
    let got = read_stored(resolve_repo_dir(repoDir), db, oid)
    if got.err.len > 0:
        raise newException(IOError, got.err)
    if not got.found:
        raise newException(IOError, "cannot open: " & oid)
    decode_object(got.stored)

proc get_wire_db*(repoDir: string, db: DbKind, oid: string): string {.gcsafe.} =
    let got = read_stored(resolve_repo_dir(repoDir), db, oid)
    if got.err.len > 0:
        raise newException(IOError, got.err)
    if not got.found:
        raise newException(IOError, "cannot open: " & oid)
    stored_to_wire(got.stored)

proc has_tree*(repoDir, oid: string): bool {.inline, gcsafe.} =
    has_db(repoDir, dbTrees, oid)

proc has_commit*(repoDir, oid: string): bool {.inline, gcsafe.} =
    has_db(repoDir, dbCommits, oid)

proc get_tree_raw*(repoDir, oid: string): string {.inline, gcsafe.} =
    get_logical(repoDir, dbTrees, oid)

proc get_commit_raw*(repoDir, oid: string): string {.inline, gcsafe.} =
    get_logical(repoDir, dbCommits, oid)

proc get_wire_tree*(repoDir, oid: string): string {.inline, gcsafe.} =
    get_wire_db(repoDir, dbTrees, oid)

proc get_wire_commit*(repoDir, oid: string): string {.inline, gcsafe.} =
    get_wire_db(repoDir, dbCommits, oid)

proc put_logical*(repoDir: string, db: DbKind, oid, logical: string, compressOn: bool): string {.gcsafe.} =
    let opened = opened_dir(repoDir)
    if opened.err.len > 0:
        return opened.err
    let dir = opened.dir
    let keyed = raw_oid_key(oid)
    if not keyed.ok:
        return "invalid oid"
    let payload = encode_object(logical, compressOn)
    lmdb_write(dir, [LmdbOp(db: db, key: keyed.key, val: payload, noOverwrite: true)])

proc commits_by_prefix*(repoDir, prefix: string): tuple[oids: seq[string], err: string] {.gcsafe.} =
    let opened = opened_dir(repoDir)
    if opened.err.len > 0:
        return (@[], opened.err)
    let found = lmdb_prefix_hex(opened.dir, dbCommits, prefix)
    (found.hexes, found.err)

proc count_records*(repoDir: string, db: DbKind): tuple[n: int, err: string] {.gcsafe.} =
    let opened = opened_dir(repoDir)
    if opened.err.len > 0:
        return (0, opened.err)
    lmdb_count(opened.dir, db)

proc with_record_read*(repoDir: string, body: proc() {.gcsafe.}): string {.gcsafe.} =
    ## One short read transaction for the calling thread. Nested calls reuse it.
    if readDepth > 0:
        body()
        return ""
    let opened = opened_dir(repoDir)
    if opened.err.len > 0:
        return opened.err
    let dir = opened.dir
    lmdb_with_read(dir, proc(view: LmdbView): string {.gcsafe.} =
        readView = view
        inc readDepth
        try:
            body()
        finally:
            dec readDepth
            readView = LmdbView()
        "")

proc init_record_batch*(repoDir: string): RecordBatch {.gcsafe.} =
    RecordBatch(repoDir: resolve_repo_dir(repoDir), pending: @[], seen: initHashSet[string]())

proc remember_encoded*(batch: var RecordBatch, db: DbKind, oidRaw: array[32, uint8],
        encoded: string) {.gcsafe.} =
    ## Empty values are stored. Callers that skip empty trees simply do not call this.
    if batch.error.len > 0:
        return
    let token = seen_token(db, oid_raw_key(oidRaw))
    if token in batch.seen:
        return
    batch.seen.incl(token)
    batch.pending.add(LmdbOp(db: db, key: oid_raw_key(oidRaw), val: encoded, noOverwrite: true))

proc remember_logical*(batch: var RecordBatch, db: DbKind, oid, logical: string,
        compressOn: bool) {.gcsafe.} =
    var raw: array[32, uint8]
    if not hex_to_raw32(oid, raw):
        batch.error = "invalid oid"
        return
    let payload = encode_object(logical, compressOn)
    remember_encoded(batch, db, raw, payload)

proc remember_payload*(batch: var RecordBatch, db: DbKind, oid, wire, raw: string,
        compressOn: bool) {.gcsafe.} =
    var oidRaw: array[32, uint8]
    if not hex_to_raw32(oid, oidRaw):
        batch.error = "invalid oid"
        return
    let payload = if compressOn and is_valid_frz_wire(wire): wire
                  else: encode_object(raw, compressOn)
    remember_encoded(batch, db, oidRaw, payload)

proc batch_has*(batch: RecordBatch, db: DbKind, oid: string): bool {.gcsafe.} =
    let keyed = raw_oid_key(oid)
    if not keyed.ok:
        return false
    if seen_token(db, keyed.key) in batch.seen:
        return true
    has_db(batch.repoDir, db, oid)

proc flush_ops(repoDir: string, ops: var seq[LmdbOp]): string =
    var i = 0
    while i < ops.len:
        var j = i
        var nbytes = 0
        while j < ops.len and (j - i) < MaxBatchRecords:
            let add = ops[j].key.len + ops[j].val.len
            if j > i and nbytes > MaxBatchBytes - add:
                break
            nbytes += add
            inc j
        if j == i:
            inc j
        let err = lmdb_write(repoDir, ops[i ..< j])
        if err.len > 0:
            return err
        i = j
    ops.setLen(0)
    ""

proc flush_record_batch*(batch: var RecordBatch): string {.gcsafe.} =
    if batch.error.len > 0:
        return batch.error
    let opened = opened_dir(batch.repoDir)
    if opened.err.len > 0:
        batch.error = opened.err
        return opened.err
    batch.repoDir = opened.dir
    result = flush_ops(batch.repoDir, batch.pending)
    if result.len > 0:
        batch.error = result

proc seal_tree*(raw: string, compressOn: bool): tuple[oid: string, oidRaw: array[32, uint8], encoded: string] {.gcsafe.} =
    result.oid = hash_contents_for_OID(raw)
    if not hex_to_raw32(result.oid, result.oidRaw):
        raise newException(ValueError, "invalid tree oid")
    result.encoded = encode_object(raw, compressOn)
