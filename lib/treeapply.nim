import std/[algorithm, os, tables]

import ../TYPEDEFS/[commitObj, indexObj]
import binio, objectcodec, repopath, treemerge, treestore, treelevel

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

    FlatNode = object
        prefix: string
        depth: int16
        leafBegin, leafEnd: int32
        childBegin, childEnd: int32

    LeafRec = object
        name: string
        isDelete: bool
        modeByte: uint8
        oidRaw: array[32, uint8]

    ChildRec = object
        name: string
        nodeIdx: int32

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

proc write_tree_node*(batch: var TreeWriteBatch, entries: openArray[TreeEntry]): string {.gcsafe.} =
    ensure_all_tree_shards(batch)
    var ordered = newSeqOfCap[TreeEntry](entries.len)
    for e in entries:
        ordered.add(e)
    ordered.sort(proc(a, b: TreeEntry): int = cmp(a.name, b.name))
    store_raw_tree(batch.treesDir, encode_sorted_tree(ordered), batch.compressOn,
        batch.hasLegacyFlat, batch.pid, 0, next_tmp_seq()).oid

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

proc take_err(errMsgs: var seq[string], msg: string): int16 {.inline.} =
    result = int16(errMsgs.len)
    errMsgs.add(msg)

proc block_descendants(nodes: seq[FlatNode], children: seq[ChildRec],
        states: var seq[NodeState], i: int) =
    let n = nodes[i]
    for ci in int(n.childBegin) ..< int(n.childEnd):
        let di = int(children[ci].nodeIdx)
        if states[di].blocked:
            continue
        states[di].blocked = true
        block_descendants(nodes, children, states, di)

proc place_raw(arena: var string, bump: var int, raw: string): tuple[off, len: int32] =
    if bump + raw.len > arena.len:
        grow_arena(arena, max(max(arena.len * 2, 4096), bump + raw.len))
    if raw.len > 0:
        copyMem(addr arena[bump], unsafeAddr raw[0], raw.len)
    result.off = int32(bump)
    result.len = int32(raw.len)
    bump += raw.len

proc resolve_one(repoDir: string, arena: var string, bump: var int, nodes: seq[FlatNode],
        children: seq[ChildRec], states: var seq[NodeState], errMsgs: var seq[string], i: int) =
    states[i].overflow = false
    if states[i].blocked or not states[i].hasBase:
        return
    let loaded = load_tree_raw(repoDir, raw32_to_hex(states[i].baseOidRaw))
    if loaded.error.len > 0:
        states[i].errIdx = take_err(errMsgs, loaded.error)
        states[i].errBeforeChildren = true
        block_descendants(nodes, children, states, i)
        return
    let span = place_raw(arena, bump, loaded.raw)
    states[i].rawOff = span.off
    states[i].rawLen = span.len
    states[i].hasOwnRaw = false
    let n = nodes[i]
    for ci in int(n.childBegin) ..< int(n.childEnd):
        let found = lookup_dir_oid(loaded.raw, loaded.entries, children[ci].name)
        if found.found:
            let di = int(children[ci].nodeIdx)
            states[di].hasBase = true
            states[di].baseOidRaw = found.oidRaw

proc materialize_one(arena: string, batch: TreeWriteBatch, nodes: seq[FlatNode],
        leaves: seq[LeafWork], childPods: seq[ChildPod], children: seq[ChildRec],
        states: var seq[NodeState], changes: var seq[ChangePod], errMsgs: var seq[string],
        collectChanges: bool, i: int) =
    if states[i].blocked or states[i].errIdx >= 0:
        return
    let n = nodes[i]
    var leafSlice = newSeq[LeafWork](int(n.leafEnd - n.leafBegin))
    var k = 0
    for li in int(n.leafBegin) ..< int(n.leafEnd):
        leafSlice[k] = leaves[li]
        inc k
    var kids = newSeq[ChildIn](int(n.childEnd - n.childBegin))
    k = 0
    for ci in int(n.childBegin) ..< int(n.childEnd):
        let di = int(children[ci].nodeIdx)
        kids[k] = ChildIn(
            name: childPods[ci].name, nameLen: childPods[ci].nameLen,
            hasOid: states[di].hasOid, isEmpty: states[di].isEmpty,
            failed: states[di].errIdx >= 0 or states[di].blocked,
            oidRaw: states[di].outOidRaw)
        inc k
    var baseRaw = ""
    if states[i].rawLen > 0:
        baseRaw = copy_arena(arena, int(states[i].rawOff), int(states[i].rawLen))
    let chPtr = if collectChanges and changes.len > 0:
            cast[ptr UncheckedArray[ChangePod]](addr changes[0]) else: nil
    let res = materialize_node(
        baseRaw, leafSlice, kids, chPtr, n.prefix.cstring, n.prefix.len,
        batch.treesDir, batch.compressOn, batch.hasLegacyFlat, batch.pid, 0, next_tmp_seq())
    if res.error.len > 0:
        states[i].errIdx = take_err(errMsgs, res.error)
        states[i].errBeforeChildren = false
    else:
        states[i].hasOid = res.hasOid
        states[i].isEmpty = res.isEmpty
        states[i].outOidRaw = res.oidRaw

proc first_err(nodes: seq[FlatNode], children: seq[ChildRec], states: seq[NodeState], i: int): int =
    if states[i].errIdx >= 0 and states[i].errBeforeChildren:
        return int(states[i].errIdx)
    let n = nodes[i]
    for ci in int(n.childBegin) ..< int(n.childEnd):
        let e = first_err(nodes, children, states, int(children[ci].nodeIdx))
        if e >= 0:
            return e
    if states[i].errIdx >= 0:
        return int(states[i].errIdx)
    -1

proc push_applied(outChanges: var seq[AppliedTreeLeaf], prefix, name: string, ch: ChangePod) =
    var leaf = AppliedTreeLeaf(
        path: join_repo_key(prefix, name),
        action: if ch.isDelete: actionDelete else: actionAdd,
        prevFound: ch.prevFound)
    if ch.prevFound:
        leaf.prevOid = raw32_to_hex(ch.prevOidRaw)
        leaf.prevMode = byte_to_mode(ch.prevModeByte)
    if not ch.isDelete:
        leaf.newOid = raw32_to_hex(ch.newOidRaw)
        leaf.newMode = byte_to_mode(ch.newModeByte)
    outChanges.add(leaf)

proc emit_changes(nodes: seq[FlatNode], leaves: seq[LeafRec], children: seq[ChildRec],
        pods: seq[ChangePod], i: int, outChanges: var seq[AppliedTreeLeaf]) =
    let n = nodes[i]
    for li in int(n.leafBegin) ..< int(n.leafEnd):
        if leaves[li].isDelete and pods[li].used:
            push_applied(outChanges, n.prefix, leaves[li].name, pods[li])
    for ci in int(n.childBegin) ..< int(n.childEnd):
        emit_changes(nodes, leaves, children, pods, int(children[ci].nodeIdx), outChanges)
    for li in int(n.leafBegin) ..< int(n.leafEnd):
        if (not leaves[li].isDelete) and pods[li].used:
            push_applied(outChanges, n.prefix, leaves[li].name, pods[li])

proc flatten_delta(root: TreeDeltaNode): tuple[
        nodes: seq[FlatNode], leaves: seq[LeafRec], children: seq[ChildRec], error: string] =
    var built = result
    proc walk(delta: TreeDeltaNode, prefix: string, depth: int) =
        if built.error.len > 0:
            return
        let idx = built.nodes.len
        built.nodes.add(FlatNode(prefix: prefix, depth: int16(depth)))
        let leafBegin = built.leaves.len
        for name in sorted_names(delta.leaves):
            let entry = delta.leaves[name]
            var raw = default(array[32, uint8])
            let isDel = entry.action == actionDelete
            if not isDel:
                if entry.action != actionAdd:
                    continue
                if not hex_to_raw32(entry.oid, raw):
                    built.error = "invalid tree entry oid: " & entry.oid
                    return
            built.leaves.add(LeafRec(
                name: name, isDelete: isDel,
                modeByte: mode_to_byte(normalize_mode(entry.mode)), oidRaw: raw))
        built.nodes[idx].leafBegin = int32(leafBegin)
        built.nodes[idx].leafEnd = int32(built.leaves.len)
        if built.error.len > 0:
            return
        var kids = newSeq[int32]()
        let subNames = sorted_names(delta.subdirs)
        for name in subNames:
            if built.error.len > 0:
                return
            kids.add(int32(built.nodes.len))
            walk(delta.subdirs[name], join_repo_key(prefix, name), depth + 1)
        let childBegin = built.children.len
        for i, name in subNames:
            if i < kids.len:
                built.children.add(ChildRec(name: name, nodeIdx: kids[i]))
        built.nodes[idx].childBegin = int32(childBegin)
        built.nodes[idx].childEnd = int32(built.children.len)
    walk(root, "", 0)
    built

proc apply_index_to_tree*(repoDir: string, batch: var TreeWriteBatch,
        baseTreeOid: string, index: Table[string, IndexEntry],
        collectChanges: bool = true, maxWorkers: int = 0): tuple[
        oid, error: string, changes: seq[AppliedTreeLeaf]] {.gcsafe.} =
    ## Applies staged additions and deletions to `baseTreeOid`.
    ## `maxWorkers = 0` uses every core up to `MaxTreeWorkers`; `1` stays on this thread.
    var changes: seq[AppliedTreeLeaf] = @[]
    if index.len == 0:
        if baseTreeOid.len > 0:
            return (baseTreeOid, "", changes)
        ensure_all_tree_shards(batch)
        let written = store_raw_tree(batch.treesDir, empty_tree_raw(), batch.compressOn,
            batch.hasLegacyFlat, batch.pid, 0, next_tmp_seq())
        return (written.oid, "", changes)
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
    let flat = flatten_delta(root)
    if flat.error.len > 0:
        return ("", flat.error, @[])
    let nodeCount = flat.nodes.len
    var states = newSeq[NodeState](nodeCount)
    for i in 0 ..< nodeCount:
        states[i] = blank_node_state()
    if baseTreeOid.len > 0:
        var baseRaw: array[32, uint8]
        if hex_to_raw32(baseTreeOid, baseRaw):
            states[0].hasBase = true
            states[0].baseOidRaw = baseRaw
        else:
            return ("", "failed to load tree " & baseTreeOid & ": cannot open: " & baseTreeOid, @[])
    var maxDepth = 0
    var leafBegin = newSeq[int32](nodeCount)
    var leafEnd = newSeq[int32](nodeCount)
    var childBegin = newSeq[int32](nodeCount)
    var childEnd = newSeq[int32](nodeCount)
    var prefixes = newSeq[string](nodeCount)
    for i, n in flat.nodes:
        if int(n.depth) > maxDepth:
            maxDepth = int(n.depth)
        leafBegin[i] = n.leafBegin
        leafEnd[i] = n.leafEnd
        childBegin[i] = n.childBegin
        childEnd[i] = n.childEnd
        prefixes[i] = n.prefix
    var byDepth = newSeq[seq[int32]](maxDepth + 1)
    for i, n in flat.nodes:
        byDepth[int(n.depth)].add(int32(i))
    var childPods = newSeq[ChildPod](flat.children.len)
    for i in 0 ..< flat.children.len:
        childPods[i] = ChildPod(
            name: flat.children[i].name.cstring,
            nameLen: int32(flat.children[i].name.len),
            nodeIdx: flat.children[i].nodeIdx)
    var leaves = newSeq[LeafWork](flat.leaves.len)
    for i in 0 ..< flat.leaves.len:
        leaves[i] = LeafWork(
            name: flat.leaves[i].name.cstring,
            nameLen: int32(flat.leaves[i].name.len),
            isDelete: flat.leaves[i].isDelete,
            modeByte: flat.leaves[i].modeByte,
            oidRaw: flat.leaves[i].oidRaw,
            changeIdx: int32(i))
    var arena = ""
    var bump = 0
    var errMsgs: seq[string] = @[]
    for d in 0 .. maxDepth:
        let targets = byDepth[d]
        let workers = tree_level_workers(targets.len, maxWorkers)
        when compileOption("threads"):
            if workers > 1:
                resolve_level_parallel(dir, arena, bump, states, childPods, errMsgs,
                    childBegin, childEnd, targets, workers)
                for ni in targets:
                    let i = int(ni)
                    if states[i].overflow:
                        resolve_one(dir, arena, bump, flat.nodes, flat.children, states, errMsgs, i)
                    elif states[i].errBeforeChildren:
                        block_descendants(flat.nodes, flat.children, states, i)
            else:
                for ni in targets:
                    resolve_one(dir, arena, bump, flat.nodes, flat.children, states, errMsgs, int(ni))
        else:
            for ni in targets:
                resolve_one(dir, arena, bump, flat.nodes, flat.children, states, errMsgs, int(ni))
    ensure_all_tree_shards(batch)
    var changePods = if collectChanges: newSeq[ChangePod](flat.leaves.len) else: @[]
    var ownRaw = newSeq[string](0)
    for d in countdown(maxDepth, 0):
        let targets = byDepth[d]
        let workers = tree_level_workers(targets.len, maxWorkers)
        when compileOption("threads"):
            if workers > 1:
                materialize_level_parallel(arena, states, ownRaw, leaves, childPods, changePods,
                    prefixes, errMsgs, batch.treesDir, batch.compressOn, batch.hasLegacyFlat,
                    collectChanges, batch.pid, leafBegin, leafEnd, childBegin, childEnd,
                    targets, workers)
            else:
                for ni in targets:
                    materialize_one(arena, batch, flat.nodes, leaves, childPods, flat.children,
                        states, changePods, errMsgs, collectChanges, int(ni))
        else:
            for ni in targets:
                materialize_one(arena, batch, flat.nodes, leaves, childPods, flat.children,
                    states, changePods, errMsgs, collectChanges, int(ni))
    let errAt = first_err(flat.nodes, flat.children, states, 0)
    if errAt >= 0:
        return ("", errMsgs[errAt], @[])
    if collectChanges and changePods.len > 0:
        changes = newSeqOfCap[AppliedTreeLeaf](flat.leaves.len)
        emit_changes(flat.nodes, flat.leaves, flat.children, changePods, 0, changes)
    if not states[0].hasOid:
        let written = store_raw_tree(batch.treesDir, empty_tree_raw(), batch.compressOn,
            batch.hasLegacyFlat, batch.pid, 0, next_tmp_seq())
        return (written.oid, "", changes)
    (raw32_to_hex(states[0].outOidRaw), "", changes)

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
