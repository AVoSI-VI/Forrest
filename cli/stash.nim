import std/[algorithm, sets, strutils, tables]

import base, commitbase, data, merge, stage
import ../lib/[clearing, filehasher, headcache, repopath, serializeinteractions, statcache, treestore]
import ../TYPEDEFS/[commitObj, indexObj, stashObj]

proc fail(message: string) =
    echo message
    quit(QuitFailure)

proc fs(repo, key: string): string =
    worktree_file(worktree_root(repo), key)

proc parse_stash_index(args: seq[string]): int =
    if args.len == 0:
        return 0
    if args.len > 1:
        fail("too many arguments")
    var raw = args[0].strip()
    if raw.startsWith("stash@{") and raw.endsWith("}"):
        raw = raw[7 .. ^2]
    try:
        result = parseInt(raw)
    except ValueError:
        fail("invalid stash selector: " & args[0])
    if result < 0:
        fail("invalid stash selector: " & args[0])

proc stash_push(repo, customMessage: string, includeUntracked: bool) =
    let root = worktree_root(repo)
    let headOid = current_commit_oid(repo)
    var useHt = false
    var headHt = HeadTree()
    var headTips = initTable[string, string]()
    var headModes = initTable[string, string]()
    var headSubj = ""
    if headOid.len > 0:
        let loaded = load_commit(headOid, repo)
        if loaded.error.len > 0:
            fail(loaded.error)
        if loaded.commit.treeOid.len > 0:
            headHt = load_or_build_headtree(repo, loaded.commit.treeOid)
            useHt = true
        else:
            let st = commit_tips_and_modes(repo, loaded.commit)
            headTips = st.tips
            headModes = st.modes
        headSubj = commit_subject(loaded.commit.commitMessage)

    proc head_has(path: string): bool =
        if useHt: find_headtree_entry(headHt, path) >= 0 else: headTips.hasKey(path)

    proc head_entry(path: string): tuple[found: bool, oid, mode: string] =
        if useHt:
            let idx = find_headtree_entry(headHt, path)
            if idx < 0: return (false, "", "")
            return (true, headtree_entry_oid(headHt.entries[idx]), headtree_entry_mode(headHt.entries[idx]))
        if not headTips.hasKey(path):
            return (false, "", "")
        (true, headTips[path], mode_of(headModes, path))

    let index = return_index_as_table(repo)
    var cache = load_statcache(repo)
    var dirCache = initTable[string, bool]()
    var workFiles = initTable[string, string]()
    var workModes = initTable[string, string]()
    var workDeleted: seq[string] = @[]
    var untrackedFiles = initTable[string, string]()
    var untrackedModes = initTable[string, string]()

    if useHt:
        for e in headHt.entries:
            let path = e.path
            if not cached_has_symlink_ancestor(root, path, dirCache):
                let native = fs(repo, path)
                let st = lstat_entry(native)
                if st.ok and not st.isDir:
                    let rawHit = stat_matches_raw(cache, path, st)
                    if rawHit.hit:
                        if rawHit.oidRaw == e.oidRaw and rawHit.modeByte == e.modeByte:
                            continue
                    else:
                        let res = resolve_worktree_oid(cache, path, native, st)
                        if res.error.len > 0:
                            if cache.dirty:
                                save_statcache(repo, cache)
                            fail(res.error)
                        if res.oid == headtree_entry_oid(e) and res.mode == headtree_entry_mode(e):
                            continue
                    let saved = data.hash_entry_object(native, repo)
                    if saved.error.len > 0:
                        if cache.dirty:
                            save_statcache(repo, cache)
                        fail(saved.error)
                    workFiles[path] = saved.oid
                    if is_symlink_mode(saved.mode):
                        workModes[path] = modeSymlink
                    continue
            workDeleted.add(path)
    else:
        for path, headFileOid in headTips.pairs:
            let headMode = mode_of(headModes, path)
            if not cached_has_symlink_ancestor(root, path, dirCache):
                let native = fs(repo, path)
                let st = lstat_entry(native)
                if st.ok and not st.isDir:
                    let res = resolve_worktree_oid(cache, path, native, st)
                    if res.error.len > 0:
                        if cache.dirty:
                            save_statcache(repo, cache)
                        fail(res.error)
                    if res.oid != headFileOid or res.mode != headMode:
                        let saved = data.hash_entry_object(native, repo)
                        if saved.error.len > 0:
                            if cache.dirty:
                                save_statcache(repo, cache)
                            fail(saved.error)
                        workFiles[path] = saved.oid
                        if is_symlink_mode(saved.mode):
                            workModes[path] = modeSymlink
                    continue
            workDeleted.add(path)

    for path, entry in index.pairs:
        if entry.action != actionAdd or head_has(path):
            continue
        if worktree_entry_exists(root, path):
            let native = fs(repo, path)
            let saved = data.hash_entry_object(native, repo)
            if saved.error.len > 0:
                if cache.dirty:
                    save_statcache(repo, cache)
                fail(saved.error)
            workFiles[path] = saved.oid
            if is_symlink_mode(saved.mode):
                workModes[path] = modeSymlink
        elif path notin workDeleted:
            workDeleted.add(path)

    if includeUntracked:
        let headCount = if useHt: headHt.entries.len else: headTips.len
        var trackedKeys = initHashSet[string](max(16, headCount + index.len))
        if useHt:
            for e in headHt.entries:
                if not (index.hasKey(e.path) and index[e.path].action == actionDelete):
                    trackedKeys.incl(e.path)
        else:
            for k in headTips.keys():
                if not (index.hasKey(k) and index[k].action == actionDelete):
                    trackedKeys.incl(k)
        for k, e in index.pairs:
            if e.action == actionAdd:
                trackedKeys.incl(k)
        let matcher = load_clearing_from(repo, trackedKeys)
        let walked = walk_worktree_entries(root, ".",
            proc(d: string): bool = should_prune_dir(matcher, d))
        for err in walked.errors:
            fail(err)
        for item in walked.entries:
            let key = item.key
            if key.len == 0 or key == "." or is_ignored(matcher, key, false):
                continue
            let trackedInHead = head_has(key)
            let stagedAdd = index.hasKey(key) and index[key].action == actionAdd
            let stagedDel = index.hasKey(key) and index[key].action == actionDelete
            if (not trackedInHead and not stagedAdd) or stagedDel:
                let saved = data.hash_entry_object(item.native, repo)
                if saved.error.len > 0:
                    fail(saved.error)
                untrackedFiles[key] = saved.oid
                if is_symlink_mode(saved.mode):
                    untrackedModes[key] = modeSymlink

    if index.len == 0 and workFiles.len == 0 and workDeleted.len == 0 and untrackedFiles.len == 0:
        if cache.dirty:
            save_statcache(repo, cache)
        echo "No local changes to save"
        return

    workDeleted.sort()
    let branchLabel = current_ref_label(repo)
    let ts = rfc3339_utc_now()
    let shortOid = if headOid.len > 8: headOid[0 .. 7] else: headOid
    let msg =
        if customMessage.len > 0:
            "On " & branchLabel & ": " & customMessage
        elif shortOid.len > 0:
            if headSubj.len > 0:
                "WIP on " & branchLabel & ": " & shortOid & " " & headSubj
            else:
                "WIP on " & branchLabel & ": " & shortOid
        else:
            "WIP on " & branchLabel
    let stashId = hash_contents_for_OID(ts & "|" & branchLabel & "|" & headOid & "|" & msg)[0 .. 11]
    let entry = StashObj(
        id: stashId,
        message: msg,
        branch: branchLabel,
        baseOid: headOid,
        timestamp: ts,
        index: index,
        worktreeFiles: workFiles,
        worktreeModes: workModes,
        worktreeDeleted: workDeleted,
        untrackedFiles: untrackedFiles,
        untrackedModes: untrackedModes)

    var stashes = return_stashes(repo)
    stashes.insert(entry, 0)
    serialize_and_write_stashes(stashes, repo)

    # Restore worktree and index to clean HEAD (remove extras first, then restore HEAD entries)
    for path in workFiles.keys():
        if not head_has(path):
            let native = fs(repo, path)
            if native.len > 0 and entry_exists(native):
                remove_worktree_entry(native)
                remove_empty_parents(root, native)
            remove_stat(cache, path)
    for path, idxEntry in index.pairs:
        if idxEntry.action == actionAdd and not head_has(path):
            let native = fs(repo, path)
            if native.len > 0 and entry_exists(native):
                remove_worktree_entry(native)
                remove_empty_parents(root, native)
            remove_stat(cache, path)
    for path in untrackedFiles.keys():
        let native = fs(repo, path)
        if native.len > 0 and entry_exists(native):
            remove_worktree_entry(native)
            remove_empty_parents(root, native)
        remove_stat(cache, path)
    for path in workFiles.keys():
        let h = head_entry(path)
        if h.found:
            let err = base.write_worktree_entry(repo, path, data.get_object(h.oid, repo), h.mode)
            if err.len > 0:
                fail(err)
            record_stat(cache, path, fs(repo, path), h.oid, h.mode)
    for path in workDeleted:
        let h = head_entry(path)
        if h.found:
            let err = base.write_worktree_entry(repo, path, data.get_object(h.oid, repo), h.mode)
            if err.len > 0:
                fail(err)
            record_stat(cache, path, fs(repo, path), h.oid, h.mode)

    if cache.dirty:
        save_statcache(repo, cache)
    serialize_and_write_index(initTable[string, IndexEntry](), repo)
    clear_merge_state(repo)
    echo "Saved working directory and index state " & msg

proc stash_list(repo: string) =
    let stashes = return_stashes(repo)
    for i, entry in stashes:
        echo "stash@{" & $i & "}: " & entry.message

proc stash_apply(repo: string, idx: int, dropAfter: bool) =
    var stashes = return_stashes(repo)
    if idx < 0 or idx >= stashes.len:
        fail("stash not found: stash@{" & $idx & "}")
    let entry = stashes[idx]
    let root = worktree_root(repo)

    for path, oid in entry.untrackedFiles.pairs:
        if worktree_entry_exists(root, path):
            let h = hash_worktree_entry(fs(repo, path))
            if h.oid != oid or h.mode != mode_of(entry.untrackedModes, path):
                fail("untracked file already exists and would be overwritten: " & path)

    var hasBaseCommit = false
    var baseCommit = COMMIT()
    var baseUseHt = false
    var baseHt = HeadTree()
    if entry.baseOid.len > 0:
        let loaded = load_commit(entry.baseOid, repo)
        if loaded.error.len == 0:
            hasBaseCommit = true
            baseCommit = loaded.commit
            if baseCommit.treeOid.len > 0:
                let cached = try_load_headtree(repo, baseCommit.treeOid)
                if cached.hit:
                    baseHt = cached.tree
                    baseUseHt = true

    proc lookup_base(path: string): tuple[tip, mode: string] =
        if not hasBaseCommit:
            return ("", "")
        if baseUseHt:
            let idx = find_headtree_entry(baseHt, path)
            if idx < 0: return ("", "")
            return (headtree_entry_oid(baseHt.entries[idx]), headtree_entry_mode(baseHt.entries[idx]))
        let found = lookup_commit_entry(repo, baseCommit, path)
        if not found.found: return ("", "")
        (found.oid, found.mode)

    var conflicts: seq[string] = @[]
    var workKeys: seq[string] = @[]
    for path in entry.worktreeFiles.keys():
        workKeys.add(path)
    workKeys.sort()
    var cache = load_statcache(repo)

    for path in workKeys:
        let stashOid = entry.worktreeFiles[path]
        let stashMode = mode_of(entry.worktreeModes, path)
        let baseInfo = lookup_base(path)
        let baseTip = baseInfo.tip
        let baseMode = baseInfo.mode
        if worktree_entry_exists(root, path):
            let native = fs(repo, path)
            let cur = read_worktree_entry_bytes(native)
            let curOid = hash_contents_for_OID(cur.data)
            if curOid == stashOid and cur.mode == stashMode:
                continue
            if (baseTip.len > 0 and (curOid != baseTip or cur.mode != baseMode)) or baseTip.len == 0:
                let marked = merge.conflict_text(cur.data, data.get_object(stashOid, repo), "Stashed changes")
                let err = base.write_worktree_entry(repo, path, marked, modeRegular)
                if err.len > 0:
                    fail(err)
                remove_stat(cache, path)
                conflicts.add(path)
                continue
        let err = base.write_worktree_entry(repo, path, data.get_object(stashOid, repo), stashMode)
        if err.len > 0:
            fail(err)
        record_stat(cache, path, fs(repo, path), stashOid, stashMode)

    for path in entry.worktreeDeleted:
        if worktree_entry_exists(root, path):
            let native = fs(repo, path)
            let cur = hash_worktree_entry(native)
            let baseInfo = lookup_base(path)
            let baseTip = baseInfo.tip
            let baseMode = baseInfo.mode
            if baseTip.len == 0 or (cur.oid == baseTip and cur.mode == baseMode):
                remove_worktree_entry(native)
                remove_empty_parents(root, native)
                remove_stat(cache, path)
            else:
                conflicts.add(path)

    for path, oid in entry.untrackedFiles.pairs:
        let uMode = mode_of(entry.untrackedModes, path)
        let err = base.write_worktree_entry(repo, path, data.get_object(oid, repo), uMode)
        if err.len > 0:
            fail(err)
        record_stat(cache, path, fs(repo, path), oid, uMode)

    if cache.dirty:
        save_statcache(repo, cache)

    var index = return_index_as_table(repo)
    for path, idxEntry in entry.index.pairs:
        if path notin conflicts:
            index[path] = idxEntry
    serialize_and_write_index(index, repo)

    if conflicts.len > 0:
        conflicts.sort()
        write_merge_conflicts(conflicts, repo)
        echo "conflicts:"
        for path in conflicts:
            echo "  " & path
        quit(QuitFailure)

    echo "Applied stash@{" & $idx & "}: " & entry.message
    if dropAfter:
        stashes.delete(idx)
        serialize_and_write_stashes(stashes, repo)
        echo "Dropped stash@{" & $idx & "}: " & entry.message

proc stash_drop(repo: string, idx: int) =
    var stashes = return_stashes(repo)
    if idx < 0 or idx >= stashes.len:
        fail("stash not found: stash@{" & $idx & "}")
    let removed = stashes[idx]
    stashes.delete(idx)
    serialize_and_write_stashes(stashes, repo)
    echo "Dropped stash@{" & $idx & "}: " & removed.message

proc run_stash*(args: seq[string], message: string = "", includeUntracked: bool = false) =
    let repo = open_repo()
    let action = if args.len == 0: "push" else: args[0]
    let rest = if args.len > 1: args[1 .. ^1] else: @[]
    case action
    of "push", "save":
        if rest.len > 0:
            fail("stash push does not take positional arguments (use -m for message)")
        stash_push(repo, message, includeUntracked)
    of "list":
        if rest.len > 0 or message.len > 0 or includeUntracked:
            fail("stash list does not accept arguments or flags")
        stash_list(repo)
    of "apply":
        if message.len > 0 or includeUntracked:
            fail("stash apply does not accept --message or --includeUntracked")
        stash_apply(repo, parse_stash_index(rest), dropAfter = false)
    of "pop":
        if message.len > 0 or includeUntracked:
            fail("stash pop does not accept --message or --includeUntracked")
        stash_apply(repo, parse_stash_index(rest), dropAfter = true)
    of "drop":
        if message.len > 0 or includeUntracked:
            fail("stash drop does not accept --message or --includeUntracked")
        stash_drop(repo, parse_stash_index(rest))
    else:
        fail("unknown stash subcommand: " & action & " (expected push, list, apply, pop, or drop)")
