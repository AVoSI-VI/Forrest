import std/[algorithm, os, tables]

import data, base, branch, commitbase, reflog
import ../lib/[repopath, serializeinteractions]
import ../TYPEDEFS/indexObj

type
    ConflictEntry* = object
        path*: string
        oursOid*: string
        theirsOid*: string

    ThreeWayResult* = object
        adds*: Table[string, string]
        deletes*: seq[string]
        conflicts*: seq[ConflictEntry]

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

proc take_add(repo: string, index: var Table[string, IndexEntry], path, oid: string) =
    base.write_worktree_file(repo, path, data.get_object(oid, repo))
    index[path] = IndexEntry(action: actionAdd, oid: oid)

proc take_delete(repo: string, index: var Table[string, IndexEntry], path: string) =
    let native = fs(repo, path)
    if native.len > 0 and fileExists(native):
        removeFile(native)
    index[path] = IndexEntry(action: actionDelete, oid: "")

type
    ComputedMerge* = object
        snapshot*: Table[string, seq[string]]
        updates*: ThreeWayResult
        error*: string

proc copy_history(history: seq[string]): seq[string] =
    result = @[]
    for oid in history:
        result.add(oid)

proc apply_updates_to_snapshot(ourSnap: Table[string, seq[string]], updates: ThreeWayResult): Table[string, seq[string]] =
    ## Ours, plus clean adds and deletes. Conflicted paths keep our history.
    result = initTable[string, seq[string]]()
    for path, history in ourSnap.pairs:
        result[path] = copy_history(history)
    for path, oid in updates.adds.pairs:
        var history = if result.hasKey(path): result[path] else: @[]
        if history.len == 0 or history[^1] != oid:
            history.add(oid)
        result[path] = history
    for path in updates.deletes:
        if result.hasKey(path):
            result.del(path)

proc snapshot_of(repo, oid: string): tuple[snap: Table[string, seq[string]], error: string] =
    if oid.len == 0:
        return (initTable[string, seq[string]](), "")
    let loaded = commitbase.load_commit(oid, repo)
    if loaded.error.len > 0:
        return (initTable[string, seq[string]](), loaded.error)
    (loaded.commit.commitContent, "")

proc merge_snapshots*(baseSnap, ourSnap, theirSnap: Table[string, seq[string]]): ThreeWayResult =
    ## Pure 3-way snapshot merge returning adds, deletes, and conflicts without disk I/O.
    result.adds = initTable[string, string]()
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
        if ourTip == theirTip:
            continue
        elif ourTip == baseTip:
            if theirTip.len == 0:
                result.deletes.add(path)
            else:
                result.adds[path] = theirTip
        elif theirTip == baseTip:
            continue
        else:
            result.conflicts.add(ConflictEntry(path: path, oursOid: ourTip, theirsOid: theirTip))

proc compute_three_way_merge*(repoDir, baseOid, ourOid, theirOid: string): ComputedMerge =
    ## Pure 3-way merge of three commits. Does not read or write the worktree or index.
    ## `snapshot` is the merged commit tree when `updates.conflicts` is empty.
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    if repo.len == 0 or not dirExists(repo):
        return ComputedMerge(error: "not a Forrest repository")
    let baseSnap = snapshot_of(repo, baseOid)
    if baseSnap.error.len > 0:
        return ComputedMerge(error: baseSnap.error)
    let ourSnap = snapshot_of(repo, ourOid)
    if ourSnap.error.len > 0:
        return ComputedMerge(error: ourSnap.error)
    let theirSnap = snapshot_of(repo, theirOid)
    if theirSnap.error.len > 0:
        return ComputedMerge(error: theirSnap.error)
    result.updates = merge_snapshots(baseSnap.snap, ourSnap.snap, theirSnap.snap)
    result.snapshot = apply_updates_to_snapshot(ourSnap.snap, result.updates)

proc apply_three_way*(repo: string, res: ThreeWayResult, label: string,
        index: var Table[string, IndexEntry]): seq[string] =
    ## Applies a 3-way merge result to the worktree and index, returning conflicted paths.
    result = @[]
    for path, oid in res.adds.pairs:
        take_add(repo, index, path, oid)
    for path in res.deletes:
        take_delete(repo, index, path)
    for c in res.conflicts:
        let marked = conflict_text(side_text(repo, c.oursOid), side_text(repo, c.theirsOid), label)
        base.write_worktree_file(repo, c.path, marked)
        result.add(c.path)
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
