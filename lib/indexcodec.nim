import std/[algorithm, os, tables]

import jsony

import ../TYPEDEFS/indexObj
import binio

export binio

const
    FrixMagic = "FRIX"
    FrixVersion = 1'u32
    FrixMinRecordLen = 7      # pathLen(4) + action(1) + mode(1) + oidKind(1)

proc put_oid*(buf: var string, oid: string) =
    if oid.len == 0:
        put_u8(buf, 0'u8)
        return
    var raw32: array[32, uint8]
    if hex_to_raw32(oid, raw32):
        put_u8(buf, 1'u8)
        put_raw32(buf, raw32)
    else:
        if oid.len > int(high(uint16)):
            raise newException(ValueError, "OID exceeds maximum fallback length")
        put_u8(buf, 2'u8)
        put_u16(buf, uint16(oid.len))
        buf.add(oid)

proc read_oid*(raw: string, pos: var int): string =
    let kind = read_u8(raw, pos)
    case kind
    of 0'u8:
        result = ""
    of 1'u8:
        let bytes = read_raw32(raw, pos, "truncated raw OID")
        result = raw32_to_hex(bytes)
    of 2'u8:
        let n = int(read_u16(raw, pos))
        if pos + n > raw.len:
            raise newException(ValueError, "truncated fallback OID")
        result = if n == 0: "" else: raw[pos ..< pos + n]
        pos += n
    else:
        raise newException(ValueError, "invalid OID kind byte")

proc encode_index_bin*(index: Table[string, IndexEntry]): string =
    var items = newSeqOfCap[tuple[key: string, entry: IndexEntry]](index.len)
    for k, e in index.pairs:
        items.add((k, e))
    items.sort(proc(a, b: tuple[key: string, entry: IndexEntry]): int = cmp(a.key, b.key))
    result = newStringOfCap(12 + items.len * 64)
    result.add(FrixMagic)
    put_u32(result, FrixVersion)
    put_u32(result, uint32(items.len))
    for item in items:
        put_str_u32(result, item.key)
        put_u8(result, if item.entry.action == actionDelete: 1'u8 else: 0'u8)
        put_u8(result, mode_to_byte(item.entry.mode))
        put_oid(result, item.entry.oid)

proc decode_index_bin*(raw: string): Table[string, IndexEntry] =
    if raw.len < 12 or not has_magic4(raw, FrixMagic):
        raise newException(ValueError, "invalid index.bin magic")
    var pos = 4
    let ver = read_u32(raw, pos)
    if ver != FrixVersion:
        raise newException(ValueError, "unsupported index.bin version: " & $ver)
    let count = int(read_u32(raw, pos))
    if count < 0 or uint64(count) * uint64(FrixMinRecordLen) > uint64(raw.len - pos):
        raise newException(ValueError, "invalid index.bin entry count")
    result = initTable[string, IndexEntry](max(16, count))
    for _ in 0 ..< count:
        let path = read_str_u32(raw, pos)
        let actionByte = read_u8(raw, pos)
        let modeByte = read_u8(raw, pos)
        let oid = read_oid(raw, pos)
        let action = if actionByte == 1'u8: actionDelete else: actionAdd
        let mode = if action == actionDelete: "" else: byte_to_mode(modeByte)
        result[path] = IndexEntry(action: action, oid: oid, mode: mode)
    if pos != raw.len:
        raise newException(ValueError, "trailing bytes in index.bin")

proc index_bin_path*(repoDir: string): string =
    repoDir / "serialized" / "index.bin"

proc index_json_path*(repoDir: string): string =
    repoDir / "serialized" / "index.json"

proc read_index_file*(repoDir: string): Table[string, IndexEntry] =
    let binPath = index_bin_path(repoDir)
    if fileExists(binPath):
        let raw = readFile(binPath)
        if raw.len == 0:
            return initTable[string, IndexEntry]()
        return decode_index_bin(raw)
    let jsonPath = index_json_path(repoDir)
    if fileExists(jsonPath):
        let contents = readFile(jsonPath)
        if contents.len == 0:
            return initTable[string, IndexEntry]()
        return contents.fromJson(Table[string, IndexEntry])
    initTable[string, IndexEntry]()

proc write_index_file*(repoDir: string, index: Table[string, IndexEntry]) =
    let binPath = index_bin_path(repoDir)
    write_file_atomic(binPath, encode_index_bin(index))
    let jsonPath = index_json_path(repoDir)
    if fileExists(jsonPath):
        try:
            removeFile(jsonPath)
        except CatchableError:
            discard
