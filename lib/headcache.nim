import std/[algorithm, os, tables]

import ../TYPEDEFS/indexObj
import indexcodec, repopath, treestore

export HeadTreeEntry

const
    FrhtMagic* = "FRHT"
    FrhtVersion* = 1'u32
    FrhtHeaderLen* = 44       # magic(4) + ver(4) + rootTreeOid(32) + count(4)
    FrhtMinRecordLen* = 38    # pathLen(4) + >=1 path byte + modeByte(1) + oidRaw(32)

type
    HeadTree* = object
        rootOid*: array[32, uint8]
        hasRoot*: bool
        entries*: seq[HeadTreeEntry]

    HeadTreeDelta* = object
        path*: string
        present*: bool
        oidRaw*: array[32, uint8]
        modeByte*: uint8

proc headtree_path*(repoDir: string): string {.gcsafe.} =
    resolve_repo_dir(repoDir) / "serialized" / "headtree.bin"

proc is_unscoped_filters*(filters: openArray[string]): bool {.inline, gcsafe.} =
    if filters.len == 0:
        return true
    for fk in filters:
        if fk == "." or fk == "./":
            return true
    false

proc headtree_entry_oid*(e: HeadTreeEntry): string {.inline, gcsafe.} =
    raw32_to_hex(e.oidRaw)

proc headtree_entry_mode*(e: HeadTreeEntry): string {.inline, gcsafe.} =
    byte_to_mode(e.modeByte)

proc headtree_entry_matches*(e: HeadTreeEntry, oidHex, mode: string): bool {.inline, gcsafe.} =
    if e.modeByte != mode_to_byte(mode):
        return false
    var raw: array[32, uint8]
    hex_to_raw32(oidHex, raw) and e.oidRaw == raw

proc find_headtree_entry*(ht: HeadTree, path: string): int {.inline, gcsafe.} =
    find_sorted_index(ht.entries, path, it.path)

proc read_exact(f: File, buf: pointer, n: int): bool {.gcsafe.} =
    if n == 0:
        return true
    var got = 0
    let p = cast[ptr UncheckedArray[uint8]](buf)
    while got < n:
        let chunk = readBuffer(f, addr p[got], n - got)
        if chunk <= 0:
            return false
        got += chunk
    true

proc read_frht_header(f: File, wantRoot: array[32, uint8],
        outCount: var int): bool {.gcsafe.} =
    var hdr: array[FrhtHeaderLen, uint8]
    if not read_exact(f, addr hdr[0], FrhtHeaderLen):
        return false
    if hdr[0] != uint8('F') or hdr[1] != uint8('R') or
            hdr[2] != uint8('H') or hdr[3] != uint8('T'):
        return false
    if read_u32_bytes(hdr, 4) != FrhtVersion:
        return false
    var gotRoot: array[32, uint8]
    copyMem(addr gotRoot[0], addr hdr[8], 32)
    if gotRoot != wantRoot:
        return false
    outCount = int(read_u32_bytes(hdr, 40))
    true

proc write_frht_header(dst: var string, pos: var int, root: array[32, uint8],
        count: int) {.inline, gcsafe.} =
    for i, ch in FrhtMagic:
        dst[pos + i] = ch
    pos += 4
    write_u32_at(dst, pos, FrhtVersion)
    copyMem(addr dst[pos], unsafeAddr root[0], 32)
    pos += 32
    write_u32_at(dst, pos, uint32(count))

proc write_frht_record(dst: var string, pos: var int, path: string, modeByte: uint8,
        oidRaw: array[32, uint8]) {.inline, gcsafe.} =
    write_u32_at(dst, pos, uint32(path.len))
    if path.len > 0:
        copyMem(addr dst[pos], unsafeAddr path[0], path.len)
        pos += path.len
    dst[pos] = chr(modeByte)
    inc pos
    copyMem(addr dst[pos], unsafeAddr oidRaw[0], 32)
    pos += 32

proc encode_headtree_bin*(ht: HeadTree): string {.gcsafe.} =
    if not ht.hasRoot:
        raise newException(ValueError, "cannot encode headtree without rootTreeOid")
    var total = FrhtHeaderLen
    for i, e in ht.entries:
        if e.path.len == 0:
            raise newException(ValueError, "empty path in headtree")
        if e.modeByte notin {ModeByteRegular, ModeByteSymlink}:
            raise newException(ValueError, "invalid modeByte in headtree")
        if i > 0 and cmp(ht.entries[i - 1].path, e.path) >= 0:
            raise newException(ValueError, "unsorted or duplicate path in headtree: " & e.path)
        total += 4 + e.path.len + 33
    result = newString(total)
    var pos = 0
    write_frht_header(result, pos, ht.rootOid, ht.entries.len)
    for e in ht.entries:
        write_frht_record(result, pos, e.path, e.modeByte, e.oidRaw)

proc decode_headtree_body(body: string, startPos, count: int): seq[HeadTreeEntry] {.gcsafe.} =
    let rem = body.len - startPos
    if count < 0 or uint64(count) * uint64(FrhtMinRecordLen) > uint64(rem):
        raise newException(ValueError, "invalid headtree entry count")
    result = newSeqOfCap[HeadTreeEntry](count)
    var pos = startPos
    for i in 0 ..< count:
        let pathLen = int(read_u32(body, pos))
        if pathLen <= 0 or int64(pos) + int64(pathLen) + 33'i64 > int64(body.len):
            raise newException(ValueError, "truncated headtree record")
        var path = newString(pathLen)
        copyMem(addr path[0], unsafeAddr body[pos], pathLen)
        pos += pathLen
        if i > 0 and cmp(result[i - 1].path, path) >= 0:
            raise newException(ValueError, "unsorted or duplicate headtree path")
        let modeByte = uint8(body[pos])
        inc pos
        if modeByte notin {ModeByteRegular, ModeByteSymlink}:
            raise newException(ValueError, "invalid headtree modeByte")
        let oidRaw = read_raw32(body, pos, "truncated headtree oid")
        result.add(HeadTreeEntry(path: path, oidRaw: oidRaw, modeByte: modeByte))
    if pos != body.len:
        raise newException(ValueError, "trailing bytes in headtree.bin")

proc decode_headtree_bin*(raw: string, expectedRoot: array[32, uint8],
        checkRoot: bool = true): HeadTree {.gcsafe.} =
    if raw.len < FrhtHeaderLen or not has_magic4(raw, FrhtMagic):
        raise newException(ValueError, "invalid headtree.bin magic")
    var pos = 4
    let ver = read_u32(raw, pos)
    if ver != FrhtVersion:
        raise newException(ValueError, "unsupported headtree.bin version: " & $ver)
    let rootRaw = read_raw32(raw, pos, "truncated headtree rootOid")
    if checkRoot and rootRaw != expectedRoot:
        raise newException(ValueError, "stale headtree.bin rootTreeOid")
    let count = int(read_u32(raw, pos))
    result.rootOid = rootRaw
    result.hasRoot = true
    result.entries = decode_headtree_body(raw, pos, count)

proc headtree_header_matches*(repoDir, treeOid: string): bool {.gcsafe.} =
    var wantRoot: array[32, uint8]
    if not hex_to_raw32(treeOid, wantRoot):
        return false
    let path = headtree_path(repoDir)
    if not fileExists(path):
        return false
    try:
        var f: File
        if not open(f, path, fmRead):
            return false
        defer: close(f)
        var dummyCount = 0
        read_frht_header(f, wantRoot, dummyCount)
    except CatchableError:
        false

proc read_matching_frht_body(repoDir, treeOid: string): tuple[
        ok: bool, root: array[32, uint8], body: string, count: int] {.gcsafe.} =
    ## Reads the raw `FRHT` body when the 44-byte header matches `treeOid`.
    ## Does not decode path strings.
    if not hex_to_raw32(treeOid, result.root):
        return
    let path = headtree_path(repoDir)
    if not fileExists(path):
        return
    try:
        var f: File
        if not open(f, path, fmRead):
            return
        defer: close(f)
        if not read_frht_header(f, result.root, result.count):
            return
        let fsize = getFileSize(f)
        if fsize < int64(FrhtHeaderLen):
            return
        let rem64 = fsize - int64(FrhtHeaderLen)
        if result.count < 0 or rem64 < 0 or rem64 > int64(high(int)) or
                uint64(result.count) * uint64(FrhtMinRecordLen) > uint64(rem64):
            return
        let rem = int(rem64)
        result.body = newString(rem)
        if rem > 0 and not read_exact(f, addr result.body[0], rem):
            return
        result.ok = true
    except CatchableError:
        result = (false, default(array[32, uint8]), "", 0)

proc try_load_headtree*(repoDir, treeOid: string): tuple[hit: bool, tree: HeadTree] {.gcsafe.} =
    let got = read_matching_frht_body(repoDir, treeOid)
    if not got.ok:
        return (false, HeadTree())
    try:
        let entries = decode_headtree_body(got.body, 0, got.count)
        return (true, HeadTree(rootOid: got.root, hasRoot: true, entries: entries))
    except CatchableError:
        return (false, HeadTree())

proc save_headtree*(repoDir: string, ht: HeadTree) {.gcsafe.} =
    if not ht.hasRoot:
        return
    try:
        write_file_atomic(headtree_path(repoDir), encode_headtree_bin(ht))
    except CatchableError:
        discard

proc build_headtree_from_tree*(repoDir, treeOid: string): HeadTree {.gcsafe.} =
    var rootRaw: array[32, uint8]
    if not hex_to_raw32(treeOid, rootRaw):
        return HeadTree()
    var entries = walk_tree_entries_raw(repoDir, treeOid)
    # Merkle directory walk order differs from full-path cmp order when a dir name
    # is a prefix of a sibling file/dir containing '.' or '-' (< '/'). Always sort.
    entries.sort(proc(a, b: HeadTreeEntry): int = cmp(a.path, b.path))
    HeadTree(rootOid: rootRaw, hasRoot: true, entries: entries)

proc load_or_build_headtree*(repoDir, treeOid: string): HeadTree {.gcsafe.} =
    if treeOid.len == 0:
        return HeadTree()
    let cached = try_load_headtree(repoDir, treeOid)
    if cached.hit:
        return cached.tree
    result = build_headtree_from_tree(repoDir, treeOid)
    if result.hasRoot:
        save_headtree(repoDir, result)

const
    FrhtOpCopy = 0'u8
    FrhtOpDelta = 1'u8

type
    FrhtOp = object
        kind: uint8
        a, b: int

proc append_headtree_delta*(deltas: var seq[HeadTreeDelta], path: string, present: bool,
        oidHex, mode: string): bool {.gcsafe.} =
    ## Appends one delta. Returns false when a present OID is not 64 hex chars.
    if not present:
        deltas.add(HeadTreeDelta(path: path, present: false))
        return true
    var oidRaw: array[32, uint8]
    if not hex_to_raw32(oidHex, oidRaw):
        return false
    deltas.add(HeadTreeDelta(
        path: path, present: true, oidRaw: oidRaw, modeByte: mode_to_byte(mode)))
    true

proc frht_delta_ok(d: HeadTreeDelta): bool {.inline, gcsafe.} =
    d.path.len > 0 and d.modeByte in {ModeByteRegular, ModeByteSymlink}

proc parse_frht_rec(body: string, pos, prevOff, prevLen: int): tuple[
        recStart, pathOff, pathLen, recEnd, nextPrevOff, nextPrevLen: int] {.gcsafe.} =
    if int64(pos) + 4 > int64(body.len):
        raise newException(ValueError, "truncated headtree record")
    result.recStart = pos
    var p = pos
    let pathLen64 = int64(read_u32(body, p))
    if pathLen64 <= 0 or int64(p) + pathLen64 + 33 > int64(body.len):
        raise newException(ValueError, "truncated headtree record")
    result.pathOff = p
    result.pathLen = int(pathLen64)
    let modeByte = uint8(body[p + result.pathLen])
    if modeByte notin {ModeByteRegular, ModeByteSymlink}:
        raise newException(ValueError, "invalid headtree modeByte")
    if prevOff >= 0 and cmp_spans(body, prevOff, prevLen, result.pathOff, result.pathLen) >= 0:
        raise newException(ValueError, "unsorted or duplicate headtree path")
    result.recEnd = p + result.pathLen + 33
    result.nextPrevOff = result.pathOff
    result.nextPrevLen = result.pathLen

proc plan_frht_merge(body: string, count: int, deltas: seq[HeadTreeDelta]): tuple[
        ops: seq[FrhtOp], outCount, outBytes: int] {.gcsafe.} =
    ## One in-place walk. Untouched runs become a single copy span. Raises on a corrupt body.
    var ops = newSeqOfCap[FrhtOp](deltas.len * 2 + 1)
    var outCount = 0
    var outBytes = FrhtHeaderLen
    var pos = 0
    var rec = 0
    var di = 0
    var spanStart = 0
    var prevOff = -1
    var prevLen = 0
    var seenRec = -1
    var recStart, pathOff, pathLen, recEnd: int
    proc closeSpan(endPos: int) =
        if endPos > spanStart:
            ops.add(FrhtOp(kind: FrhtOpCopy, a: spanStart, b: endPos))
            outBytes += endPos - spanStart
        if endPos >= spanStart:
            spanStart = endPos
    proc emitDelta(idx: int) =
        let d = deltas[idx]
        if not d.present:
            return
        if not frht_delta_ok(d):
            raise newException(ValueError, "invalid headtree delta")
        ops.add(FrhtOp(kind: FrhtOpDelta, a: idx, b: 0))
        outBytes += 4 + d.path.len + 33
        inc outCount
    while rec < count and di < deltas.len:
        if seenRec != rec:
            let parsed = parse_frht_rec(body, pos, prevOff, prevLen)
            recStart = parsed.recStart
            pathOff = parsed.pathOff
            pathLen = parsed.pathLen
            recEnd = parsed.recEnd
            prevOff = parsed.nextPrevOff
            prevLen = parsed.nextPrevLen
            seenRec = rec
        let c = cmp_span_to_str(body, pathOff, pathLen, deltas[di].path)
        if c < 0:
            inc rec
            inc outCount
            pos = recEnd
        else:
            closeSpan(recStart)
            emitDelta(di)
            if c == 0:
                inc rec
                pos = recEnd
                spanStart = recEnd
            else:
                spanStart = recStart
            inc di
    while rec < count:
        if seenRec != rec:
            let parsed = parse_frht_rec(body, pos, prevOff, prevLen)
            recEnd = parsed.recEnd
            prevOff = parsed.nextPrevOff
            prevLen = parsed.nextPrevLen
            seenRec = rec
        pos = recEnd
        inc rec
        inc outCount
    if pos != body.len or rec != count:
        raise newException(ValueError, "trailing bytes in headtree.bin")
    closeSpan(pos)
    while di < deltas.len:
        emitDelta(di)
        inc di
    (ops: ops, outCount: outCount, outBytes: outBytes)

proc emit_frht(root: array[32, uint8], body: string, ops: seq[FrhtOp],
        deltas: seq[HeadTreeDelta], outCount, outBytes: int): string {.gcsafe.} =
    result = newString(outBytes)
    var pos = 0
    write_frht_header(result, pos, root, outCount)
    for op in ops:
        if op.kind == FrhtOpCopy:
            let n = op.b - op.a
            if n > 0:
                copyMem(addr result[pos], unsafeAddr body[op.a], n)
                pos += n
        else:
            let d = deltas[op.a]
            write_frht_record(result, pos, d.path, d.modeByte, d.oidRaw)
    if pos != outBytes:
        raise newException(ValueError, "headtree span size mismatch")

proc save_headtree_raw(repoDir, raw: string) {.gcsafe.} =
    try:
        write_file_atomic(headtree_path(repoDir), raw)
    except CatchableError:
        discard

proc stream_update_headtree_from_deltas*(repoDir, oldTreeOid, newTreeOid: string,
        deltas: openArray[HeadTreeDelta], oldWasEmpty: bool = false) {.gcsafe.} =
    ## Writes `headtree.bin` by copying untouched `FRHT` byte spans. Does not
    ## decode path strings. On a miss or a corrupt body, rebuilds from the Merkle tree.
    var newRoot: array[32, uint8]
    if not hex_to_raw32(newTreeOid, newRoot):
        return
    if oldTreeOid.len > 0 and oldTreeOid == newTreeOid:
        discard load_or_build_headtree(repoDir, newTreeOid)
        return
    let sortedDeltas = sort_dedup_by_path(deltas)
    try:
        var body = ""
        var count = 0
        if oldWasEmpty:
            discard
        elif oldTreeOid.len == 0:
            discard load_or_build_headtree(repoDir, newTreeOid)
            return
        else:
            let got = read_matching_frht_body(repoDir, oldTreeOid)
            if not got.ok:
                discard load_or_build_headtree(repoDir, newTreeOid)
                return
            body = got.body
            count = got.count
        let planned = plan_frht_merge(body, count, sortedDeltas)
        save_headtree_raw(repoDir, emit_frht(newRoot, body, planned.ops, sortedDeltas,
            planned.outCount, planned.outBytes))
    except CatchableError:
        discard load_or_build_headtree(repoDir, newTreeOid)

proc update_headtree_from_deltas*(repoDir, oldTreeOid, newTreeOid: string,
        deltas: openArray[HeadTreeDelta], oldWasEmpty: bool = false,
        materialize: bool = true): HeadTree {.discardable, gcsafe.} =
    ## Updates `headtree.bin`. Loads entries only when `materialize` is set.
    stream_update_headtree_from_deltas(repoDir, oldTreeOid, newTreeOid, deltas, oldWasEmpty)
    if materialize and newTreeOid.len > 0:
        result = load_or_build_headtree(repoDir, newTreeOid)

proc stream_update_headtree_from_changes*(repoDir, oldTreeOid, newTreeOid: string,
        changes: openArray[AppliedTreeLeaf], oldWasEmpty: bool = false) {.gcsafe.} =
    var deltas = newSeqOfCap[HeadTreeDelta](changes.len)
    for ch in changes:
        if ch.action != actionDelete and ch.action != actionAdd:
            continue
        let present = ch.action == actionAdd
        if not append_headtree_delta(deltas, ch.path, present,
                if present: ch.newOid else: "", if present: ch.newMode else: ""):
            discard load_or_build_headtree(repoDir, newTreeOid)
            return
    stream_update_headtree_from_deltas(repoDir, oldTreeOid, newTreeOid, deltas, oldWasEmpty)

proc update_headtree_from_changes*(repoDir, oldTreeOid, newTreeOid: string,
        changes: openArray[AppliedTreeLeaf], oldWasEmpty: bool = false,
        materialize: bool = true): HeadTree {.discardable, gcsafe.} =
    stream_update_headtree_from_changes(repoDir, oldTreeOid, newTreeOid, changes, oldWasEmpty)
    if materialize and newTreeOid.len > 0:
        result = load_or_build_headtree(repoDir, newTreeOid)

proc headtree_to_tips_and_modes*(ht: HeadTree): tuple[tips, modes: Table[string, string]] {.gcsafe.} =
    result.tips = initTable[string, string](max(16, ht.entries.len))
    result.modes = initTable[string, string]()
    for e in ht.entries:
        result.tips[e.path] = raw32_to_hex(e.oidRaw)
        if e.modeByte == ModeByteSymlink:
            result.modes[e.path] = modeSymlink

proc headtree_to_leaves*(ht: HeadTree): seq[TreeLeaf] {.gcsafe.} =
    result = newSeqOfCap[TreeLeaf](ht.entries.len)
    for e in ht.entries:
        result.add(TreeLeaf(
            path: e.path, oid: raw32_to_hex(e.oidRaw), mode: byte_to_mode(e.modeByte)))
