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

proc try_load_headtree*(repoDir, treeOid: string): tuple[hit: bool, tree: HeadTree] {.gcsafe.} =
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
        var count = 0
        if not read_frht_header(f, wantRoot, count):
            return (false, HeadTree())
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
        return (true, HeadTree(rootOid: wantRoot, hasRoot: true, entries: entries))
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

proc update_headtree_from_deltas*(repoDir, oldTreeOid, newTreeOid: string,
        deltas: openArray[HeadTreeDelta], oldWasEmpty: bool = false): HeadTree {.discardable, gcsafe.} =
    ## Updates `headtree.bin` from `oldTreeOid` -> `newTreeOid` via an O(M + |Δ| log |Δ|)
    ## two-pointer sorted merge, returning the updated `HeadTree` in memory.
    var newRoot: array[32, uint8]
    if not hex_to_raw32(newTreeOid, newRoot):
        return HeadTree()
    if oldTreeOid.len > 0 and oldTreeOid == newTreeOid:
        return load_or_build_headtree(repoDir, newTreeOid)
    let sortedDeltas = sort_dedup_by_path(deltas)
    if oldWasEmpty:
        var entries = newSeqOfCap[HeadTreeEntry](sortedDeltas.len)
        for d in sortedDeltas:
            if d.present:
                entries.add(HeadTreeEntry(path: d.path, oidRaw: d.oidRaw, modeByte: d.modeByte))
        result = HeadTree(rootOid: newRoot, hasRoot: true, entries: entries)
        save_headtree(repoDir, result)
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
                else:
                    let d = sortedDeltas[di]
                    if d.present:
                        merged.add(HeadTreeEntry(path: d.path, oidRaw: d.oidRaw, modeByte: d.modeByte))
                    if c == 0:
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
            result = HeadTree(rootOid: newRoot, hasRoot: true, entries: merged)
            save_headtree(repoDir, result)
            return
    load_or_build_headtree(repoDir, newTreeOid)

proc update_headtree_from_changes*(repoDir, oldTreeOid, newTreeOid: string,
        changes: openArray[AppliedTreeLeaf], oldWasEmpty: bool = false): HeadTree {.discardable, gcsafe.} =
    var deltas = newSeqOfCap[HeadTreeDelta](changes.len)
    for ch in changes:
        if ch.action == actionDelete:
            deltas.add(HeadTreeDelta(path: ch.path, present: false))
        elif ch.action == actionAdd:
            var oidRaw: array[32, uint8]
            if not hex_to_raw32(ch.newOid, oidRaw):
                return load_or_build_headtree(repoDir, newTreeOid)
            deltas.add(HeadTreeDelta(
                path: ch.path, present: true, oidRaw: oidRaw,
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
            path: e.path, oid: raw32_to_hex(e.oidRaw), mode: byte_to_mode(e.modeByte)))
