## Inline blob records in the `objects` database, keyed by raw 32-byte OIDs.

import binio, lmdbstore, lmdbtxn, objectcodec, oidstore, repopath

proc stage_encoded*(records: var RecordBatch, oidRaw: array[32, uint8],
        encoded: string) {.gcsafe.} =
    if records.error.len > 0:
        return
    if batch_has(records, dbObjects, raw32_to_hex(oidRaw)):
        return
    remember_encoded(records, dbObjects, oidRaw, encoded)

proc stage_logical*(records: var RecordBatch, oid, logical: string, compressOn: bool) {.gcsafe.} =
    var oidRaw: array[32, uint8]
    if not hex_to_raw32(oid, oidRaw):
        records.error = "invalid oid"
        return
    stage_encoded(records, oidRaw, encode_object(logical, compressOn))

proc stage_payload*(records: var RecordBatch, oid, wire, raw: string, compressOn: bool) {.gcsafe.} =
    var oidRaw: array[32, uint8]
    if not hex_to_raw32(oid, oidRaw):
        records.error = "invalid oid"
        return
    let encoded = if compressOn and is_valid_frz_wire(wire): wire
                  else: encode_object(raw, compressOn)
    stage_encoded(records, oidRaw, encoded)

proc load_encoded(repo, oid: string): tuple[encoded, err: string] {.gcsafe.} =
    let keyed = raw_oid_key(oid)
    if not keyed.ok:
        return ("", "cannot open: " & oid)
    let got = lmdb_get(repo, dbObjects, keyed.key)
    if got.err.len > 0:
        return ("", got.err)
    if not got.found:
        return ("", "cannot open: " & oid)
    (got.val, "")

proc open_repo(repoDir: string): tuple[dir, err: string] =
    result.dir = resolve_repo_dir(repoDir)
    result.err = repo_support_error(result.dir)

proc has_blob*(repoDir, oid: string): bool {.inline, gcsafe.} =
    has_db(repoDir, dbObjects, oid)

proc get_stored_blob*(repoDir, oid: string): string {.gcsafe.} =
    let opened = open_repo(repoDir)
    if opened.err.len > 0:
        raise newException(IOError, opened.err)
    let loaded = load_encoded(opened.dir, oid)
    if loaded.err.len > 0:
        raise newException(IOError, loaded.err)
    loaded.encoded

proc get_blob*(repoDir, oid: string): string {.gcsafe.} =
    decode_object(get_stored_blob(repoDir, oid))

proc get_wire_blob*(repoDir, oid: string): string {.gcsafe.} =
    stored_to_wire(get_stored_blob(repoDir, oid))

proc put_blob*(repoDir, oid, logical: string, compressOn: bool): string {.gcsafe.} =
    var records = init_record_batch(repoDir)
    stage_logical(records, oid, logical, compressOn)
    flush_record_batch(records)

proc forget_blob*(repoDir, oid: string): string {.gcsafe.} =
    let opened = open_repo(repoDir)
    if opened.err.len > 0:
        return opened.err
    let keyed = raw_oid_key(oid)
    if not keyed.ok:
        return "invalid oid"
    lmdb_write(opened.dir, [LmdbOp(db: dbObjects, key: keyed.key, delete: true)])
