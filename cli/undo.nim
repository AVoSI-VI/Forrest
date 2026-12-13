import std/[algorithm, sets, tables]

import base, branch, commitbase, data, merge, reflog, stage, treediff
import ../lib/[headcache, historystore, repopath, serializeinteractions, statcache, treestore]
import ../TYPEDEFS/[commitObj, indexObj]

proc fail(message: string) =
    echo message
    quit(QuitFailure)

proc head_tips_and_modes(repo: string, filters: seq[string] = @[]): tuple[
        tips, modes: Table[string, string]] =
    result.tips = initTable[string, string]()
    result.modes = initTable[string, string]()
    let headOid = current_commit_oid(repo)
    if headOid.len == 0:
        return
    let loaded = load_commit(headOid, repo)
    if loaded.error.len > 0:
        fail(loaded.error)
    if is_unscoped_filters(filters) and loaded.commit.treeOid.len > 0:
        return headtree_to_tips_and_modes(load_or_build_headtree(repo, loaded.commit.treeOid))
    commit_tips_and_modes(repo, loaded.commit, filters)

proc run_restore*(paths: seq[string], staged: bool = false, worktree: bool = false, source: string = "") =
    ## Restores working-tree files/symlinks and/or staged index entries safely per path.
    let repo = open_repo()
    if paths.len == 0:
        fail("restore requires at least one path")
    let root = worktree_root(repo)
    let selected = user_path_keys(paths, root)
    if selected.error.len > 0:
        fail(selected.error)

    let doStaged = staged
    let doWorktree = worktree or (not staged)
    let headInfo = head_tips_and_modes(repo, selected.keys)
    let headTips = headInfo.tips
    let headModes = headInfo.modes
    var index = return_index_as_table(repo)

    var srcTips: Table[string, string]
    var srcModes: Table[string, string]
    var workSrcTips: Table[string, string]
    var workSrcModes: Table[string, string]
    if source.len > 0:
        let loaded = load_ref(source, repo)
        if loaded.error.len > 0:
            fail(loaded.error)
        let st =
            if is_unscoped_filters(selected.keys) and loaded.commit.treeOid.len > 0:
                let cached = try_load_headtree(repo, loaded.commit.treeOid)
                if cached.hit: headtree_to_tips_and_modes(cached.tree)
                else: commit_tips_and_modes(repo, loaded.commit, selected.keys)
            else:
                commit_tips_and_modes(repo, loaded.commit, selected.keys)
        srcTips = st.tips
        srcModes = st.modes
        workSrcTips = srcTips
        workSrcModes = srcModes
    else:
        srcTips = headTips
        srcModes = headModes
        if doStaged:
            workSrcTips = headTips
            workSrcModes = headModes
        else:
            workSrcTips = initTable[string, string]()
            workSrcModes = initTable[string, string]()
            for p, oid in headTips.pairs:
                workSrcTips[p] = oid
            for p, m in headModes.pairs:
                if is_symlink_mode(m):
                    workSrcModes[p] = modeSymlink
            for p, entry in index.pairs:
                if not filter_matches(selected.keys, p):
                    continue
                if entry.action == actionDelete:
                    if workSrcTips.hasKey(p):
                        workSrcTips.del(p)
                    if workSrcModes.hasKey(p):
                        workSrcModes.del(p)
                else:
                    workSrcTips[p] = entry.oid
                    if is_symlink_mode(normalize_mode(entry.mode)):
                        workSrcModes[p] = modeSymlink
                    elif workSrcModes.hasKey(p):
                        workSrcModes.del(p)

    var known = initHashSet[string]()
    for p in srcTips.keys(): known.incl(p)
    for p in headTips.keys(): known.incl(p)
    for p in index.keys(): known.incl(p)
    for p in workSrcTips.keys(): known.incl(p)

    var targetSet = initHashSet[string]()
    for key in selected.keys:
        var matched = false
        for candidate in known:
            if path_is_under(key, candidate):
                targetSet.incl(candidate)
                matched = true
        if not matched:
            fail("path did not match any file(s) known to Forrest: " & key)

    var targets: seq[string] = @[]
    for p in targetSet:
        targets.add(p)
    targets.sort()

    let cache = if doWorktree: load_statcache_sorted(repo) else: init_sorted_statcache()
    var statDeltas: seq[StatCacheDelta] = @[]
    var forceSave = false
    for p in targets:
        if doStaged:
            let hasSrc = srcTips.hasKey(p)
            let hasHead = headTips.hasKey(p)
            if hasSrc:
                let sMode = mode_of(srcModes, p)
                if hasHead and headTips[p] == srcTips[p] and mode_of(headModes, p) == sMode:
                    if index.hasKey(p):
                        index.del(p)
                else:
                    index[p] = IndexEntry(action: actionAdd, oid: srcTips[p], mode: sMode)
            else:
                if hasHead:
                    index[p] = IndexEntry(action: actionDelete, oid: "", mode: "")
                elif index.hasKey(p):
                    index.del(p)
        if doWorktree:
            let native = worktree_file(root, p)
            if workSrcTips.hasKey(p):
                let mode = mode_of(workSrcModes, p)
                let oid = workSrcTips[p]
                let err = base.write_worktree_entry(repo, p, data.get_object(oid, repo), mode)
                if err.len > 0:
                    fail(err)
                record_stat_delta(statDeltas, forceSave, cache, find_statcache_entry(cache, p),
                    p, lstat_entry(native), oid, mode)
            elif source.len == 0 and (not doStaged) and index.hasKey(p) and index[p].action == actionDelete:
                fail("path is staged for deletion (use --staged or --source): " & p)
            elif source.len > 0 or doStaged:
                if native.len > 0 and entry_exists(native):
                    remove_worktree_entry(native)
                    remove_empty_parents(root, native)
                remove_stat_delta(statDeltas, cache, p)

    if doStaged:
        serialize_and_write_index(index, repo)
    if doWorktree:
        apply_statcache_deltas_and_save(repo, cache, statDeltas, forceWrite = forceSave)

proc update_deleted_from_diffs(repo: string, diffs: openArray[TreeDiffEntry]) =
    var added: seq[string] = @[]
    var deleted: seq[string] = @[]
    for d in diffs:
        if not d.newPresent:
            deleted.add(d.path)
        elif not d.oldPresent:
            added.add(d.path)
    update_deleted_incremental(repo, added, deleted)

proc lookup_in_target(repo: string, commit: COMMIT, targetHt: HeadTree,
        hasTargetHt: bool, path: string): tuple[found: bool, oid, mode: string] {.inline.} =
    if hasTargetHt:
        let idx = find_headtree_entry(targetHt, path)
        if idx < 0:
            return (false, "", "")
        let e = targetHt.entries[idx]
        return (true, headtree_entry_oid(e), headtree_entry_mode(e))
    lookup_commit_entry(repo, commit, path)

proc run_reset*(args: seq[string], soft: bool = false, mixed: bool = false, hard: bool = false) =
    ## Moves HEAD (and the current branch) to a target ref/OID with --soft, --mixed, or --hard.
    var modes = 0
    if soft: inc modes
    if mixed: inc modes
    if hard: inc modes
    if modes > 1:
        fail("choose one of --soft, --mixed, or --hard")
    if args.len > 1:
        fail("reset takes at most one target ref or OID")

    let repo = open_repo()
    let targetRef = if args.len == 1: args[0] else: "HEAD"
    let loaded = load_ref(targetRef, repo)
    if loaded.error.len > 0:
        fail(loaded.error)

    let oldOid = current_commit_oid(repo)
    let oldCommit = if oldOid.len > 0: get_commit(oldOid, repo) else: COMMIT()
    let refLabel = current_ref_label(repo)
    let oldIndex = return_index_as_table(repo)

    if soft:
        let diffs = diff_commits(repo, oldCommit, loaded.commit)
        let hasTargetHt = loaded.commit.treeOid.len > 0 and not is_bare_repo(repo)
        let targetHt = if hasTargetHt:
            refresh_headtree_from_diffs(repo, oldCommit.treeOid, loaded.commit.treeOid, diffs,
                oldWasEmpty = (oldOid.len == 0))
            else: HeadTree()
        var newIndex = initTable[string, IndexEntry]()
        for d in diffs:
            if d.oldPresent:
                newIndex[d.path] = IndexEntry(action: actionAdd, oid: d.oldOid, mode: d.oldMode)
            else:
                newIndex[d.path] = IndexEntry(action: actionDelete, oid: "", mode: "")
        for p, entry in oldIndex.pairs:
            let tgt = lookup_in_target(repo, loaded.commit, targetHt, hasTargetHt, p)
            if entry.action == actionDelete:
                if tgt.found:
                    newIndex[p] = IndexEntry(action: actionDelete, oid: "", mode: "")
                elif newIndex.hasKey(p):
                    newIndex.del(p)
            else:
                let m = normalize_mode(entry.mode)
                if tgt.found and tgt.oid == entry.oid and tgt.mode == m:
                    if newIndex.hasKey(p):
                        newIndex.del(p)
                else:
                    newIndex[p] = IndexEntry(action: actionAdd, oid: entry.oid, mode: m)
        update_head_oid(loaded.oid, repo)
        serialize_and_write_index(newIndex, repo)
        update_deleted_from_diffs(repo, diffs)
        clear_merge_state(repo)
    elif hard:
        let root = worktree_root(repo)
        if oldIndex.len > 0:
            let hasTargetHt = loaded.commit.treeOid.len > 0
            var targetHt: HeadTree
            if hasTargetHt:
                if oldCommit.treeOid.len > 0:
                    let diffs = diff_commits(repo, oldCommit, loaded.commit)
                    targetHt = refresh_headtree_from_diffs(repo, oldCommit.treeOid,
                        loaded.commit.treeOid, diffs, oldWasEmpty = (oldOid.len == 0))
                else:
                    targetHt = load_or_build_headtree(repo, loaded.commit.treeOid)
            for p, entry in oldIndex.pairs:
                if entry.action == actionAdd and
                        not lookup_in_target(repo, loaded.commit, targetHt, hasTargetHt, p).found:
                    let native = worktree_file(root, p)
                    if native.len > 0 and entry_exists(native):
                        remove_worktree_entry(native)
                        remove_empty_parents(root, native)
        branch.switch_to_commit(loaded.oid, oldOid, repo, forceRewriteDirty = true)
        update_head_oid(loaded.oid, repo)
        serialize_and_write_index(initTable[string, IndexEntry](), repo)
        clear_merge_state(repo)
    else:
        let diffs = diff_commits(repo, oldCommit, loaded.commit)
        update_head_oid(loaded.oid, repo)
        serialize_and_write_index(initTable[string, IndexEntry](), repo)
        update_deleted_from_diffs(repo, diffs)
        discard refresh_headtree_from_diffs(repo, oldCommit.treeOid, loaded.commit.treeOid, diffs,
            oldWasEmpty = (oldOid.len == 0), materialize = false)
        clear_merge_state(repo)

    record_reflog(oldOid, loaded.oid, refLabel, "reset: moving to " & targetRef, repo)
    let subj = commit_subject(loaded.commit.commitMessage)
    if subj.len > 0:
        echo "HEAD is now at " & loaded.oid[0 .. 7] & " " & subj
    else:
        echo "HEAD is now at " & loaded.oid[0 .. 7]

proc run_revert*(args: seq[string], noCommit: bool = false) =
    ## Creates a new commit reversing the file changes introduced by the target commit.
    if args.len != 1:
        fail("revert requires one commit ref or OID")
    let repo = open_repo()
    let blocked = branch.worktree_block(repo)
    if blocked.len > 0:
        fail(blocked)
    let ourOid = current_commit_oid(repo)
    if ourOid.len == 0:
        fail("no commits")
    let loaded = load_ref(args[0], repo)
    if loaded.error.len > 0:
        fail(loaded.error)
    if loaded.commit.parents.len > 1:
        fail("cannot revert a merge commit")

    let parentOid = if loaded.commit.parents.len == 1: loaded.commit.parents[0] else: ""
    let merged = merge.compute_three_way_merge(repo, loaded.oid, ourOid, parentOid)
    if merged.error.len > 0:
        fail(merged.error)

    var index = return_index_as_table(repo)
    let shortOid = if loaded.oid.len > 8: loaded.oid[0 .. 7] else: loaded.oid
    let subj = commit_subject(loaded.commit.commitMessage)
    let label = if subj.len > 0: "parent of " & shortOid & " (" & subj & ")" else: "parent of " & shortOid
    let conflicts = merge.apply_three_way(repo, merged.updates, label, index)
    serialize_and_write_index(index, repo)
    if conflicts.len > 0:
        write_merge_conflicts(conflicts, repo)
        echo "conflicts:"
        for path in conflicts:
            echo "  " & path
        quit(QuitFailure)
    if index.len == 0:
        echo "nothing to revert"
        return
    if noCommit:
        echo "revert staged; commit to finish"
        return
    let ourCommit = get_commit(ourOid, repo)
    let msg = "Revert \"" & subj & "\"\n\nThis reverts commit " & loaded.oid & "."
    let newOid = stage.commit_staged(msg, @[ourOid],
        if ourCommit.treeOid.len > 0: initTable[string, seq[string]]() else: ourCommit.commitContent,
        repo, baseModes = ourCommit.modes, baseTreeOid = ourCommit.treeOid)
    if not is_oid_hex(newOid):
        fail(newOid)
    clear_merge_state(repo)
    record_reflog(ourOid, newOid, current_ref_label(repo), "revert: " & subj, repo)
    echo newOid
