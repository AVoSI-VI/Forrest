## Binary keys and values for LMDB per-file histories.

import ../TYPEDEFS/indexObj
import binio, filehasher, lmdbstore, lmdbtxn

type
    Stored* = object
        found*: bool
        digest*, path*: string
        count*: uint32
        oids*, modes*: seq[string]
        err*: string

const RevPutBytes = 36 + 33

proc history_shard_oid*(pathKey: string): string {.gcsafe.} =
    hash_contents_for_OID("path:" & pathKey)

proc digest_key(pathKey: string): tuple[ok: bool, key: string] {.gcsafe.} =
    var raw: array[32, uint8]
    if not hex_to_raw32(history_shard_oid(pathKey), raw):
        return
    result.ok = true
    result.key = newString(32)
    copyMem(addr result.key[0], unsafeAddr raw[0], 32)

proc revision_key(digest: string, index: uint32): string {.gcsafe.} =
    result = newString(32)
    if digest.len == 32:
        copyMem(addr result[0], unsafeAddr digest[0], 32)
    put_u32_be(result, index)

proc encode_descriptor(path: string, count: uint32): string {.gcsafe.} =
    put_str_u32(result, path)
    put_u32(result, count)

proc decode_descriptor(val: string): tuple[path: string, count: uint32, err: string] {.gcsafe.} =
    var pos = 0
    try:
        result.path = read_str_u32(val, pos)
        result.count = read_u32(val, pos)
    except CatchableError:
        return ("", 0'u32, "truncated history descriptor")
    if pos != val.len:
        return ("", 0'u32, "truncated history descriptor")

proc encode_revision(oid, mode: string): tuple[val, err: string] {.gcsafe.} =
    var raw: array[32, uint8]
    if not hex_to_raw32(oid, raw):
        return ("", "invalid oid")
    result.val = newString(32)
    copyMem(addr result.val[0], unsafeAddr raw[0], 32)
    put_u8(result.val, mode_to_byte(mode))

proc decode_revision(val: string): tuple[oid, mode, err: string] {.gcsafe.} =
    if val.len != 33:
        return ("", "", "truncated history revision")
    let b = uint8(val[32])
    if b != ModeByteRegular and b != ModeByteSymlink:
        return ("", "", "invalid history mode")
    var raw: array[32, uint8]
    copyMem(addr raw[0], unsafeAddr val[0], 32)
    (raw32_to_hex(raw), byte_to_mode(b), "")

proc read_one*(view: LmdbView, digest: string, index: uint32): tuple[oid, mode, err: string] {.gcsafe.} =
    let got = view_fetch(view, dbHistories, revision_key(digest, index))
    if got.err.len > 0:
        return ("", "", got.err)
    if not got.found:
        return ("", "", "missing history revision")
    decode_revision(got.val)

proc read_desc*(view: LmdbView, pathKey: string, forWrite: bool): Stored {.gcsafe.} =
    let dig = digest_key(pathKey)
    if not dig.ok:
        result.err = "invalid history path"
        return
    result.digest = dig.key
    let got = view_fetch(view, dbHistories, dig.key)
    if got.err.len > 0:
        result.err = got.err
        return
    if not got.found:
        return
    let desc = decode_descriptor(got.val)
    if desc.err.len > 0:
        result.err = desc.err
        return
    if desc.path != pathKey:
        if forWrite:
            result.err = "history path digest collision"
        return
    result.found = true
    result.path = desc.path
    result.count = desc.count

proc load_chain*(view: LmdbView, pathKey: string, forWrite: bool): Stored {.gcsafe.} =
    result = read_desc(view, pathKey, forWrite)
    if result.err.len > 0 or not result.found:
        return
    result.oids = newSeq[string](int(result.count))
    result.modes = newSeq[string](int(result.count))
    for i in 0 ..< int(result.count):
        let rev = read_one(view, result.digest, uint32(i))
        if rev.err.len > 0:
            result.err = rev.err
            result.found = false
            return
        result.oids[i] = rev.oid
        result.modes[i] = rev.mode

proc push_rev*(chain: var Stored, oid, mode: string): string {.gcsafe.} =
    if chain.count == high(uint32):
        return "history revision count overflow"
    chain.oids.add(oid)
    chain.modes.add(normalize_mode(mode))
    inc chain.count

proc mode_for*(i, n: int, modes: seq[string]): string {.gcsafe.} =
    if modes.len == n and i < modes.len:
        return normalize_mode(modes[i])
    if modes.len >= 1 and i == n - 1:
        return normalize_mode(modes[^1])
    modeRegular

proc desc_put_bytes(path: string): int {.inline.} =
    32 + 8 + path.len

proc fits(opsLen, nbytes, addOps, addBytes: int): bool {.inline.} =
    addOps <= MaxBatchRecords - opsLen and addBytes <= MaxBatchBytes and
        nbytes <= MaxBatchBytes - addBytes

proc emit_suffix*(view: LmdbView, pathKey, digest: string, oldCount: uint32,
        oids, modes: seq[string], ops: var seq[LmdbOp], nbytes: var int): tuple[err: string, stop: bool] {.gcsafe.} =
    if int(oldCount) > oids.len:
        return ("history revision conflict", true)
    let remain = oids.len - int(oldCount)
    if remain <= 0:
        return
    var take = remain
    while take > 0 and not fits(ops.len, nbytes, take + 1, take * RevPutBytes + desc_put_bytes(pathKey)):
        dec take
    if take == 0:
        if ops.len > 0:
            return ("", true)
        return ("batch exceeds record or byte limit", true)
    if uint64(oldCount) + uint64(take) > uint64(high(uint32)):
        return ("history revision count overflow", true)
    for i in 0 ..< take:
        let idx = oldCount + uint32(i)
        let key = revision_key(digest, idx)
        let got = view_fetch(view, dbHistories, key)
        if got.err.len > 0:
            return (got.err, true)
        let at = int(idx)
        if got.found:
            let decoded = decode_revision(got.val)
            if decoded.err.len > 0:
                return (decoded.err, true)
            if decoded.oid != oids[at]:
                return ("history revision conflict", true)
        else:
            if at >= modes.len:
                return ("history revision conflict", true)
            let enc = encode_revision(oids[at], modes[at])
            if enc.err.len > 0:
                return (enc.err, true)
            ops.add(LmdbOp(db: dbHistories, key: key, val: enc.val))
            nbytes += key.len + enc.val.len
    let desc = encode_descriptor(pathKey, oldCount + uint32(take))
    ops.add(LmdbOp(db: dbHistories, key: digest, val: desc))
    nbytes += digest.len + desc.len
    ("", take < remain)
