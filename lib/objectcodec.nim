import std/[atomics, os, strutils]

import zippy

const
    frzMagic* = "FRZ1"
    ShardHexDigits* = "0123456789abcdef"

var atomicTmpSeq: Atomic[int]

proc next_tmp_seq*(): int {.inline, gcsafe.} =
    atomicTmpSeq.fetchAdd(1)

proc hex_nibble_byte(ch: char): int {.inline, gcsafe.} =
    if ch >= '0' and ch <= '9':
        return ord(ch) - ord('0')
    if ch >= 'a' and ch <= 'f':
        return ord(ch) - ord('a') + 10
    -1

proc oid_shard_byte*(oid: string): int {.inline, gcsafe.} =
    if oid.len < 3:
        return -1
    let hi = hex_nibble_byte(oid[0])
    let lo = hex_nibble_byte(oid[1])
    if hi < 0 or lo < 0:
        return -1
    (hi shl 4) or lo

proc shard_hex_name*(b: uint8): string {.inline, gcsafe.} =
    result = newString(2)
    result[0] = ShardHexDigits[int(b shr 4)]
    result[1] = ShardHexDigits[int(b and 0x0f'u8)]

proc encode_object*(raw: string, compressOn: bool): string {.gcsafe.} =
    ## `FRZ1` plus zlib when compression is on. Otherwise the raw bytes.
    if not compressOn:
        return raw
    frzMagic & zippy.compress(raw, dataFormat = dfZlib)

proc decode_object*(stored: string): string {.gcsafe.} =
    ## Reverses `encode_object`. Legacy plaintext, including a false `FRZ1` prefix, is returned as-is.
    if stored.len >= frzMagic.len and stored.startsWith(frzMagic):
        try:
            return zippy.uncompress(stored[frzMagic.len .. ^1], dataFormat = dfZlib)
        except CatchableError:
            return stored
    stored

proc kind_sharded_path*(kindDir, oid: string): string {.inline, gcsafe.} =
    if oid.len >= 3:
        return kindDir / oid[0 .. 1] / oid[2 .. ^1]
    ""

proc kind_legacy_path*(kindDir, oid: string): string {.inline, gcsafe.} =
    kindDir / oid

proc has_sharded_in*(kindDir, oid: string): bool {.inline, gcsafe.} =
    if oid.len == 0:
        return false
    if oid.len >= 3 and fileExists(kindDir / oid[0 .. 1] / oid[2 .. ^1]):
        return true
    fileExists(kindDir / oid)

proc write_object_atomic*(dest, payload: string, pid, workerId, seqNo: int) {.gcsafe.} =
    ## Writes an immutable content-addressed object via unique temp-and-rename so
    ## concurrent writers hashing identical blobs never race or corrupt the object.
    let tmp = dest & ".tmp." & $pid & "." & $workerId & "." & $seqNo
    try:
        writeFile(tmp, payload)
    except CatchableError:
        if fileExists(tmp):
            try:
                removeFile(tmp)
            except CatchableError:
                discard
        raise
    try:
        moveFile(tmp, dest)
    except CatchableError:
        if fileExists(tmp):
            try:
                removeFile(tmp)
            except CatchableError:
                discard
        if not fileExists(dest):
            raise

proc has_sharded_kind*(repoDir, kind, oid: string): bool {.gcsafe.} =
    has_sharded_in(repoDir / kind, oid)

proc read_sharded_kind*(repoDir, kind, oid: string): string {.gcsafe.} =
    let kindDir = repoDir / kind
    let sharded = kind_sharded_path(kindDir, oid)
    if sharded.len > 0 and fileExists(sharded):
        return decode_object(readFile(sharded))
    let legacy = kind_legacy_path(kindDir, oid)
    if fileExists(legacy):
        return decode_object(readFile(legacy))
    raise newException(IOError, "cannot open: " & oid)

proc write_sharded_kind*(repoDir, kind, oid, raw: string, compressOn: bool) {.gcsafe.} =
    let kindDir = repoDir / kind
    if has_sharded_in(kindDir, oid):
        return
    let sharded = kind_sharded_path(kindDir, oid)
    let dest = if sharded.len > 0: sharded else: kind_legacy_path(kindDir, oid)
    createDir(parentDir(dest))
    write_object_atomic(dest, encode_object(raw, compressOn),
        getCurrentProcessId(), 0, next_tmp_seq())
