import std/[algorithm, typetraits]

import binio, filehasher, objectcodec, treestore

const
    FrtMinRecordLen = 38

type
    SpanEnt* = object
        kind*: char
        oidRaw*: array[32, uint8]
        nameOff*, nameLen*: int32
        recStart*, recEnd*: int32

    LeafWork* = object
        name*: cstring
        nameLen*: int32
        isDelete*: bool
        modeByte*: uint8
        oidRaw*: array[32, uint8]
        changeIdx*: int32

    ChildIn* = object
        name*: cstring
        nameLen*: int32
        hasOid*: bool
        isEmpty*: bool
        failed*: bool
        oidRaw*: array[32, uint8]

    ChangePod* = object
        used*: bool
        isDelete*: bool
        prevFound*: bool
        prevOidRaw*: array[32, uint8]
        prevModeByte*: uint8
        newOidRaw*: array[32, uint8]
        newModeByte*: uint8

    OutcomeKind = enum
        ocRemove, ocUpsert

    DirOutcome = object
        name: string
        kind: OutcomeKind
        entryKind: char
        oidRaw: array[32, uint8]

    CurEnt = tuple[present: bool, kind: char, oidRaw: array[32, uint8]]

static:
    doAssert supportsCopyMem(SpanEnt)
    doAssert supportsCopyMem(LeafWork)
    doAssert supportsCopyMem(ChildIn)
    doAssert supportsCopyMem(ChangePod)

proc cstr_str*(p: cstring, n: int): string {.inline, gcsafe.} =
    if p.isNil or n <= 0:
        return ""
    result = newString(n)
    copyMem(addr result[0], cast[pointer](p), n)

proc span_str(raw: string, off, n: int): string {.inline, gcsafe.} =
    if n <= 0:
        return ""
    result = newString(n)
    copyMem(addr result[0], unsafeAddr raw[off], n)

proc cmp_span_to_mem(raw: string, off, n: int, other: pointer, m: int): int {.inline, gcsafe.} =
    let k = min(n, m)
    if k > 0:
        let c = cmpMem(unsafeAddr raw[off], other, k)
        if c != 0:
            return c
    if n < m: -1 elif n > m: 1 else: 0

proc cmp_span_to_str(raw: string, off, n: int, name: string): int {.inline, gcsafe.} =
    if name.len == 0:
        return cmp_span_to_mem(raw, off, n, nil, 0)
    cmp_span_to_mem(raw, off, n, unsafeAddr name[0], name.len)

proc cmp_spans(raw: string, aOff, aLen, bOff, bLen: int): int {.inline, gcsafe.} =
    if bLen <= 0:
        return cmp_span_to_mem(raw, aOff, aLen, nil, 0)
    cmp_span_to_mem(raw, aOff, aLen, unsafeAddr raw[bOff], bLen)

proc span_reserved(raw: string, off, n: int): bool {.inline, gcsafe.} =
    if n == 4 and raw[off] == '.':
        return (raw[off + 1] in {'g', 'G'}) and (raw[off + 2] in {'i', 'I'}) and
            (raw[off + 3] in {'t', 'T'})
    if n == 8 and raw[off] == '.':
        return (raw[off + 1] in {'f', 'F'}) and (raw[off + 2] in {'o', 'O'}) and
            (raw[off + 3] in {'r', 'R'}) and (raw[off + 4] in {'r', 'R'}) and
            (raw[off + 5] in {'e', 'E'}) and (raw[off + 6] in {'s', 'S'}) and
            (raw[off + 7] in {'t', 'T'})
    false

proc span_name_ok(raw: string, off, n: int): bool {.inline, gcsafe.} =
    if n <= 0 or span_reserved(raw, off, n):
        return false
    if n == 1 and raw[off] == '.':
        return false
    if n == 2 and raw[off] == '.' and raw[off + 1] == '.':
        return false
    for i in 0 ..< n:
        let ch = raw[off + i]
        if ch == '\0' or ch == '/' or ch == '\\':
            return false
    true

proc parse_tree_spans*(raw: string): tuple[entries: seq[SpanEnt], error: string] {.gcsafe.} =
    ## Parses an `FRT1` node without allocating sibling name strings.
    if raw.len == 0:
        return
    try:
        if raw.len < 8 or not has_magic4(raw, FrtMagic):
            return (@[], "invalid tree object magic")
        var pos = 4
        let count = int(read_u32(raw, pos))
        if count < 0 or uint64(count) * uint64(FrtMinRecordLen) > uint64(raw.len - pos):
            return (@[], "invalid tree entry count")
        result.entries = newSeqOfCap[SpanEnt](count)
        var prevOff = 0
        var prevLen = 0
        var hasPrev = false
        for i in 0 ..< count:
            let recStart = pos
            let kind = chr(read_u8(raw, pos))
            if kind notin {TreeKindDir, TreeKindFile, TreeKindLink}:
                return (@[], "invalid tree entry kind")
            let raw32 = read_raw32(raw, pos, "truncated tree entry oid")
            let n64 = int64(read_u32(raw, pos))
            if n64 < 0 or int64(pos) + n64 > int64(raw.len):
                return (@[], "truncated string in binary stream")
            let n = int(n64)
            let nameOff = pos
            pos += n
            if not span_name_ok(raw, nameOff, n):
                return (@[], "invalid tree entry name: " & span_str(raw, nameOff, n))
            if hasPrev and cmp_spans(raw, prevOff, prevLen, nameOff, n) >= 0:
                return (@[], "unsorted or duplicate tree entry: " & span_str(raw, nameOff, n))
            prevOff = nameOff
            prevLen = n
            hasPrev = true
            result.entries.add(SpanEnt(
                kind: kind, oidRaw: raw32, nameOff: int32(nameOff), nameLen: int32(n),
                recStart: int32(recStart), recEnd: int32(pos)))
        if pos != raw.len:
            return (@[], "trailing bytes in tree object")
    except CatchableError as e:
        return (@[], e.msg)

proc load_tree_raw*(repoDir, treeOid: string): tuple[raw: string, entries: seq[SpanEnt], error: string] {.gcsafe.} =
    if treeOid.len == 0:
        return
    try:
        result.raw = read_sharded_kind(repoDir, "trees", treeOid)
    except CatchableError as e:
        return ("", @[], "failed to load tree " & treeOid & ": " & e.msg)
    let parsed = parse_tree_spans(result.raw)
    if parsed.error.len > 0:
        return ("", @[], "failed to load tree " & treeOid & ": " & parsed.error)
    result.entries = parsed.entries

proc find_span(raw: string, base: seq[SpanEnt], name: string): int {.inline, gcsafe.} =
    var lo = 0
    var hi = base.len - 1
    while lo <= hi:
        let mid = (lo + hi) shr 1
        let c = cmp_span_to_str(raw, int(base[mid].nameOff), int(base[mid].nameLen), name)
        if c == 0: return mid
        elif c < 0: lo = mid + 1
        else: hi = mid - 1
    -1

proc lookup_dir_oid*(raw: string, entries: seq[SpanEnt], name: string): tuple[found: bool, oidRaw: array[32, uint8]] {.gcsafe.} =
    let bi = find_span(raw, entries, name)
    if bi >= 0 and entries[bi].kind == TreeKindDir:
        result = (true, entries[bi].oidRaw)

proc store_raw_tree*(treesDir, raw: string, compressOn, hasLegacyFlat: bool,
        pid, workerId, seqNo: int): tuple[oid: string, oidRaw: array[32, uint8]] {.gcsafe.} =
    ## Writes one tree object. Shard directories must already exist.
    result.oid = hash_contents_for_OID(raw)
    if not hex_to_raw32(result.oid, result.oidRaw):
        raise newException(ValueError, "invalid tree oid")
    if has_sharded_in(treesDir, result.oid, hasLegacyFlat):
        return
    let sharded = kind_sharded_path(treesDir, result.oid)
    let dest = if sharded.len > 0: sharded else: kind_legacy_path(treesDir, result.oid)
    write_object_atomic(dest, encode_object(raw, compressOn), pid, workerId, seqNo)

proc outcome_idx(outcomes: seq[DirOutcome], name: string): int {.inline, gcsafe.} =
    for i, o in outcomes:
        if o.name == name:
            return i
    -1

proc current_entry(raw: string, base: seq[SpanEnt], outcomes: seq[DirOutcome], name: string): CurEnt {.gcsafe.} =
    let oi = outcome_idx(outcomes, name)
    if oi >= 0:
        if outcomes[oi].kind == ocUpsert:
            return (true, outcomes[oi].entryKind, outcomes[oi].oidRaw)
        return
    let bi = find_span(raw, base, name)
    if bi >= 0:
        return (true, base[bi].kind, base[bi].oidRaw)

proc put_outcome(outcomes: var seq[DirOutcome], name: string, kind: OutcomeKind,
        entryKind: char, oidRaw: array[32, uint8]) {.inline, gcsafe.} =
    let o = DirOutcome(name: name, kind: kind, entryKind: entryKind, oidRaw: oidRaw)
    let oi = outcome_idx(outcomes, name)
    if oi >= 0: outcomes[oi] = o
    else: outcomes.add(o)

proc copy_frt_span(dst: var string, src: string, start, finish: int) {.inline, gcsafe.} =
    let n = finish - start
    if n <= 0:
        return
    let prev = dst.len
    dst.setLen(prev + n)
    copyMem(addr dst[prev], unsafeAddr src[start], n)

proc merge_spans(baseRaw: string, base: seq[SpanEnt], outcomes: var seq[DirOutcome]): string {.gcsafe.} =
    outcomes.sort(proc(a, b: DirOutcome): int = cmp(a.name, b.name))
    result = newStringOfCap(8 + max(baseRaw.len, 8) + outcomes.len * 48)
    result.add(FrtMagic)
    let countPos = result.len
    put_u32(result, 0'u32)
    var bi = 0
    var oi = 0
    var count = 0
    while bi < base.len and oi < outcomes.len:
        let c = cmp_span_to_str(baseRaw, int(base[bi].nameOff), int(base[bi].nameLen), outcomes[oi].name)
        if c < 0:
            copy_frt_span(result, baseRaw, int(base[bi].recStart), int(base[bi].recEnd))
            inc count
            inc bi
        else:
            if outcomes[oi].kind == ocUpsert:
                append_frt_record(result, outcomes[oi].entryKind, outcomes[oi].oidRaw, outcomes[oi].name)
                inc count
            if c == 0:
                inc bi
            inc oi
    while bi < base.len:
        copy_frt_span(result, baseRaw, int(base[bi].recStart), int(base[bi].recEnd))
        inc count
        inc bi
    while oi < outcomes.len:
        if outcomes[oi].kind == ocUpsert:
            append_frt_record(result, outcomes[oi].entryKind, outcomes[oi].oidRaw, outcomes[oi].name)
            inc count
        inc oi
    if count == 0:
        return ""
    var pos = countPos
    write_u32_at(result, pos, uint32(count))

proc leaf_is_add(leaves: openArray[LeafWork], name: string): bool {.inline, gcsafe.} =
    for leaf in leaves:
        if not leaf.isDelete and cstr_str(leaf.name, int(leaf.nameLen)) == name:
            return true
    false

proc note_change(changes: ptr UncheckedArray[ChangePod], idx: int32, ch: ChangePod) {.inline, gcsafe.} =
    if changes.isNil:
        return
    copyMem(addr changes[int(idx)], unsafeAddr ch, sizeof(ChangePod))

proc joined_path(prefix: cstring, prefixLen: int, name: string): string {.inline, gcsafe.} =
    join_repo_key(cstr_str(prefix, prefixLen), name)

proc materialize_node*(baseRaw: string, leaves: openArray[LeafWork], children: openArray[ChildIn],
        changes: ptr UncheckedArray[ChangePod], prefix: cstring, prefixLen: int,
        treesDir: string, compressOn, hasLegacyFlat: bool,
        pid, workerId, seqNo: int): tuple[oidRaw: array[32, uint8], hasOid, isEmpty: bool, error: string] {.gcsafe.} =
    ## Merges one directory. Caller orders leaves and children by name.
    let parsed = parse_tree_spans(baseRaw)
    if parsed.error.len > 0:
        return (default(array[32, uint8]), false, false, parsed.error)
    var outcomes: seq[DirOutcome] = @[]
    let zeroRaw = default(array[32, uint8])
    for leaf in leaves:
        if not leaf.isDelete:
            continue
        let name = cstr_str(leaf.name, int(leaf.nameLen))
        let cur = current_entry(baseRaw, parsed.entries, outcomes, name)
        var ch: ChangePod
        ch.used = true
        ch.isDelete = true
        if cur.present and cur.kind != TreeKindDir:
            ch.prevFound = true
            ch.prevOidRaw = cur.oidRaw
            ch.prevModeByte = entry_mode_byte(cur.kind)
            put_outcome(outcomes, name, ocRemove, '\0', zeroRaw)
        note_change(changes, leaf.changeIdx, ch)
    for child in children:
        if child.failed:
            continue
        let name = cstr_str(child.name, int(child.nameLen))
        let cur = current_entry(baseRaw, parsed.entries, outcomes, name)
        if not child.hasOid:
            if cur.present and cur.kind == TreeKindDir:
                put_outcome(outcomes, name, ocRemove, '\0', zeroRaw)
            continue
        if leaf_is_add(leaves, name):
            return (zeroRaw, false, false, "path conflicts with directory: " & joined_path(prefix, prefixLen, name))
        if cur.present and cur.kind != TreeKindDir:
            return (zeroRaw, false, false, "path conflicts with file ancestor: " & joined_path(prefix, prefixLen, name))
        put_outcome(outcomes, name, ocUpsert, TreeKindDir, child.oidRaw)
    for leaf in leaves:
        if leaf.isDelete:
            continue
        let name = cstr_str(leaf.name, int(leaf.nameLen))
        let path = joined_path(prefix, prefixLen, name)
        let cur = current_entry(baseRaw, parsed.entries, outcomes, name)
        if cur.present and cur.kind == TreeKindDir:
            return (zeroRaw, false, false, "path conflicts with directory: " & path)
        var ch: ChangePod
        ch.used = true
        ch.isDelete = false
        if cur.present:
            ch.prevFound = true
            ch.prevOidRaw = cur.oidRaw
            ch.prevModeByte = entry_mode_byte(cur.kind)
        ch.newOidRaw = leaf.oidRaw
        ch.newModeByte = leaf.modeByte
        put_outcome(outcomes, name, ocUpsert, mode_to_kind(byte_to_mode(leaf.modeByte)), leaf.oidRaw)
        note_change(changes, leaf.changeIdx, ch)
    try:
        let raw = merge_spans(baseRaw, parsed.entries, outcomes)
        if raw.len == 0:
            return (zeroRaw, false, true, "")
        let written = store_raw_tree(treesDir, raw, compressOn, hasLegacyFlat, pid, workerId, seqNo)
        (written.oidRaw, true, false, "")
    except CatchableError as e:
        (zeroRaw, false, false, e.msg)
