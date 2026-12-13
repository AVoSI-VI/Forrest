import std/[sets, tables, times]

import jsony

import data, configcmd, treediff
import ../lib/[headcache, historystore, lmdbcrash, repopath, serializeinteractions, statcache, treestore]
import ../TYPEDEFS/[indexObj, commitObj]

proc rfc3339_utc_now*(): string =
    now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")

proc snapshot_to_tree*(repo: string, batch: var TreeWriteBatch,
        snap: Table[string, seq[string]], modes: Table[string, string]): tuple[oid, error: string] =
    if snap.len == 0:
        return ("", "")
    var idx = initTable[string, IndexEntry](max(16, snap.len))
    for path, hist in snap.pairs:
        if hist.len > 0:
            idx[path] = IndexEntry(action: actionAdd, oid: hist[^1], mode: mode_of(modes, path))
    let res = apply_index_to_tree(repo, batch, "", idx, collectChanges = false)
    (res.oid, res.error)

proc commit_staged*(message: string, parents: seq[string],
        baseSnapshot: Table[string, seq[string]] = initTable[string, seq[string]](),
        repoDir: string = "",
        allowEmpty: bool = false,
        useDiffBase: bool = false,
        diffBaseSnapshot: Table[string, seq[string]] = initTable[string, seq[string]](),
        authorName: string = "",
        authorEmail: string = "",
        baseModes: Table[string, string] = initTable[string, string](),
        diffBaseModes: Table[string, string] = initTable[string, string](),
        baseTreeOid: string = "",
        diffBaseTreeOid: string = ""): string =
    let repo = resolve_repo_dir(repoDir)
    let index = return_index_as_table(repo)
    if index.len == 0 and parents.len < 2 and not allowEmpty:
        return "nothing to commit"

    var batch = init_tree_write_batch(repo, compression_enabled(repo))
    var effectiveBaseTree = baseTreeOid
    if effectiveBaseTree.len == 0:
        if baseSnapshot.len > 0:
            let built = snapshot_to_tree(repo, batch, baseSnapshot, baseModes)
            if built.error.len > 0:
                return built.error
            effectiveBaseTree = built.oid
        elif (not useDiffBase) and parents.len > 0 and parents[0].len > 0 and data.has_commit(parents[0], repo):
            let pCommit = data.load_commit_obj(parents[0], repo)
            if pCommit.treeOid.len > 0:
                effectiveBaseTree = pCommit.treeOid
            elif pCommit.commitContent.len > 0:
                let built = build_tree_from_v1_commit(repo, batch, pCommit)
                if built.error.len > 0:
                    return built.error
                effectiveBaseTree = built.oid

    let nextTree = apply_index_to_tree(repo, batch, effectiveBaseTree, index)
    if nextTree.error.len > 0:
        return nextTree.error

    var changes = initTable[string, seq[string]]()
    var changedCount = 0
    var addedPaths: seq[string] = @[]
    var deletedPaths: seq[string] = @[]
    var hasDeletes = false
    let delSet = toHashSet(return_deleted(repo))
    var histBatch = init_history_write_batch(repo)

    for ch in nextTree.changes:
        if ch.action == actionDelete:
            hasDeletes = true
            if ch.prevFound:
                deletedPaths.add(ch.path)
                inc changedCount
                if changedCount <= MaxInlineCommitChanges:
                    changes[ch.path] = @[]
                queue_history_preserve_deleted(histBatch, ch.path, ch.prevOid, ch.prevMode)
            elif parents.len >= 2:
                deletedPaths.add(ch.path)
                inc changedCount
                if changedCount <= MaxInlineCommitChanges:
                    changes[ch.path] = @[]
        elif ch.action == actionAdd:
            let m = normalize_mode(ch.newMode)
            let isDiff = (not ch.prevFound) or ch.prevOid != ch.newOid or ch.prevMode != m
            if isDiff or parents.len >= 2:
                addedPaths.add(ch.path)
                inc changedCount
                if changedCount <= MaxInlineCommitChanges:
                    changes[ch.path] = @[ch.newOid]
            if isDiff and (ch.prevFound or ch.path in delSet):
                queue_history_append(histBatch, ch.path, ch.newOid, m, ch.prevOid, ch.prevMode)

    if useDiffBase:
        var effectiveDiffBase = diffBaseTreeOid
        if effectiveDiffBase.len == 0 and diffBaseSnapshot.len > 0:
            let built = snapshot_to_tree(repo, batch, diffBaseSnapshot, diffBaseModes)
            if built.error.len > 0:
                return built.error
            effectiveDiffBase = built.oid
        let diffs = diff_trees(repo, effectiveDiffBase, nextTree.oid)
        changedCount = diffs.len
        changes = initTable[string, seq[string]]()
        if changedCount <= MaxInlineCommitChanges:
            for d in diffs:
                if not d.newPresent:
                    changes[d.path] = @[]
                else:
                    changes[d.path] = @[d.newOid]

    if changedCount > MaxInlineCommitChanges:
        changes.clear()
    if changedCount == 0 and parents.len < 2 and not allowEmpty:
        return "nothing to commit"

    let commitRecord = COMMIT(
        commitMessage: message,
        authorName: if authorName.len > 0: authorName else: author_name(repo),
        authorEmail: if authorEmail.len > 0: authorEmail else: author_email(repo),
        timestamp: rfc3339_utc_now(),
        treeOid: nextTree.oid,
        changedCount: changedCount,
        commitContent: initTable[string, seq[string]](),
        changes: changes,
        modes: initTable[string, string](),
        parents: parents)
    let oid =
        try:
            data.write_commit_objects(commitRecord.toJson(), repo)
        except CatchableError as e:
            return e.msg
    flush_history_batch(histBatch)
    update_deleted_incremental(repo, addedPaths, deletedPaths)
    update_head_oid(oid, repo)
    pause_crash(caAfterRef)
    serialize_and_write_index(initTable[string, IndexEntry](), repo)
    if not is_bare_repo(repo):
        stream_update_headtree_from_changes(repo, effectiveBaseTree, nextTree.oid,
            nextTree.changes, oldWasEmpty = (effectiveBaseTree.len == 0))
    if hasDeletes and not is_bare_repo(repo):
        let cache = load_statcache_sorted(repo)
        var statDeltas: seq[StatCacheDelta] = @[]
        for ch in nextTree.changes:
            if ch.action == actionDelete:
                remove_stat_delta(statDeltas, cache, ch.path)
        apply_statcache_deltas_and_save(repo, cache, statDeltas)
    oid
