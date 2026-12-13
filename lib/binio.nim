import std/[algorithm, atomics, os]

import ../TYPEDEFS/indexObj

const
    LowerHexDigits* = "0123456789abcdef"
    ModeByteRegular* = 0'u8
    ModeByteSymlink* = 1'u8

type
    HeadTreeEntry* = object
        path*: string
        oidRaw*: array[32, uint8]
        modeByte*: uint8

var atomicTmpSeq: Atomic[int]

proc next_tmp_seq*(): int {.inline, gcsafe.} =
    atomicTmpSeq.fetchAdd(1)

proc normalize_mode_byte*(b: uint8): uint8 {.inline, gcsafe.} =
    if b == ModeByteSymlink: ModeByteSymlink else: ModeByteRegular

proc mode_to_byte*(mode: string): uint8 {.inline, gcsafe.} =
    if is_symlink_mode(mode): ModeByteSymlink else: ModeByteRegular

proc byte_to_mode*(b: uint8): string {.inline, gcsafe.} =
    if b == ModeByteSymlink: modeSymlink else: modeRegular

proc hex_nibble*(ch: char): int {.inline, gcsafe.} =
    if ch >= '0' and ch <= '9':
        return ord(ch) - ord('0')
    if ch >= 'a' and ch <= 'f':
        return ord(ch) - ord('a') + 10
    -1

proc is_oid_hex*(value: string): bool {.inline, gcsafe.} =
    if value.len != 64:
        return false
    for c in value:
        if hex_nibble(c) < 0:
            return false
    true

proc hex_to_raw32*(hex: string, dst: var array[32, uint8]): bool {.inline, gcsafe.} =
    if hex.len != 64:
        return false
    for i in 0 ..< 32:
        let hi = hex_nibble(hex[i * 2])
        let lo = hex_nibble(hex[i * 2 + 1])
        if hi < 0 or lo < 0:
            return false
        dst[i] = uint8((hi shl 4) or lo)
    true

proc raw32_to_hex*(src: openArray[uint8]): string {.gcsafe.} =
    result = newString(src.len * 2)
    for i, b in src:
        result[i * 2] = LowerHexDigits[int(b shr 4)]
        result[i * 2 + 1] = LowerHexDigits[int(b and 0x0f'u8)]

proc write_hex_bytes*(dst: ptr UncheckedArray[char], pos: var int,
        src: openArray[uint8], startByte, countBytes: int) {.inline, gcsafe.} =
    for i in startByte ..< startByte + countBytes:
        let b = src[i]
        dst[pos] = LowerHexDigits[int(b shr 4)]
        dst[pos + 1] = LowerHexDigits[int(b and 0x0f'u8)]
        pos += 2

proc oid_shard_byte*(oid: string): int {.inline, gcsafe.} =
    if oid.len < 3:
        return -1
    let hi = hex_nibble(oid[0])
    let lo = hex_nibble(oid[1])
    if hi < 0 or lo < 0:
        return -1
    (hi shl 4) or lo

proc shard_hex_name*(b: uint8): string {.inline, gcsafe.} =
    result = newString(2)
    result[0] = LowerHexDigits[int(b shr 4)]
    result[1] = LowerHexDigits[int(b and 0x0f'u8)]

proc has_magic4*(raw: string, magic: static[string]): bool {.inline, gcsafe.} =
    static: doAssert magic.len == 4
    raw.len >= 4 and raw[0] == magic[0] and raw[1] == magic[1] and
        raw[2] == magic[2] and raw[3] == magic[3]

proc put_u8*(buf: var string, v: uint8) {.inline, gcsafe.} =
    buf.add(chr(v))

proc put_u16*(buf: var string, v: uint16) {.inline, gcsafe.} =
    buf.add(chr(v and 0xff'u16))
    buf.add(chr((v shr 8) and 0xff'u16))

proc put_u32*(buf: var string, v: uint32) {.inline, gcsafe.} =
    buf.add(chr(v and 0xff'u32))
    buf.add(chr((v shr 8) and 0xff'u32))
    buf.add(chr((v shr 16) and 0xff'u32))
    buf.add(chr((v shr 24) and 0xff'u32))

proc put_u32_be*(buf: var string, v: uint32) {.inline, gcsafe.} =
    ## Big-endian. Revision key suffixes use this so LMDB memcmp order is numeric.
    buf.add(chr((v shr 24) and 0xff'u32))
    buf.add(chr((v shr 16) and 0xff'u32))
    buf.add(chr((v shr 8) and 0xff'u32))
    buf.add(chr(v and 0xff'u32))

proc put_u64*(buf: var string, v: uint64) {.inline, gcsafe.} =
    for i in 0 ..< 8:
        buf.add(chr((v shr (i * 8)) and 0xff'u64))

proc put_i32*(buf: var string, v: int32) {.inline, gcsafe.} =
    put_u32(buf, cast[uint32](v))

proc put_i64*(buf: var string, v: int64) {.inline, gcsafe.} =
    put_u64(buf, cast[uint64](v))

proc put_str_u32*(buf: var string, s: string) {.inline, gcsafe.} =
    put_u32(buf, uint32(s.len))
    buf.add(s)

proc encode_mode_oid*(modeByte: uint8, oidRaw: array[32, uint8]): string {.gcsafe.} =
    ## 33-byte payload: mode byte, then the raw OID. Shared by histories and the HEAD cache.
    result = newString(33)
    result[0] = chr(modeByte)
    copyMem(addr result[1], unsafeAddr oidRaw[0], 32)

proc decode_mode_oid*(val: string): tuple[ok: bool, modeByte: uint8, oidRaw: array[32, uint8]] {.gcsafe.} =
    if val.len != 33:
        return
    let b = uint8(val[0])
    if b != ModeByteRegular and b != ModeByteSymlink:
        return
    result.modeByte = b
    copyMem(addr result.oidRaw[0], unsafeAddr val[1], 32)
    result.ok = true

proc put_raw32*(buf: var string, raw: array[32, uint8]) {.inline, gcsafe.} =
    let prev = buf.len
    buf.setLen(prev + 32)
    copyMem(addr buf[prev], unsafeAddr raw[0], 32)

proc write_u32_at*(dst: var string, pos: var int, v: uint32) {.inline, gcsafe.} =
    dst[pos] = chr(v and 0xff'u32)
    dst[pos + 1] = chr((v shr 8) and 0xff'u32)
    dst[pos + 2] = chr((v shr 16) and 0xff'u32)
    dst[pos + 3] = chr((v shr 24) and 0xff'u32)
    pos += 4

proc read_u32_bytes*(src: openArray[uint8], pos: int): uint32 {.inline, gcsafe.} =
    uint32(src[pos]) or
        (uint32(src[pos + 1]) shl 8) or
        (uint32(src[pos + 2]) shl 16) or
        (uint32(src[pos + 3]) shl 24)

proc read_u8*(raw: string, pos: var int): uint8 {.inline, gcsafe.} =
    if pos + 1 > raw.len:
        raise newException(ValueError, "truncated binary stream")
    result = uint8(raw[pos])
    inc pos

proc read_u16*(raw: string, pos: var int): uint16 {.inline, gcsafe.} =
    if pos + 2 > raw.len:
        raise newException(ValueError, "truncated binary stream")
    result = uint16(uint8(raw[pos])) or (uint16(uint8(raw[pos + 1])) shl 8)
    pos += 2

proc read_u32*(raw: string, pos: var int): uint32 {.inline, gcsafe.} =
    if pos + 4 > raw.len:
        raise newException(ValueError, "truncated binary stream")
    result = uint32(uint8(raw[pos])) or
        (uint32(uint8(raw[pos + 1])) shl 8) or
        (uint32(uint8(raw[pos + 2])) shl 16) or
        (uint32(uint8(raw[pos + 3])) shl 24)
    pos += 4

proc read_u32_be*(raw: string, pos: var int): uint32 {.inline, gcsafe.} =
    if pos + 4 > raw.len:
        raise newException(ValueError, "truncated binary stream")
    result = (uint32(uint8(raw[pos])) shl 24) or
        (uint32(uint8(raw[pos + 1])) shl 16) or
        (uint32(uint8(raw[pos + 2])) shl 8) or
        uint32(uint8(raw[pos + 3]))
    pos += 4

proc read_u64*(raw: string, pos: var int): uint64 {.inline, gcsafe.} =
    if pos + 8 > raw.len:
        raise newException(ValueError, "truncated binary stream")
    for i in 0 ..< 8:
        result = result or (uint64(uint8(raw[pos + i])) shl (i * 8))
    pos += 8

proc read_i32*(raw: string, pos: var int): int32 {.inline, gcsafe.} =
    cast[int32](read_u32(raw, pos))

proc read_i64*(raw: string, pos: var int): int64 {.inline, gcsafe.} =
    cast[int64](read_u64(raw, pos))

proc read_str_u32*(raw: string, pos: var int): string {.gcsafe.} =
    let n = int64(read_u32(raw, pos))
    if n < 0 or int64(pos) + n > int64(raw.len):
        raise newException(ValueError, "truncated string in binary stream")
    if n == 0:
        return ""
    let ni = int(n)
    result = newString(ni)
    copyMem(addr result[0], unsafeAddr raw[pos], ni)
    pos += ni

proc read_raw32*(raw: string, pos: var int, errMsg: string = "truncated raw OID"): array[32, uint8] {.inline, gcsafe.} =
    if pos + 32 > raw.len:
        raise newException(ValueError, errMsg)
    copyMem(addr result[0], unsafeAddr raw[pos], 32)
    pos += 32

proc cmp_span_to_mem*(raw: string, off, n: int, other: pointer, m: int): int {.inline, gcsafe.} =
    ## Byte-then-length compare, matching Nim `cmp` for strings.
    let k = min(n, m)
    if k > 0:
        let c = cmpMem(unsafeAddr raw[off], other, k)
        if c != 0:
            return c
    if n < m: -1 elif n > m: 1 else: 0

proc cmp_span_to_str*(raw: string, off, n: int, name: string): int {.inline, gcsafe.} =
    if name.len == 0:
        return cmp_span_to_mem(raw, off, n, nil, 0)
    cmp_span_to_mem(raw, off, n, unsafeAddr name[0], name.len)

proc cmp_spans*(raw: string, aOff, aLen, bOff, bLen: int): int {.inline, gcsafe.} =
    if bLen <= 0:
        return cmp_span_to_mem(raw, aOff, aLen, nil, 0)
    cmp_span_to_mem(raw, aOff, aLen, unsafeAddr raw[bOff], bLen)

proc make_tmp_path*(dest: string, pid: int = getCurrentProcessId(),
        workerId: int = 0, seqNo: int = next_tmp_seq()): string {.inline, gcsafe.} =
    if workerId != 0:
        dest & ".tmp." & $pid & "." & $workerId & "." & $seqNo
    else:
        dest & ".tmp." & $pid & "." & $seqNo

proc cleanup_tmp_file*(tmp: string) {.inline, gcsafe.} =
    if fileExists(tmp):
        try:
            removeFile(tmp)
        except CatchableError:
            discard

proc write_file_atomic*(path, data: string, ensureParent: bool = true,
        pid: int = getCurrentProcessId(), workerId: int = 0,
        seqNo: int = next_tmp_seq()) {.gcsafe.} =
    if ensureParent:
        let parent = parentDir(path)
        if parent.len > 0:
            createDir(parent)
    let tmp = make_tmp_path(path, pid, workerId, seqNo)
    try:
        writeFile(tmp, data)
        moveFile(tmp, path)
    except CatchableError:
        cleanup_tmp_file(tmp)
        raise

proc ensure_shard_dir*(baseDir, oid: string, ensured: var set[uint8]) {.inline, gcsafe.} =
    let sb = oid_shard_byte(oid)
    if sb >= 0:
        let b = uint8(sb)
        if b notin ensured:
            createDir(baseDir / oid[0 .. 1])
            ensured.incl(b)
    else:
        createDir(baseDir)

proc is_reserved_vcs_segment*(seg: string): bool {.inline, gcsafe.} =
    ## Zero-allocation case-insensitive check for `.git` and `.Forrest`.
    if seg.len == 4 and seg[0] == '.':
        return (seg[1] in {'g', 'G'}) and (seg[2] in {'i', 'I'}) and (seg[3] in {'t', 'T'})
    if seg.len == 8 and seg[0] == '.':
        return (seg[1] in {'f', 'F'}) and (seg[2] in {'o', 'O'}) and
            (seg[3] in {'r', 'R'}) and (seg[4] in {'r', 'R'}) and
            (seg[5] in {'e', 'E'}) and (seg[6] in {'s', 'S'}) and (seg[7] in {'t', 'T'})
    false

proc join_repo_key*(prefix, name: string): string {.inline, gcsafe.} =
    if prefix.len == 0 or prefix == ".": "./" & name else: prefix & "/" & name

template find_sorted_index*(items: typed, target: string, keyExpr: untyped): int =
    block:
        var lo = 0
        var hi = items.len - 1
        var foundIdx = -1
        while lo <= hi:
            let mid = (lo + hi) shr 1
            let it {.inject.} = items[mid]
            let c = cmp(keyExpr, target)
            if c == 0:
                foundIdx = mid
                break
            elif c < 0:
                lo = mid + 1
            else:
                hi = mid - 1
        foundIdx

proc sort_dedup_by_path*[T](items: openArray[T]): seq[T] {.gcsafe.} =
    if items.len == 0:
        return @[]
    var ordered = newSeqOfCap[T](items.len)
    for item in items:
        if item.path.len > 0:
            ordered.add(item)
    # Nim's std/algorithm.sort is a stable merge sort, preserving last-wins order on equal keys.
    ordered.sort(proc(a, b: T): int = cmp(a.path, b.path))
    result = newSeqOfCap[T](ordered.len)
    for item in ordered:
        if result.len > 0 and result[^1].path == item.path:
            result[^1] = item
        else:
            result.add(item)
