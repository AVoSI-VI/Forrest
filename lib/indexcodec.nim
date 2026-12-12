import std/[algorithm, os, tables]

import jsony

import ../TYPEDEFS/indexObj
import objectcodec

const
    FrixMagic = "FRIX"
    FrixVersion = 1'u32
    HexDigits = "0123456789abcdef"
    ModeByteRegular* = 0'u8
    ModeByteSymlink* = 1'u8

proc mode_to_byte*(mode: string): uint8 {.inline, gcsafe.} =
    if is_symlink_mode(mode): ModeByteSymlink else: ModeByteRegular

proc byte_to_mode*(b: uint8): string {.inline, gcsafe.} =
    if b == ModeByteSymlink: modeSymlink else: modeRegular

proc put_u8*(buf: var string, v: uint8) =
    buf.add(chr(v))

proc put_u16*(buf: var string, v: uint16) =
    buf.add(chr(v and 0xff'u16))
    buf.add(chr((v shr 8) and 0xff'u16))

proc put_u32*(buf: var string, v: uint32) =
    buf.add(chr(v and 0xff'u32))
    buf.add(chr((v shr 8) and 0xff'u32))
    buf.add(chr((v shr 16) and 0xff'u32))
    buf.add(chr((v shr 24) and 0xff'u32))

proc put_u64*(buf: var string, v: uint64) =
    for i in 0 ..< 8:
        buf.add(chr((v shr (i * 8)) and 0xff'u64))

proc put_i32*(buf: var string, v: int32) =
    put_u32(buf, cast[uint32](v))

proc put_i64*(buf: var string, v: int64) =
    put_u64(buf, cast[uint64](v))

proc put_str_u32*(buf: var string, s: string) =
    put_u32(buf, uint32(s.len))
    buf.add(s)

proc read_u8*(raw: string, pos: var int): uint8 =
    if pos + 1 > raw.len:
        raise newException(ValueError, "truncated binary stream")
    result = uint8(raw[pos])
    inc pos

proc read_u16*(raw: string, pos: var int): uint16 =
    if pos + 2 > raw.len:
        raise newException(ValueError, "truncated binary stream")
    result = uint16(uint8(raw[pos])) or (uint16(uint8(raw[pos + 1])) shl 8)
    pos += 2

proc read_u32*(raw: string, pos: var int): uint32 =
    if pos + 4 > raw.len:
        raise newException(ValueError, "truncated binary stream")
    result = uint32(uint8(raw[pos])) or
        (uint32(uint8(raw[pos + 1])) shl 8) or
        (uint32(uint8(raw[pos + 2])) shl 16) or
        (uint32(uint8(raw[pos + 3])) shl 24)
    pos += 4

proc read_u64*(raw: string, pos: var int): uint64 =
    if pos + 8 > raw.len:
        raise newException(ValueError, "truncated binary stream")
    result = 0'u64
    for i in 0 ..< 8:
        result = result or (uint64(uint8(raw[pos + i])) shl (i * 8))
    pos += 8

proc read_i32*(raw: string, pos: var int): int32 =
    cast[int32](read_u32(raw, pos))

proc read_i64*(raw: string, pos: var int): int64 =
    cast[int64](read_u64(raw, pos))

proc read_str_u32*(raw: string, pos: var int): string =
    let n = int(read_u32(raw, pos))
    if n < 0 or pos + n > raw.len:
        raise newException(ValueError, "truncated string in binary stream")
    if n == 0:
        return ""
    result = raw[pos ..< pos + n]
    pos += n

proc hex_nibble(ch: char): int =
    if ch >= '0' and ch <= '9':
        return ord(ch) - ord('0')
    if ch >= 'a' and ch <= 'f':
        return ord(ch) - ord('a') + 10
    -1

proc hex_to_raw32*(hex: string, dst: var array[32, uint8]): bool =
    if hex.len != 64:
        return false
    for i in 0 ..< 32:
        let hi = hex_nibble(hex[i * 2])
        let lo = hex_nibble(hex[i * 2 + 1])
        if hi < 0 or lo < 0:
            return false
        dst[i] = uint8((hi shl 4) or lo)
    true

proc raw32_to_hex*(src: openArray[uint8]): string =
    result = newString(src.len * 2)
    for i, b in src:
        result[i * 2] = HexDigits[int(b shr 4)]
        result[i * 2 + 1] = HexDigits[int(b and 0x0f'u8)]

proc put_oid*(buf: var string, oid: string) =
    if oid.len == 0:
        put_u8(buf, 0'u8)
        return
    var raw32: array[32, uint8]
    if hex_to_raw32(oid, raw32):
        put_u8(buf, 1'u8)
        for b in raw32:
            buf.add(chr(b))
    else:
        put_u8(buf, 2'u8)
        put_u16(buf, uint16(min(oid.len, int(high(uint16)))))
        buf.add(oid[0 ..< min(oid.len, int(high(uint16)))])

proc read_oid*(raw: string, pos: var int): string =
    let kind = read_u8(raw, pos)
    case kind
    of 0'u8:
        result = ""
    of 1'u8:
        if pos + 32 > raw.len:
            raise newException(ValueError, "truncated raw OID")
        var bytes: array[32, uint8]
        for i in 0 ..< 32:
            bytes[i] = uint8(raw[pos + i])
        pos += 32
        result = raw32_to_hex(bytes)
    of 2'u8:
        let n = int(read_u16(raw, pos))
        if pos + n > raw.len:
            raise newException(ValueError, "truncated fallback OID")
        result = if n == 0: "" else: raw[pos ..< pos + n]
        pos += n
    else:
        raise newException(ValueError, "invalid OID kind byte")

proc write_file_atomic*(path, data: string) {.gcsafe.} =
    let parent = parentDir(path)
    if parent.len > 0:
        createDir(parent)
    let tmp = path & ".tmp." & $getCurrentProcessId() & "." & $next_tmp_seq()
    try:
        writeFile(tmp, data)
        moveFile(tmp, path)
    except CatchableError:
        if fileExists(tmp):
            try:
                removeFile(tmp)
            except CatchableError:
                discard
        raise

proc encode_index_bin*(index: Table[string, IndexEntry]): string =
    var keys = newSeqOfCap[string](index.len)
    for k in index.keys():
        keys.add(k)
    keys.sort()
    result = newStringOfCap(12 + index.len * 64)
    result.add(FrixMagic)
    put_u32(result, FrixVersion)
    put_u32(result, uint32(keys.len))
    for k in keys:
        let entry = index[k]
        put_str_u32(result, k)
        let actionByte = if entry.action == actionDelete: 1'u8 else: 0'u8
        put_u8(result, actionByte)
        let modeByte = if is_symlink_mode(entry.mode): 1'u8 else: 0'u8
        put_u8(result, modeByte)
        put_oid(result, entry.oid)

proc decode_index_bin*(raw: string): Table[string, IndexEntry] =
    if raw.len < 12 or raw[0 .. 3] != FrixMagic:
        raise newException(ValueError, "invalid index.bin magic")
    var pos = 4
    let ver = read_u32(raw, pos)
    if ver != FrixVersion:
        raise newException(ValueError, "unsupported index.bin version: " & $ver)
    let count = int(read_u32(raw, pos))
    result = initTable[string, IndexEntry](max(16, count))
    for i in 0 ..< count:
        discard i
        let path = read_str_u32(raw, pos)
        let actionByte = read_u8(raw, pos)
        let modeByte = read_u8(raw, pos)
        let oid = read_oid(raw, pos)
        let action = if actionByte == 1'u8: actionDelete else: actionAdd
        let mode =
            if action == actionDelete: ""
            elif modeByte == 1'u8: modeSymlink
            else: modeRegular
        result[path] = IndexEntry(action: action, oid: oid, mode: mode)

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
