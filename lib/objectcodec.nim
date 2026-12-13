import std/os

import zippy

import binio

export next_tmp_seq, oid_shard_byte, shard_hex_name

const
    frzMagic* = "FRZ1"
    ShardHexDigits* = LowerHexDigits

proc encode_object*(raw: string, compressOn: bool): string {.gcsafe.} =
    ## `FRZ1` plus zlib when compression is on. Otherwise the raw bytes.
    if not compressOn:
        return raw
    frzMagic & zippy.compress(raw, dataFormat = dfZlib)

proc decode_object*(stored: string): string {.gcsafe.} =
    ## Reverses `encode_object` using zero-copy pointer decompression.
    ## Legacy plaintext, including a false `FRZ1` prefix, is returned as-is.
    if stored.len >= frzMagic.len and has_magic4(stored, frzMagic):
        let payloadLen = stored.len - frzMagic.len
        try:
            if payloadLen == 0:
                return zippy.uncompress("", dataFormat = dfZlib)
            return zippy.uncompress(unsafeAddr stored[frzMagic.len], payloadLen, dataFormat = dfZlib)
        except CatchableError:
            return stored
    stored

proc is_valid_frz_wire*(stored: string): bool {.inline, gcsafe.} =
    ## True when `stored` carries an `FRZ1` magic prefix plus a valid 2-byte zlib header.
    if stored.len < 10 or not has_magic4(stored, frzMagic):
        return false
    let cmf = uint8(stored[4])
    let flg = uint8(stored[5])
    (cmf and 0x0f'u8) == 8'u8 and (cmf shr 4) <= 7'u8 and
        (((uint16(cmf) shl 8) + uint16(flg)) mod 31'u16) == 0'u16

proc kind_sharded_path*(kindDir, oid: string): string {.inline, gcsafe.} =
    if oid.len >= 3:
        return kindDir / oid[0 .. 1] / oid[2 .. ^1]
    ""

proc kind_legacy_path*(kindDir, oid: string): string {.inline, gcsafe.} =
    kindDir / oid

proc has_sharded_in*(kindDir, oid: string, checkLegacy: bool): bool {.inline, gcsafe.} =
    if oid.len == 0:
        return false
    if oid.len >= 3 and fileExists(kindDir / oid[0 .. 1] / oid[2 .. ^1]):
        return true
    if checkLegacy:
        return fileExists(kindDir / oid)
    false

proc has_sharded_in*(kindDir, oid: string): bool {.inline, gcsafe.} =
    has_sharded_in(kindDir, oid, true)

proc ensure_all_shard_dirs*(baseDir: string, ensured: var set[uint8]) {.gcsafe.} =
    ## Creates `baseDir/00` .. `baseDir/ff` once. Later writes skip per-shard `createDir`.
    createDir(baseDir)
    for i in 0 .. 255:
        let b = uint8(i)
        if b notin ensured:
            createDir(baseDir / shard_hex_name(b))
            ensured.incl(b)

proc write_object_atomic*(dest, payload: string, pid, workerId, seqNo: int) {.gcsafe.} =
    ## Writes an immutable content-addressed object via unique temp-and-rename so
    ## concurrent writers hashing identical blobs never race or corrupt the object.
    let tmp = make_tmp_path(dest, pid, workerId, seqNo)
    try:
        writeFile(tmp, payload)
    except CatchableError:
        cleanup_tmp_file(tmp)
        raise
    try:
        moveFile(tmp, dest)
    except CatchableError:
        cleanup_tmp_file(tmp)
        if not fileExists(dest):
            raise

proc has_sharded_kind*(repoDir, kind, oid: string): bool {.gcsafe.} =
    has_sharded_in(repoDir / kind, oid)

proc read_stored_sharded_kind*(repoDir, kind, oid: string): string {.gcsafe.} =
    let kindDir = repoDir / kind
    let sharded = kind_sharded_path(kindDir, oid)
    if sharded.len > 0 and fileExists(sharded):
        return readFile(sharded)
    let legacy = kind_legacy_path(kindDir, oid)
    if fileExists(legacy):
        return readFile(legacy)
    raise newException(IOError, "cannot open: " & oid)

proc read_sharded_kind*(repoDir, kind, oid: string): string {.gcsafe.} =
    decode_object(read_stored_sharded_kind(repoDir, kind, oid))

proc stored_to_wire*(stored: string): string {.inline, gcsafe.} =
    ## `FRZ1` bytes pass through. Anything else is decoded and recompressed for the wire.
    if is_valid_frz_wire(stored):
        return stored
    encode_object(decode_object(stored), true)

proc read_wire_sharded_kind*(repoDir, kind, oid: string): string {.gcsafe.} =
    ## Returns `FRZ1`-compressed wire bytes directly when already compressed on disk,
    ## avoiding redundant `uncompress` + `compress` round-trips during HTTP sync.
    stored_to_wire(read_stored_sharded_kind(repoDir, kind, oid))

proc write_sharded_kind*(repoDir, kind, oid, raw: string, compressOn: bool) {.gcsafe.} =
    let kindDir = repoDir / kind
    if has_sharded_in(kindDir, oid):
        return
    let sharded = kind_sharded_path(kindDir, oid)
    let dest = if sharded.len > 0: sharded else: kind_legacy_path(kindDir, oid)
    createDir(parentDir(dest))
    write_object_atomic(dest, encode_object(raw, compressOn),
        getCurrentProcessId(), 0, next_tmp_seq())

proc write_verified_sharded_in*(kindDir, oid, wire, raw: string, compressOn: bool,
        ensured: var set[uint8], pid: int) {.gcsafe.} =
    ## Writes a hash-verified object into `kindDir`, reusing `wire` directly when
    ## compression is enabled and `wire` is already in `FRZ1` format.
    if has_sharded_in(kindDir, oid):
        return
    ensure_shard_dir(kindDir, oid, ensured)
    let sharded = kind_sharded_path(kindDir, oid)
    let dest = if sharded.len > 0: sharded else: kind_legacy_path(kindDir, oid)
    let payload = if compressOn and is_valid_frz_wire(wire): wire
                  else: encode_object(raw, compressOn)
    write_object_atomic(dest, payload, pid, 0, next_tmp_seq())
