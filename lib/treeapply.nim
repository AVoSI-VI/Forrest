import std/[algorithm, os, tables]

import ../TYPEDEFS/[commitObj, indexObj]
import binio, filehasher, objectcodec, repopath, treestore

type
    AppliedTreeLeaf* = object
        path*, action*: string
        prevFound*: bool
        prevOid*, prevMode*, newOid*, newMode*: string

    TreeWriteBatch* = object
        repoDir*, treesDir*: string
        compressOn*: bool
        ensuredShards*: set[uint8]
        allShardsEnsured*, hasLegacyFlat*: bool
        pid*: int

    TreeDeltaNode = ref object
        leaves: Table[string, IndexEntry]
        subdirs: Table[string, TreeDeltaNode]

    RawTreeEntry = object
        kind: char
        oidRaw: array[32, uint8]
        name: string
        recStart, recEnd: int

    OutcomeKind = enum
        ocRemove, ocUpsert

    DirOutcome = object
        name: string
        kind: OutcomeKind
        entryKind: char
        oidRaw: array[32, uint8]

    CurEnt = tuple[present: bool, kind: char, oidRaw: array[32, uint8]]
    TreeBuilt = tuple[oid: string, oidRaw: array[32, uint8], error: string]

proc probe_legacy_flat(treesDir: string): bool {.gcsafe.} =
    if not dirExists(treesDir):
        return false
    for kind, path in walkDir(treesDir, relative = true, checkDir = false):
        if kind == pcDir or kind == pcLinkToDir:
            continue
        if is_oid_hex(extractFilename(path)):
            return true
    false

proc init_tree_write_batch*(repoDir: string, compressOn: bool = true): TreeWriteBatch {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    let treesDir = dir / "trees"
    TreeWriteBatch(
        repoDir: dir, treesDir: treesDir, compressOn: compressOn, ensuredShards: {},
        allShardsEnsured: false, hasLegacyFlat: probe_legacy_flat(treesDir),
        pid: getCurrentProcessId())

proc ensure_all_tree_shards*(batch: var TreeWriteBatch) {.gcsafe.} =
    if batch.allShardsEnsured:
        return
    ensure_all_shard_dirs(batch.treesDir, batch.ensuredShards)
    batch.allShardsEnsured = true

proc write_raw_tree(batch: var TreeWriteBatch, raw: string): tuple[oid: string, oidRaw: array[32, uint8]] {.gcsafe.} =
    result.oid = hash_contents_for_OID(raw)
    if not hex_to_raw32(result.oid, result.oidRaw):
        raise newException(ValueError, "invalid tree oid")
    if has_sharded_in(batch.treesDir, result.oid, batch.hasLegacyFlat):
        return
    if not batch.allShardsEnsured:
        ensure_all_tree_shards(batch)
    let sharded = kind_sharded_path(batch.treesDir, result.oid)
    let dest = if sharded.len > 0: sharded else: kind_legacy_path(batch.treesDir, result.oid)
    write_object_atomic(dest, encode_object(raw, batch.compressOn), batch.pid, 0, next_tmp_seq())

proc write_tree_node*(batch: var TreeWriteBatch, entries: openArray[TreeEntry]): string {.gcsafe.} =
    var ordered = newSeqOfCap[TreeEntry](entries.len)
    for e in entries:
        ordered.add(e)
    ordered.sort(proc(a, b: TreeEntry): int = cmp(a.name, b.name))
    write_raw_tree(batch, encode_sorted_tree(ordered)).oid

proc find_raw_idx(base: seq[RawTreeEntry], name: string): int {.inline, gcsafe.} =
    var lo = 0
    var hi = base.len - 1
    while lo <= hi:
        let mid = (lo + hi) shr 1
        let c = cmp(base[mid].name, name)
        if c == 0: return mid
        elif c < 0: lo = mid + 1
        else: hi = mid - 1
    -1

proc outcome_idx(outcomes: seq[DirOutcome], name: string): int {.inline, gcsafe.} =
    for i, o in outcomes:
        if o.name == name:
            return i
    -1

proc current_entry(base: seq[RawTreeEntry], outcomes: seq[DirOutcome], name: string): CurEnt {.gcsafe.} =
    let oi = outcome_idx(outcomes, name)
    if oi >= 0:
        if outcomes[oi].kind == ocUpsert:
            return (true, outcomes[oi].entryKind, outcomes[oi].oidRaw)
        return
    let bi = find_raw_idx(base, name)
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

proc merge_directory(baseRaw: string, base: seq[RawTreeEntry],
        outcomes: var seq[DirOutcome]): string {.gcsafe.} =
    outcomes.sort(proc(a, b: DirOutcome): int = cmp(a.name, b.name))
    result = newStringOfCap(8 + max(baseRaw.len, 8) + outcomes.len * 48)
    result.add(FrtMagic)
    let countPos = result.len
    put_u32(result, 0'u32)
    var bi = 0
    var oi = 0
    var count = 0
    while bi < base.len and oi < outcomes.len:
        let c = cmp(base[bi].name, outcomes[oi].name)
        if c < 0:
            copy_frt_span(result, baseRaw, base[bi].recStart, base[bi].recEnd)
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
        copy_frt_span(result, baseRaw, base[bi].recStart, base[bi].recEnd)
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

proc load_raw_base(repoDir, treeOid: string): tuple[raw: string, entries: seq[RawTreeEntry], error: string] {.gcsafe.} =
    if treeOid.len == 0:
        return
    try:
        result.raw = read_sharded_kind(repoDir, "trees", treeOid)
        var count = 0
        for rec in iter_tree_raw(result.raw, count):
            if result.entries.len == 0 and count > 0:
                result.entries = newSeqOfCap[RawTreeEntry](count)
            result.entries.add(RawTreeEntry(
                kind: rec.kind, oidRaw: rec.oidRaw, name: rec.name,
                recStart: rec.recStart, recEnd: rec.recEnd))
    except CatchableError as e:
        result.error = "failed to load tree " & treeOid & ": " & e.msg

proc sorted_names[T](t: Table[string, T]): seq[string] {.gcsafe.} =
    result = newSeqOfCap[string](t.len)
    for name in t.keys:
        result.add(name)
    result.sort()

proc insert_delta(root: TreeDeltaNode, segs: seq[string], entry: IndexEntry) {.gcsafe.} =
    var cur = root
    for i in 0 ..< segs.len - 1:
        let seg = segs[i]
        cur.subdirs.withValue(seg, child):
            cur = child[]
        do:
            let nextNode = TreeDeltaNode(
                leaves: initTable[string, IndexEntry](),
                subdirs: initTable[string, TreeDeltaNode]())
            cur.subdirs[seg] = nextNode
            cur = nextNode
    cur.leaves[segs[^1]] = entry

proc tree_err(msg: string): TreeBuilt {.inline.} =
    result.error = msg

proc apply_delta(repoDir: string, batch: var TreeWriteBatch, baseTreeOid: string,
        delta: TreeDeltaNode, prefix: string, collectChanges: bool,
        outChanges: var seq[AppliedTreeLeaf]): TreeBuilt {.gcsafe.} =
    let loaded = load_raw_base(repoDir, baseTreeOid)
    if loaded.error.len > 0:
        return tree_err(loaded.error)
    var outcomes: seq[DirOutcome] = @[]
    let zeroRaw = default(array[32, uint8])
    let leafNames = sorted_names(delta.leaves)
    for name in leafNames:
        let entry = delta.leaves[name]
        if entry.action != actionDelete:
            continue
        let cur = current_entry(loaded.entries, outcomes, name)
        var hadPrev = false
        var prevOid, prevMode = ""
        if cur.present and cur.kind != TreeKindDir:
            hadPrev = true
            prevOid = raw32_to_hex(cur.oidRaw)
            prevMode = entry_mode(cur.kind)
            put_outcome(outcomes, name, ocRemove, '\0', zeroRaw)
        if collectChanges:
            outChanges.add(AppliedTreeLeaf(
                path: join_repo_key(prefix, name), action: actionDelete, prevFound: hadPrev,
                prevOid: prevOid, prevMode: prevMode, newOid: "", newMode: ""))
    for name in sorted_names(delta.subdirs):
        let childPrefix = join_repo_key(prefix, name)
        let cur = current_entry(loaded.entries, outcomes, name)
        let subBase = if cur.present and cur.kind == TreeKindDir: raw32_to_hex(cur.oidRaw) else: ""
        let subRes = apply_delta(repoDir, batch, subBase, delta.subdirs[name],
            childPrefix, collectChanges, outChanges)
        if subRes.error.len > 0:
            return tree_err(subRes.error)
        if subRes.oid.len == 0:
            if cur.present and cur.kind == TreeKindDir:
                put_outcome(outcomes, name, ocRemove, '\0', zeroRaw)
        else:
            if delta.leaves.hasKey(name) and delta.leaves[name].action == actionAdd:
                return tree_err("path conflicts with directory: " & childPrefix)
            if cur.present and cur.kind != TreeKindDir:
                return tree_err("path conflicts with file ancestor: " & childPrefix)
            put_outcome(outcomes, name, ocUpsert, TreeKindDir, subRes.oidRaw)
    for name in leafNames:
        let entry = delta.leaves[name]
        if entry.action != actionAdd:
            continue
        let childPrefix = join_repo_key(prefix, name)
        let cur = current_entry(loaded.entries, outcomes, name)
        if cur.present and cur.kind == TreeKindDir:
            return tree_err("path conflicts with directory: " & childPrefix)
        var hadPrev = false
        var prevOid, prevMode = ""
        if cur.present:
            hadPrev = true
            prevOid = raw32_to_hex(cur.oidRaw)
            prevMode = entry_mode(cur.kind)
        var newRaw: array[32, uint8]
        if not hex_to_raw32(entry.oid, newRaw):
            return tree_err("invalid tree entry oid: " & entry.oid)
        let newMode = normalize_mode(entry.mode)
        put_outcome(outcomes, name, ocUpsert, mode_to_kind(newMode), newRaw)
        if collectChanges:
            outChanges.add(AppliedTreeLeaf(
                path: childPrefix, action: actionAdd, prevFound: hadPrev,
                prevOid: prevOid, prevMode: prevMode, newOid: entry.oid, newMode: newMode))
    try:
        let raw = merge_directory(loaded.raw, loaded.entries, outcomes)
        if raw.len == 0:
            return
        let written = write_raw_tree(batch, raw)
        (written.oid, written.oidRaw, "")
    except CatchableError as e:
        tree_err(e.msg)

proc apply_index_to_tree*(repoDir: string, batch: var TreeWriteBatch,
        baseTreeOid: string, index: Table[string, IndexEntry],
        collectChanges: bool = true): tuple[oid, error: string, changes: seq[AppliedTreeLeaf]] {.gcsafe.} =
    ## Applies staged additions and deletions to `baseTreeOid` in O(|index| * depth).
    ## Previous leaf `(found, oid, mode)` comes from the base record, not a second lookup.
    var changes: seq[AppliedTreeLeaf] = @[]
    if index.len == 0:
        if baseTreeOid.len > 0:
            return (baseTreeOid, "", changes)
        return (write_raw_tree(batch, empty_tree_raw()).oid, "", changes)
    let dir = resolve_repo_dir(repoDir)
    let root = TreeDeltaNode(
        leaves: initTable[string, IndexEntry](),
        subdirs: initTable[string, TreeDeltaNode]())
    for rawPath, entry in index.pairs:
        let segs = split_repo_key(rawPath)
        if segs.len == 0:
            return ("", "path is invalid: " & rawPath, @[])
        for seg in segs:
            if not is_valid_tree_name(seg):
                return ("", "path is invalid: " & rawPath, @[])
        insert_delta(root, segs, entry)
    if collectChanges:
        changes = newSeqOfCap[AppliedTreeLeaf](index.len)
    let res = apply_delta(dir, batch, baseTreeOid, root, "", collectChanges, changes)
    if res.error.len > 0:
        return ("", res.error, @[])
    if res.oid.len == 0:
        return (write_raw_tree(batch, empty_tree_raw()).oid, "", changes)
    (res.oid, "", changes)

proc build_tree_from_v1_commit*(repoDir: string, batch: var TreeWriteBatch,
        c: COMMIT): tuple[oid, error: string] {.gcsafe.} =
    if c.treeOid.len > 0:
        return (c.treeOid, "")
    var idx = initTable[string, IndexEntry](max(16, c.commitContent.len))
    for path, hist in c.commitContent.pairs:
        if hist.len > 0:
            idx[path] = IndexEntry(action: actionAdd, oid: hist[^1], mode: commit_mode_of(c, path))
    let res = apply_index_to_tree(repoDir, batch, "", idx, collectChanges = false)
    (res.oid, res.error)
