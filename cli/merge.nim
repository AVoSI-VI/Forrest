import std/[algorithm, os, tables]

import data, base, branch, commitbase, configcmd, reflog, treediff
import ../lib/[repopath, serializeinteractions, statcache, treestore]
import ../TYPEDEFS/[commitObj, indexObj]

export ConflictEntry, ThreeWayResult

proc require_repo(): string =
    result = find_repo_dir()
    if result.len == 0:
        echo "not a Forrest repository"

proc fs(repo, key: string): string =
    worktree_file(worktree_root(repo), key)

proc merge_base*(repo, ours, theirs: string): string =
    let oursAncestors = commitbase.ancestors(repo, ours)
    var pending = @[theirs]
    var seen: seq[string] = @[]
    while pending.len > 0:
        let current = pending.pop()
        if current.len == 0 or current in seen:
            continue
        seen.add(current)
        if current in oursAncestors:
            return current
        for parent in commitbase.get_commit(current, repo).parents:
            pending.add(parent)
    ""

proc tip(snapshot: Table[string, seq[string]], path: string): string =
    if (not snapshot.hasKey(path)) or snapshot[path].len == 0:
        return ""
    snapshot[path][^1]

proc collect_paths(paths: var seq[string], snapshot: Table[string, seq[string]]) =
    for path in snapshot.keys():
        if path notin paths:
            paths.add(path)

proc conflict_text*(ours, theirs, label: string): string =
    result = "<<<<<<< HEAD\n"
    result.add(ours)
    if ours.len == 0 or ours[^1] != '\n':
        result.add('\n')
    result.add("=======\n")
    result.add(theirs)
    if theirs.len == 0 or theirs[^1] != '\n':
        result.add('\n')
    result.add(">>>>>>> " & label & "\n")

proc side_text*(repo, oid: string): string =
    if oid.len == 0:
        return ""
    data.get_object(oid, repo)

proc take_add(repo: string, index: var Table[string, IndexEntry], path, oid, mode: string) =
    let normMode = normalize_mode(mode)
    let err = base.write_worktree_entry(repo, path, data.get_object(oid, repo), normMode)
    if err.len > 0:
        echo err
        quit(QuitFailure)
    index[path] = IndexEntry(action: actionAdd, oid: oid, mode: normMode)

proc take_delete(repo: string, index: var Table[string, IndexEntry], path: string) =
    let root = worktree_root(repo)
    let native = fs(repo, path)
    if native.len > 0 and entry_exists(native):
        remove_worktree_entry(native)
        remove_empty_parents(root, native)
    index[path] = IndexEntry(action: actionDelete, oid: "", mode: "")

type
    ComputedMerge* = object
        mergedTreeOid*: string
        updates*: ThreeWayResult
        error*: string

proc merge_snapshots*(baseSnap, ourSnap, theirSnap: Table[string, seq[string]],
        baseModes: Table[string, string] = initTable[string, string](),
        ourModes: Table[string, string] = initTable[string, string](),
        theirModes: Table[string, string] = initTable[string, string]()): ThreeWayResult =
    ## Pure 3-way snapshot merge returning adds, modes, deletes, and conflicts without disk I/O.
    result.adds = initTable[string, string]()
    result.addModes = initTable[string, string]()
    result.deletes = @[]
    result.conflicts = @[]
    var paths: seq[string] = @[]
    collect_paths(paths, baseSnap)
    collect_paths(paths, ourSnap)
    collect_paths(paths, theirSnap)
    paths.sort()
    for path in paths:
        let baseTip = tip(baseSnap, path)
        let ourTip = tip(ourSnap, path)
        let theirTip = tip(theirSnap, path)
        let baseMode = if baseTip.len > 0: mode_of(baseModes, path) else: ""
        let ourMode = if ourTip.len > 0: mode_of(ourModes, path) else: ""
        let theirMode = if theirTip.len > 0: mode_of(theirModes, path) else: ""
        if ourTip == theirTip and ourMode == theirMode:
            continue
        elif ourTip == baseTip and ourMode == baseMode:
            if theirTip.len == 0:
                result.deletes.add(path)
            else:
                result.adds[path] = theirTip
                if is_symlink_mode(theirMode):
                    result.addModes[path] = modeSymlink
        elif theirTip == baseTip and theirMode == baseMode:
            continue
        else:
            result.conflicts.add(ConflictEntry(path: path, oursOid: ourTip, theirsOid: theirTip))

proc load_commit_opt(repo, oid: string): tuple[c: COMMIT, error: string] =
    if oid.len == 0:
        return (COMMIT(), "")
    let loaded = commitbase.load_commit(oid, repo)
    (loaded.commit, loaded.error)

proc updates_to_index(updates: ThreeWayResult): Table[string, IndexEntry] =
    result = initTable[string, IndexEntry](max(16, updates.adds.len + updates.deletes.len))
    for p in updates.deletes:
        result[p] = IndexEntry(action: actionDelete, oid: "", mode: "")
    for p, oid in updates.adds.pairs:
        result[p] = IndexEntry(action: actionAdd, oid: oid, mode: mode_of(updates.addModes, p))

proc compute_three_way_merge*(repoDir, baseOid, ourOid, theirOid: string): ComputedMerge =
    ## Pure 3-way merge of three commits. Does not read or write the worktree or index.
    ## Uses O(1) subtree-skipping Merkle merge for v2 commits and builds `mergedTreeOid`.
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    if repo.len == 0 or not dirExists(repo):
        return ComputedMerge(error: "not a Forrest repository")
    let bRes = load_commit_opt(repo, baseOid)
    if bRes.error.len > 0:
        return ComputedMerge(error: bRes.error)
    let oRes = load_commit_opt(repo, ourOid)
    if oRes.error.len > 0:
        return ComputedMerge(error: oRes.error)
    let tRes = load_commit_opt(repo, theirOid)
    if tRes.error.len > 0:
        return ComputedMerge(error: tRes.error)

    let bIsTree = bRes.c.treeOid.len > 0 or bRes.c.commitContent.len == 0
    let oIsTree = oRes.c.treeOid.len > 0 or oRes.c.commitContent.len == 0
    let tIsTree = tRes.c.treeOid.len > 0 or tRes.c.commitContent.len == 0

    var batch = init_tree_write_batch(repo, compression_enabled(repo))
    var ourTree = oRes.c.treeOid
    if bIsTree and oIsTree and tIsTree:
        result.updates = three_way_merge_trees(repo, bRes.c.treeOid, oRes.c.treeOid, tRes.c.treeOid)
    else:
        var bSnap = bRes.c.commitContent
        var bModes = bRes.c.modes
        if bRes.c.treeOid.len > 0:
            let st = commit_tips_and_modes(repo, bRes.c)
            bSnap = initTable[string, seq[string]]()
            for p, oid in st.tips.pairs: bSnap[p] = @[oid]
            bModes = st.modes
        var oSnap = oRes.c.commitContent
        var oModes = oRes.c.modes
        if oRes.c.treeOid.len > 0:
            let st = commit_tips_and_modes(repo, oRes.c)
            oSnap = initTable[string, seq[string]]()
            for p, oid in st.tips.pairs: oSnap[p] = @[oid]
            oModes = st.modes
        var tSnap = tRes.c.commitContent
        var tModes = tRes.c.modes
        if tRes.c.treeOid.len > 0:
            let st = commit_tips_and_modes(repo, tRes.c)
            tSnap = initTable[string, seq[string]]()
            for p, oid in st.tips.pairs: tSnap[p] = @[oid]
            tModes = st.modes
        result.updates = merge_snapshots(bSnap, oSnap, tSnap, bModes, oModes, tModes)
        if ourTree.len == 0 and oRes.c.commitContent.len > 0:
            let built = build_tree_from_v1_commit(repo, batch, oRes.c)
            if built.error.len > 0:
                return ComputedMerge(error: built.error)
            ourTree = built.oid

    if result.updates.conflicts.len == 0:
        let applied = apply_index_to_tree(repo, batch, ourTree,
            updates_to_index(result.updates), collectChanges = false)
        if applied.error.len > 0:
            return ComputedMerge(error: applied.error)
        result.mergedTreeOid = applied.oid

proc apply_three_way*(repo: string, res: ThreeWayResult, label: string,
        index: var Table[string, IndexEntry]): seq[string] =
    ## Applies a 3-way merge result to the worktree and index, returning conflicted paths.
    result = @[]
    var cache = load_statcache(repo)
    var deletes = res.deletes
    deletes.sort(proc(a, b: string): int = cmp(b.len, a.len))
    for path in deletes:
        take_delete(repo, index, path)
        remove_stat(cache, path)
    var addKeys: seq[string] = @[]
    for path in res.adds.keys():
        addKeys.add(path)
    addKeys.sort()
    for path in addKeys:
        let mode = mode_of(res.addModes, path)
        take_add(repo, index, path, res.adds[path], mode)
        record_stat(cache, path, fs(repo, path), res.adds[path], mode)
    for c in res.conflicts:
        let marked = conflict_text(side_text(repo, c.oursOid), side_text(repo, c.theirsOid), label)
        let err = base.write_worktree_entry(repo, c.path, marked, modeRegular)
        if err.len > 0:
            echo err
            quit(QuitFailure)
        remove_stat(cache, c.path)
        result.add(c.path)
    if cache.dirty:
        save_statcache(repo, cache)
    result.sort()

proc merge_branch*(tag: string) =
    let repo = require_repo()
    if repo.len == 0:
        quit(QuitFailure)
    let branches = return_branches_as_table(repo)
    if not branches.hasKey(tag):
        echo "branch does not exist: " & tag
        return
    let theirOid = branches[tag]
    if theirOid.len == 0:
        echo "branch has no commits"
        return
    let blocked = branch.worktree_block(repo)
    if blocked.len > 0:
        echo blocked
        return
    let ourOid = current_commit_oid(repo)
    if commitbase.is_ancestor(repo, theirOid, ourOid):
        echo "already up to date"
        return
    if commitbase.is_ancestor(repo, ourOid, theirOid):
        branch.switch_to_commit(theirOid, ourOid, repo)
        update_head_oid(theirOid, repo)
        record_reflog(ourOid, theirOid, current_ref_label(repo), "merge " & tag & ": Fast-forward", repo)
        echo "fast-forward"
        return
    let baseOid = merge_base(repo, ourOid, theirOid)
    if baseOid.len == 0:
        echo "no common ancestor"
        return
    let merged = compute_three_way_merge(repo, baseOid, ourOid, theirOid)
    if merged.error.len > 0:
        echo merged.error
        return
    var index = return_index_as_table(repo)
    let conflicts = apply_three_way(repo, merged.updates, tag, index)
    serialize_and_write_index(index, repo)
    write_merge_head(theirOid, repo)
    if conflicts.len > 0:
        write_merge_conflicts(conflicts, repo)
        echo "conflicts:"
        for path in conflicts:
            echo "  " & path
        return
    echo "merge staged; commit to finish"
