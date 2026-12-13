## Path keys for the LMDB HEAD cache.
## Paths shorter than the native key limit are the key. Longer paths share one
## ordered group under their leading maxKey bytes, with the full path in the value.

import binio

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

const
    HeadRootKey* = "headroot"
    HeadRootMismatch* = "head root mismatch"
    InlineLen* = 33

proc head_inline*(path: string, maxKey: int): bool {.inline, gcsafe.} =
    path.len > 0 and path.len < maxKey

proc head_storage_key*(path: string, maxKey: int): string {.inline, gcsafe.} =
    if head_inline(path, maxKey): path else: path[0 ..< maxKey]

proc encode_head_inline*(entry: HeadTreeEntry): string {.inline, gcsafe.} =
    encode_mode_oid(entry.modeByte, entry.oidRaw)

proc decode_head_inline*(key, val: string): tuple[entry: HeadTreeEntry, err: string] {.gcsafe.} =
    let dec = decode_mode_oid(val)
    if key.len == 0 or not dec.ok:
        return (HeadTreeEntry(), "corrupt head row")
    (HeadTreeEntry(path: key, oidRaw: dec.oidRaw, modeByte: dec.modeByte), "")

proc encode_head_group*(entries: openArray[HeadTreeEntry]): string {.gcsafe.} =
    put_u32(result, uint32(entries.len))
    for e in entries:
        put_str_u32(result, e.path)
        result.add(encode_mode_oid(e.modeByte, e.oidRaw))

proc decode_head_group*(val, prefix: string): tuple[entries: seq[HeadTreeEntry], err: string] {.gcsafe.} =
    try:
        var pos = 0
        let count = int(read_u32(val, pos))
        if count <= 0 or prefix.len == 0:
            return (@[], "corrupt head group")
        result.entries = newSeqOfCap[HeadTreeEntry](count)
        for i in 0 ..< count:
            let path = read_str_u32(val, pos)
            if path.len < prefix.len or path[0 ..< prefix.len] != prefix:
                return (@[], "corrupt head group")
            if i > 0 and cmp(result.entries[i - 1].path, path) >= 0:
                return (@[], "corrupt head group")
            if pos + InlineLen > val.len:
                return (@[], "corrupt head group")
            let dec = decode_mode_oid(val[pos ..< pos + InlineLen])
            pos += InlineLen
            if not dec.ok:
                return (@[], "corrupt head group")
            result.entries.add(HeadTreeEntry(
                path: path, oidRaw: dec.oidRaw, modeByte: dec.modeByte))
        if pos != val.len:
            return (@[], "corrupt head group")
    except CatchableError:
        return (@[], "corrupt head group")

proc upsert_head_member*(entries: var seq[HeadTreeEntry], entry: HeadTreeEntry) {.gcsafe.} =
    var i = 0
    while i < entries.len and cmp(entries[i].path, entry.path) < 0:
        inc i
    if i < entries.len and entries[i].path == entry.path:
        entries[i] = entry
    else:
        entries.insert(entry, i)

proc remove_head_member*(entries: var seq[HeadTreeEntry], path: string): bool {.gcsafe.} =
    var i = 0
    while i < entries.len and entries[i].path != path:
        inc i
    if i >= entries.len:
        return false
    entries.delete(i)
    true

proc pack_head_entries*(entries: seq[HeadTreeEntry], maxKey: int): tuple[
        rows: seq[tuple[key, val: string]], err: string] {.gcsafe.} =
    ## `entries` must already be strictly sorted by full path.
    if maxKey < 2:
        return (@[], "invalid head key limit")
    var i = 0
    var prev = ""
    while i < entries.len:
        let path = entries[i].path
        if path.len == 0 or (prev.len > 0 and cmp(prev, path) >= 0):
            return (@[], "unsorted head path")
        if entries[i].modeByte != ModeByteRegular and entries[i].modeByte != ModeByteSymlink:
            return (@[], "invalid head mode")
        if head_inline(path, maxKey):
            result.rows.add((path, encode_head_inline(entries[i])))
            prev = path
            inc i
        else:
            let prefix = path[0 ..< maxKey]
            var group = newSeq[HeadTreeEntry]()
            while i < entries.len and entries[i].path.len >= maxKey and
                    entries[i].path[0 ..< maxKey] == prefix:
                if group.len > 0 and cmp(group[^1].path, entries[i].path) >= 0:
                    return (@[], "unsorted head path")
                if entries[i].modeByte != ModeByteRegular and
                        entries[i].modeByte != ModeByteSymlink:
                    return (@[], "invalid head mode")
                group.add(entries[i])
                prev = entries[i].path
                inc i
            result.rows.add((prefix, encode_head_group(group)))
    var lastKey = ""
    for row in result.rows:
        if lastKey.len > 0 and cmp(lastKey, row.key) >= 0:
            return (@[], "unsorted head key")
        lastKey = row.key

proc unpack_head_rows*(rows: seq[tuple[key, val: string]], maxKey: int): tuple[
        entries: seq[HeadTreeEntry], err: string] {.gcsafe.} =
    var prev = ""
    for row in rows:
        var batch: seq[HeadTreeEntry] = @[]
        if row.val.len == InlineLen:
            if row.key.len == 0 or row.key.len >= maxKey:
                return (@[], "corrupt head row")
            let one = decode_head_inline(row.key, row.val)
            if one.err.len > 0:
                return (@[], one.err)
            batch.add(one.entry)
        else:
            if row.key.len != maxKey:
                return (@[], "corrupt head row")
            let group = decode_head_group(row.val, row.key)
            if group.err.len > 0:
                return (@[], group.err)
            batch = group.entries
        for e in batch:
            if prev.len > 0 and cmp(prev, e.path) >= 0:
                return (@[], "corrupt head row")
            result.entries.add(e)
            prev = e.path
