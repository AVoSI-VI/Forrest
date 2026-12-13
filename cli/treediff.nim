import std/[algorithm, sets, tables]

import ../TYPEDEFS/[commitObj, indexObj]
import ../lib/[headcache, historystore, indexcodec, oidstore, repopath, treestore]

type
    TreeDiffEntry* = object
        path*: string
        oldPresent*: bool
        newPresent*: bool
        oldOid*: string
        newOid*: string
        oldMode*: string
        newMode*: string

    ConflictEntry* = object
        path*: string
        oursOid*: string
        theirsOid*: string

    ThreeWayResult* = object
        adds*: Table[string, string]
        addModes*: Table[string, string]
        deletes*: seq[string]
        conflicts*: seq[ConflictEntry]

proc diff_trees_rec(repoDir, oldTreeOid, newTreeOid, prefix: string,
        filters: seq[string], outDiffs: var seq[TreeDiffEntry]) {.gcsafe.} =
    if oldTreeOid == newTreeOid:
        return
    if oldTreeOid.len == 0 and newTreeOid.len == 0:
        return
    let oldEntries = if oldTreeOid.len > 0: load_tree_node(repoDir, oldTreeOid) else: @[]
    let newEntries = if newTreeOid.len > 0: load_tree_node(repoDir, newTreeOid) else: @[]
    let unscoped = filters.len == 0
    var oi = 0
    var ni = 0
    while oi < oldEntries.len or ni < newEntries.len:
        let takeOld = ni >= newEntries.len or
            (oi < oldEntries.len and cmp(oldEntries[oi].name, newEntries[ni].name) < 0)
        let takeNew = oi >= oldEntries.len or
            (ni < newEntries.len and cmp(newEntries[ni].name, oldEntries[oi].name) < 0)
        if takeOld:
            let oe = oldEntries[oi]
            inc oi
            let key = join_repo_key(prefix, oe.name)
            if oe.kind == TreeKindDir:
                if unscoped or filter_may_descend(filters, key):
                    diff_trees_rec(repoDir, oe.oid, "", key, filters, outDiffs)
            elif unscoped or filter_matches(filters, key):
                outDiffs.add(TreeDiffEntry(
                    path: key, oldPresent: true, newPresent: false,
                    oldOid: oe.oid, oldMode: entry_mode(oe.kind)))
        elif takeNew:
            let ne = newEntries[ni]
            inc ni
            let key = join_repo_key(prefix, ne.name)
            if ne.kind == TreeKindDir:
                if unscoped or filter_may_descend(filters, key):
                    diff_trees_rec(repoDir, "", ne.oid, key, filters, outDiffs)
            elif unscoped or filter_matches(filters, key):
                outDiffs.add(TreeDiffEntry(
                    path: key, oldPresent: false, newPresent: true,
                    newOid: ne.oid, newMode: entry_mode(ne.kind)))
        else:
            let oe = oldEntries[oi]
            let ne = newEntries[ni]
            inc oi
            inc ni
            let key = join_repo_key(prefix, oe.name)
            if oe.kind == TreeKindDir and ne.kind == TreeKindDir:
                if oe.oid != ne.oid and (unscoped or filter_may_descend(filters, key)):
                    diff_trees_rec(repoDir, oe.oid, ne.oid, key, filters, outDiffs)
            elif oe.kind != TreeKindDir and ne.kind != TreeKindDir:
                if (oe.oid != ne.oid or oe.kind != ne.kind) and (unscoped or filter_matches(filters, key)):
                    outDiffs.add(TreeDiffEntry(
                        path: key, oldPresent: true, newPresent: true,
                        oldOid: oe.oid, newOid: ne.oid,
                        oldMode: entry_mode(oe.kind), newMode: entry_mode(ne.kind)))
            elif oe.kind == TreeKindDir:
                if unscoped or filter_may_descend(filters, key):
                    diff_trees_rec(repoDir, oe.oid, "", key, filters, outDiffs)
                if unscoped or filter_matches(filters, key):
                    outDiffs.add(TreeDiffEntry(
                        path: key, oldPresent: false, newPresent: true,
                        newOid: ne.oid, newMode: entry_mode(ne.kind)))
            else:
                if unscoped or filter_matches(filters, key):
                    outDiffs.add(TreeDiffEntry(
                        path: key, oldPresent: true, newPresent: false,
                        oldOid: oe.oid, oldMode: entry_mode(oe.kind)))
                if unscoped or filter_may_descend(filters, key):
                    diff_trees_rec(repoDir, "", ne.oid, key, filters, outDiffs)

type DiffBag = ref object
    rows: seq[TreeDiffEntry]

proc diff_trees*(repoDir, oldTreeOid, newTreeOid: string,
        filters: seq[string] = @[]): seq[TreeDiffEntry] {.gcsafe.} =
    if not record_read_active():
        let bag = DiffBag()
        discard with_record_read(repoDir, proc() {.gcsafe.} =
            bag.rows = diff_trees(repoDir, oldTreeOid, newTreeOid, filters))
        return bag.rows
    result = @[]
    diff_trees_rec(resolve_repo_dir(repoDir), oldTreeOid, newTreeOid, "", filters, result)

proc diff_commits*(repoDir: string, oldCommit, newCommit: COMMIT,
        filters: seq[string] = @[]): seq[TreeDiffEntry] {.gcsafe.} =
    let oldUseTree = oldCommit.treeOid.len > 0 or oldCommit.commitContent.len == 0
    let newUseTree = newCommit.treeOid.len > 0 or newCommit.commitContent.len == 0
    if oldUseTree and newUseTree:
        return diff_trees(repoDir, oldCommit.treeOid, newCommit.treeOid, filters)
    let oldState = commit_tips_and_modes(repoDir, oldCommit, filters)
    let newState = commit_tips_and_modes(repoDir, newCommit, filters)
    var paths: seq[string] = @[]
    for p in oldState.tips.keys:
        paths.add(p)
    for p in newState.tips.keys:
        if p notin oldState.tips:
            paths.add(p)
    paths.sort()
    result = @[]
    for p in paths:
        let op = oldState.tips.hasKey(p)
        let np = newState.tips.hasKey(p)
        let oo = if op: oldState.tips[p] else: ""
        let no = if np: newState.tips[p] else: ""
        let om = if op: mode_of(oldState.modes, p) else: ""
        let nm = if np: mode_of(newState.modes, p) else: ""
        if op and np and oo == no and om == nm:
            continue
        result.add(TreeDiffEntry(
            path: p, oldPresent: op, newPresent: np,
            oldOid: oo, newOid: no, oldMode: om, newMode: nm))

proc add_diff_as_updates(diffs: seq[TreeDiffEntry], res: var ThreeWayResult) {.gcsafe.} =
    for d in diffs:
        if not d.newPresent:
            res.deletes.add(d.path)
        else:
            res.adds[d.path] = d.newOid
            if is_symlink_mode(d.newMode):
                res.addModes[d.path] = modeSymlink

type
    SideEntry = object
        present: bool
        kind: char
        oid: string

proc `==`(a, b: SideEntry): bool {.inline, gcsafe.} =
    if not a.present and not b.present:
        return true
    a.present == b.present and a.kind == b.kind and a.oid == b.oid

proc emit_dir_deletes(repoDir, treeOid, prefix: string, res: var ThreeWayResult) {.gcsafe.} =
    var diffs: seq[TreeDiffEntry] = @[]
    diff_trees_rec(repoDir, treeOid, "", prefix, @[], diffs)
    add_diff_as_updates(diffs, res)

proc emit_dir_adds(repoDir, treeOid, prefix: string, res: var ThreeWayResult) {.gcsafe.} =
    var diffs: seq[TreeDiffEntry] = @[]
    diff_trees_rec(repoDir, "", treeOid, prefix, @[], diffs)
    add_diff_as_updates(diffs, res)

proc three_way_rec(repoDir, baseTree, ourTree, theirTree, prefix: string,
        res: var ThreeWayResult) {.gcsafe.} =
    if ourTree == theirTree or theirTree == baseTree:
        return
    if ourTree == baseTree:
        var diffs: seq[TreeDiffEntry] = @[]
        diff_trees_rec(repoDir, baseTree, theirTree, prefix, @[], diffs)
        add_diff_as_updates(diffs, res)
        return
    let bList = if baseTree.len > 0: load_tree_node(repoDir, baseTree) else: @[]
    let oList = if ourTree.len > 0: load_tree_node(repoDir, ourTree) else: @[]
    let tList = if theirTree.len > 0: load_tree_node(repoDir, theirTree) else: @[]
    var bi = 0
    var oi = 0
    var ti = 0
    while bi < bList.len or oi < oList.len or ti < tList.len:
        var name = ""
        var hasName = false
        if bi < bList.len:
            name = bList[bi].name
            hasName = true
        if oi < oList.len and ((not hasName) or cmp(oList[oi].name, name) < 0):
            name = oList[oi].name
            hasName = true
        if ti < tList.len and ((not hasName) or cmp(tList[ti].name, name) < 0):
            name = tList[ti].name
        var b, o, t: SideEntry
        if bi < bList.len and bList[bi].name == name:
            b = SideEntry(present: true, kind: bList[bi].kind, oid: bList[bi].oid)
            inc bi
        if oi < oList.len and oList[oi].name == name:
            o = SideEntry(present: true, kind: oList[oi].kind, oid: oList[oi].oid)
            inc oi
        if ti < tList.len and tList[ti].name == name:
            t = SideEntry(present: true, kind: tList[ti].kind, oid: tList[ti].oid)
            inc ti
        if o == t or t == b:
            continue
        let key = join_repo_key(prefix, name)
        if o == b:
            if not t.present:
                if b.kind == TreeKindDir:
                    emit_dir_deletes(repoDir, b.oid, key, res)
                else:
                    res.deletes.add(key)
            elif t.kind == TreeKindDir:
                if b.present and b.kind != TreeKindDir:
                    res.deletes.add(key)
                    emit_dir_adds(repoDir, t.oid, key, res)
                else:
                    var diffs: seq[TreeDiffEntry] = @[]
                    diff_trees_rec(repoDir, (if b.present: b.oid else: ""), t.oid, key, @[], diffs)
                    add_diff_as_updates(diffs, res)
            else:
                if b.present and b.kind == TreeKindDir:
                    emit_dir_deletes(repoDir, b.oid, key, res)
                res.adds[key] = t.oid
                if t.kind == TreeKindLink:
                    res.addModes[key] = modeSymlink
        else:
            if o.present and o.kind == TreeKindDir and t.present and t.kind == TreeKindDir:
                let bSub = if b.present and b.kind == TreeKindDir: b.oid else: ""
                three_way_rec(repoDir, bSub, o.oid, t.oid, key, res)
            else:
                let oLeaf = if o.present and o.kind != TreeKindDir: o.oid else: ""
                let tLeaf = if t.present and t.kind != TreeKindDir: t.oid else: ""
                res.conflicts.add(ConflictEntry(path: key, oursOid: oLeaf, theirsOid: tLeaf))

type MergeBag = ref object
    res: ThreeWayResult

proc three_way_merge_trees*(repoDir, baseTreeOid, ourTreeOid,
        theirTreeOid: string): ThreeWayResult {.gcsafe.} =
    if not record_read_active():
        let bag = MergeBag()
        discard with_record_read(repoDir, proc() {.gcsafe.} =
            bag.res = three_way_merge_trees(repoDir, baseTreeOid, ourTreeOid, theirTreeOid))
        return bag.res
    result.adds = initTable[string, string]()
    result.addModes = initTable[string, string]()
    result.deletes = @[]
    result.conflicts = @[]
    three_way_rec(resolve_repo_dir(repoDir), baseTreeOid, ourTreeOid, theirTreeOid, "", result)
    result.deletes.sort()

proc tree_touches_path*(repoDir: string, commit: COMMIT, pathKey: string): bool {.gcsafe.} =
    if pathKey.len == 0:
        return true
    if commit.changes.len > 0:
        for p in commit.changes.keys:
            if path_is_under(pathKey, p):
                return true
        return false
    if commit.treeOid.len == 0:
        return false
    var parentTree = ""
    if commit.parents.len > 0 and commit.parents[0].len > 0:
        let parentLoaded = load_commit_raw(repoDir, commit.parents[0])
        if parentLoaded.ok:
            if parentLoaded.commit.treeOid.len > 0:
                parentTree = parentLoaded.commit.treeOid
            elif parentLoaded.commit.commitContent.len > 0:
                return diff_commits(repoDir, parentLoaded.commit, commit, @[pathKey]).len > 0
    if parentTree == commit.treeOid:
        return false
    diff_trees(repoDir, parentTree, commit.treeOid, @[pathKey]).len > 0

type TreeCollectBag = ref object
    known: HashSet[string]
    trees: seq[string]
    blobs: HashSet[string]

proc collect_tree_diff_walk(repoDir, baseTreeOid, targetTreeOid: string, bag: TreeCollectBag) {.gcsafe.} =
    if targetTreeOid.len == 0 or targetTreeOid == baseTreeOid or targetTreeOid in bag.known:
        return
    bag.known.incl(targetTreeOid)
    bag.trees.add(targetTreeOid)
    let targetEntries = load_tree_node(repoDir, targetTreeOid)
    let baseEntries = if baseTreeOid.len > 0: load_tree_node(repoDir, baseTreeOid) else: @[]
    for te in targetEntries:
        let bIdx = find_sorted_index(baseEntries, te.name, it.name)
        if bIdx >= 0 and baseEntries[bIdx].kind == te.kind and baseEntries[bIdx].oid == te.oid:
            continue
        if te.kind == TreeKindDir:
            let baseSub = if bIdx >= 0 and baseEntries[bIdx].kind == TreeKindDir:
                baseEntries[bIdx].oid else: ""
            collect_tree_diff_walk(repoDir, baseSub, te.oid, bag)
        else:
            bag.blobs.incl(te.oid)

proc collect_tree_diff_oids*(repoDir, baseTreeOid, targetTreeOid: string,
        knownTrees: var HashSet[string], outTrees: var seq[string],
        outBlobs: var HashSet[string]) {.gcsafe.} =
    let bag = TreeCollectBag(known: knownTrees, trees: outTrees, blobs: outBlobs)
    if record_read_active():
        collect_tree_diff_walk(repoDir, baseTreeOid, targetTreeOid, bag)
    else:
        discard with_record_read(repoDir, proc() {.gcsafe.} =
            collect_tree_diff_walk(repoDir, baseTreeOid, targetTreeOid, bag))
    knownTrees = bag.known
    outTrees = bag.trees
    outBlobs = bag.blobs

proc replay_commit_histories*(repoDir: string, commitOids: seq[string]) {.gcsafe.} =
    ## Replays newly fetched/pushed commits in parent-before-child order into
    ## `.Forrest/histories/` using subtree-skipping `diff_commits` and parallel
    ## `HistoryWriteBatch` (avoiding uncached per-path tree lookups and sequential mkdirs).
    if commitOids.len == 0:
        return
    let dir = resolve_repo_dir(repoDir)
    var oidSet = initHashSet[string](max(16, commitOids.len))
    var loaded = initTable[string, COMMIT](max(16, commitOids.len))
    for oid in commitOids:
        if oid.len == 0 or oid in oidSet:
            continue
        let r = load_commit_raw(dir, oid)
        if r.ok:
            oidSet.incl(oid)
            loaded[oid] = r.commit
    var ordered: seq[string] = @[]
    var visited = initHashSet[string](max(16, oidSet.len))
    proc visit(oid: string) {.gcsafe.} =
        if oid in visited or oid notin oidSet:
            return
        visited.incl(oid)
        for p in loaded[oid].parents:
            if p in oidSet:
                visit(p)
        ordered.add(oid)
    for oid in commitOids:
        visit(oid)
    var histBatch = init_history_write_batch(dir)
    for oid in ordered:
        let c = loaded[oid]
        if c.treeOid.len == 0:
            flush_history_batch(histBatch)
            merge_v1_histories_to_shards(dir, c.commitContent)
            continue
        if c.parents.len == 0 or c.parents[0].len == 0:
            continue
        let pCommit =
            if loaded.hasKey(c.parents[0]): loaded[c.parents[0]]
            else:
                let pLoaded = load_commit_raw(dir, c.parents[0])
                if not pLoaded.ok: continue
                pLoaded.commit
        for d in diff_commits(dir, pCommit, c):
            if not d.newPresent:
                queue_history_preserve_deleted(histBatch, d.path, d.oldOid, d.oldMode)
            else:
                queue_history_append(histBatch, d.path, d.newOid, d.newMode,
                    d.oldOid, d.oldMode, dedupExisting = true)
    flush_history_batch(histBatch)

proc refresh_headtree_from_diffs*(repoDir, oldTreeOid, newTreeOid: string,
        diffs: openArray[TreeDiffEntry], oldWasEmpty: bool = false,
        materialize: bool = true): HeadTree {.discardable, gcsafe.} =
    ## Incrementally updates `.Forrest/serialized/headtree.bin` from `diff_commits`
    ## output without re-walking Merkle trees. Entries are loaded only when
    ## `materialize` is set; discard callers pass `false` to skip that decode.
    if newTreeOid.len == 0 or is_bare_repo(repoDir):
        return HeadTree()
    var deltas = newSeqOfCap[HeadTreeDelta](diffs.len)
    for d in diffs:
        if not append_headtree_delta(deltas, d.path, d.newPresent, d.newOid, d.newMode):
            if materialize:
                return load_or_build_headtree(repoDir, newTreeOid)
            discard load_or_build_headtree(repoDir, newTreeOid)
            return HeadTree()
    stream_update_headtree_from_deltas(repoDir, oldTreeOid, newTreeOid, deltas, oldWasEmpty)
    if materialize:
        result = load_or_build_headtree(repoDir, newTreeOid)
