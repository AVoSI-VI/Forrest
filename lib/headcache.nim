import std/[algorithm, os, tables]

import ../TYPEDEFS/indexObj
import indexcodec, repopath, treestore

const
    FrhtMagic* = "FRHT"
    FrhtVersion* = 1'u32
    FrhtHeaderLen* = 44       # magic(4) + ver(4) + rootTreeOid(32) + count(4)
    FrhtMinRecordLen* = 38    # pathLen(4) + >=1 path byte + modeByte(1) + oidRaw(32)

type
    HeadTreeEntry* = object
        path*: string
        oidRaw*: array[32, uint8]
        modeByte*: uint8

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

proc find_headtree_entry*(ht: HeadTree, path: string): int {.gcsafe.} =
    var lo = 0
    var hi = ht.entries.len - 1
    while lo <= hi:
        let mid = (lo + hi) shr 1
        let c = cmp(ht.entries[mid].path, path)
        if c == 0:
            return mid
        elif c < 0:
            lo = mid + 1
        else:
            hi = mid - 1
    -1

proc write_u32_at(dst: var string, pos: var int, v: uint32) {.inline, gcsafe.} =
    dst[pos] = chr(v and 0xff'u32)
    dst[pos + 1] = chr((v shr 8) and 0xff'u32)
    dst[pos + 2] = chr((v shr 16) and 0xff'u32)
    dst[pos + 3] = chr((v shr 24) and 0xff'u32)
    pos += 4

proc read_u32_bytes(src: openArray[uint8], pos: int): uint32 {.inline, gcsafe.} =
    uint32(src[pos]) or
        (uint32(src[pos + 1]) shl 8) or
        (uint32(src[pos + 2]) shl 16) or
        (uint32(src[pos + 3]) shl 24)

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
        total += 4 + e.path.len + 1 + 32
    result = newString(total)
    var pos = 0
    for ch in FrhtMagic:
        result[pos] = ch
        inc pos
    write_u32_at(result, pos, FrhtVersion)
    copyMem(addr result[pos], unsafeAddr ht.rootOid[0], 32)
    pos += 32
    write_u32_at(result, pos, uint32(ht.entries.len))
    for e in ht.entries:
        write_u32_at(result, pos, uint32(e.path.len))
        copyMem(addr result[pos], unsafeAddr e.path[0], e.path.len)
        pos += e.path.len
        result[pos] = chr(e.modeByte)
        inc pos
        copyMem(addr result[pos], unsafeAddr e.oidRaw[0], 32)
        pos += 32

proc decode_headtree_body(body: string, startPos, count: int): seq[HeadTreeEntry] {.gcsafe.} =
    let rem = body.len - startPos
    if count < 0 or uint64(count) * uint64(FrhtMinRecordLen) > uint64(rem):
        raise newException(ValueError, "invalid headtree entry count")
    result = newSeqOfCap[HeadTreeEntry](count)
    var pos = startPos
    for i in 0 ..< count:
        let pathLen = int(read_u32(body, pos))
        if pathLen <= 0 or pos + pathLen + 33 > body.len:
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
        var oidRaw: array[32, uint8]
        copyMem(addr oidRaw[0], unsafeAddr body[pos], 32)
        pos += 32
        result.add(HeadTreeEntry(path: path, oidRaw: oidRaw, modeByte: modeByte))
    if pos != body.len:
        raise newException(ValueError, "trailing bytes in headtree.bin")

proc decode_headtree_bin*(raw: string, expectedRoot: array[32, uint8],
        checkRoot: bool = true): HeadTree {.gcsafe.} =
    if raw.len < FrhtHeaderLen or raw[0 .. 3] != FrhtMagic:
        raise newException(ValueError, "invalid headtree.bin magic")
    var pos = 4
    let ver = read_u32(raw, pos)
    if ver != FrhtVersion:
        raise newException(ValueError, "unsupported headtree.bin version: " & $ver)
    var rootRaw: array[32, uint8]
    copyMem(addr rootRaw[0], unsafeAddr raw[pos], 32)
    pos += 32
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
        var hdr: array[40, uint8]
        if not read_exact(f, addr hdr[0], 40):
            return false
        if hdr[0] != uint8('F') or hdr[1] != uint8('R') or
                hdr[2] != uint8('H') or hdr[3] != uint8('T'):
            return false
        if read_u32_bytes(hdr, 4) != FrhtVersion:
            return false
        var gotRoot: array[32, uint8]
        copyMem(addr gotRoot[0], addr hdr[8], 32)
        gotRoot == wantRoot
    except CatchableError:
        false

proc try_load_headtree*(repoDir, treeOid: string): tuple[hit: bool, tree: HeadTree] {.gcsafe.} =
    ## Validates the 44-byte `FRHT` v1 header against `treeOid` before reading the
    ## record body; returns `(false, HeadTree())` without modifying disk on any miss
    ## or corruption.
    var wantRoot: array[32, uint8]
    if not hex_to_raw32(treeOid, wantRoot):
        return (false, HeadTree())
    let path = headtree_path(repoDir)
    if not fileExists(path):
        return (false, HeadTree())
    try:
        var f: File
        if not open(f, path, fmRead):
            return (false, HeadTree())
        defer: close(f)
        var hdr: array[FrhtHeaderLen, uint8]
        if not read_exact(f, addr hdr[0], FrhtHeaderLen):
            return (false, HeadTree())
        if hdr[0] != uint8('F') or hdr[1] != uint8('R') or
                hdr[2] != uint8('H') or hdr[3] != uint8('T'):
            return (false, HeadTree())
        if read_u32_bytes(hdr, 4) != FrhtVersion:
            return (false, HeadTree())
        var gotRoot: array[32, uint8]
        copyMem(addr gotRoot[0], addr hdr[8], 32)
        if gotRoot != wantRoot:
            return (false, HeadTree())
        let count = int(read_u32_bytes(hdr, 40))
        let fsize = getFileSize(f)
        if fsize < int64(FrhtHeaderLen):
            return (false, HeadTree())
        let rem = int(fsize - int64(FrhtHeaderLen))
        if count < 0 or uint64(count) * uint64(FrhtMinRecordLen) > uint64(rem):
            return (false, HeadTree())
        var body = newString(rem)
        if rem > 0 and not read_exact(f, addr body[0], rem):
            return (false, HeadTree())
        let entries = decode_headtree_body(body, 0, count)
        return (true, HeadTree(rootOid: gotRoot, hasRoot: true, entries: entries))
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
    let leaves = walk_tree_entries(repoDir, treeOid)
    var entries = newSeqOfCap[HeadTreeEntry](leaves.len)
    for leaf in leaves:
        var oidRaw: array[32, uint8]
        if not hex_to_raw32(leaf.oid, oidRaw):
            raise newException(ValueError, "invalid tree leaf oid: " & leaf.oid)
        entries.add(HeadTreeEntry(
            path: leaf.path,
            oidRaw: oidRaw,
            modeByte: mode_to_byte(leaf.mode)))
    # Merkle directory walk order differs from full-path cmp order when a dir name
    # is a prefix of a sibling file/dir containing '.' or '-' (< '/'). Always sort.
    entries.sort(proc(a, b: HeadTreeEntry): int = cmp(a.path, b.path))
    HeadTree(rootOid: rootRaw, hasRoot: true, entries: entries)

proc load_or_build_headtree*(repoDir, treeOid: string): HeadTree {.gcsafe.} =
    ## Loads `.Forrest/serialized/headtree.bin` if its 40-byte header matches
    ## `treeOid`, otherwise walks `treeOid`, sorts entries, and writes `headtree.bin`
    ## atomically (best-effort on read-only repos).
    if treeOid.len == 0:
        return HeadTree()
    let cached = try_load_headtree(repoDir, treeOid)
    if cached.hit:
        return cached.tree
    result = build_headtree_from_tree(repoDir, treeOid)
    if result.hasRoot:
        save_headtree(repoDir, result)

proc normalize_sorted_deltas(deltas: openArray[HeadTreeDelta]): seq[HeadTreeDelta] {.gcsafe.} =
    if deltas.len == 0:
        return @[]
    var ordered = newSeqOfCap[HeadTreeDelta](deltas.len)
    for d in deltas:
        if d.path.len > 0:
            ordered.add(d)
    ordered.sort(proc(a, b: HeadTreeDelta): int = cmp(a.path, b.path))
    result = newSeqOfCap[HeadTreeDelta](ordered.len)
    for d in ordered:
        if result.len > 0 and result[^1].path == d.path:
            result[^1] = d
        else:
            result.add(d)

proc update_headtree_from_deltas*(repoDir, oldTreeOid, newTreeOid: string,
        deltas: openArray[HeadTreeDelta], oldWasEmpty: bool = false) {.gcsafe.} =
    ## Updates `headtree.bin` from `oldTreeOid` -> `newTreeOid` via an O(M + |Δ| log |Δ|)
    ## two-pointer sorted merge, falling back to a clean rebuild on miss or corruption.
    var newRoot: array[32, uint8]
    if not hex_to_raw32(newTreeOid, newRoot):
        return
    if oldTreeOid.len > 0 and oldTreeOid == newTreeOid:
        if not headtree_header_matches(repoDir, newTreeOid):
            discard load_or_build_headtree(repoDir, newTreeOid)
        return
    let sortedDeltas = normalize_sorted_deltas(deltas)
    if oldWasEmpty:
        var entries = newSeqOfCap[HeadTreeEntry](sortedDeltas.len)
        for d in sortedDeltas:
            if d.present:
                entries.add(HeadTreeEntry(path: d.path, oidRaw: d.oidRaw, modeByte: d.modeByte))
        save_headtree(repoDir, HeadTree(rootOid: newRoot, hasRoot: true, entries: entries))
        return
    if oldTreeOid.len > 0:
        let prev = try_load_headtree(repoDir, oldTreeOid)
        if prev.hit:
            let oldEntries = prev.tree.entries
            var merged = newSeqOfCap[HeadTreeEntry](oldEntries.len + sortedDeltas.len)
            var oi = 0
            var di = 0
            while oi < oldEntries.len and di < sortedDeltas.len:
                let c = cmp(oldEntries[oi].path, sortedDeltas[di].path)
                if c < 0:
                    merged.add(oldEntries[oi])
                    inc oi
                elif c > 0:
                    let d = sortedDeltas[di]
                    if d.present:
                        merged.add(HeadTreeEntry(path: d.path, oidRaw: d.oidRaw, modeByte: d.modeByte))
                    inc di
                else:
                    let d = sortedDeltas[di]
                    if d.present:
                        merged.add(HeadTreeEntry(path: d.path, oidRaw: d.oidRaw, modeByte: d.modeByte))
                    inc oi
                    inc di
            while oi < oldEntries.len:
                merged.add(oldEntries[oi])
                inc oi
            while di < sortedDeltas.len:
                let d = sortedDeltas[di]
                if d.present:
                    merged.add(HeadTreeEntry(path: d.path, oidRaw: d.oidRaw, modeByte: d.modeByte))
                inc di
            save_headtree(repoDir, HeadTree(rootOid: newRoot, hasRoot: true, entries: merged))
            return
    discard load_or_build_headtree(repoDir, newTreeOid)

proc update_headtree_from_changes*(repoDir, oldTreeOid, newTreeOid: string,
        changes: openArray[AppliedTreeLeaf], oldWasEmpty: bool = false) {.gcsafe.} =
    var deltas = newSeqOfCap[HeadTreeDelta](changes.len)
    for ch in changes:
        if ch.action == actionDelete:
            deltas.add(HeadTreeDelta(path: ch.path, present: false))
        elif ch.action == actionAdd:
            var oidRaw: array[32, uint8]
            if not hex_to_raw32(ch.newOid, oidRaw):
                discard load_or_build_headtree(repoDir, newTreeOid)
                return
            deltas.add(HeadTreeDelta(
                path: ch.path,
                present: true,
                oidRaw: oidRaw,
                modeByte: mode_to_byte(ch.newMode)))
    update_headtree_from_deltas(repoDir, oldTreeOid, newTreeOid, deltas, oldWasEmpty)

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
            path: e.path,
            oid: raw32_to_hex(e.oidRaw),
            mode: byte_to_mode(e.modeByte)))
