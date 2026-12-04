import std/[algorithm, os, strutils, tables]

import base, commitbase, data, merge, stage
import ../lib/[clearing, filehasher, repopath, serializeinteractions]
import ../TYPEDEFS/[indexObj, stashObj]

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
    var headTips = initTable[string, string]()
    var headSubj = ""
    if headOid.len > 0:
        let loaded = load_commit(headOid, repo)
        if loaded.error.len > 0:
            fail(loaded.error)
        headTips = snapshot_tips(loaded.commit.commitContent)
        headSubj = commit_subject(loaded.commit.commitMessage)

    let index = return_index_as_table(repo)
    var workFiles = initTable[string, string]()
    var workDeleted: seq[string] = @[]
    var untrackedFiles = initTable[string, string]()

    for path, headFileOid in headTips.pairs:
        let native = fs(repo, path)
        if native.len > 0 and fileExists(native):
            let diskOid = hash_file_contents_for_OID(native)
            if diskOid != headFileOid:
                workFiles[path] = data.hash_object(native, repo)
        else:
            workDeleted.add(path)

    for path, entry in index.pairs:
        if entry.action != actionAdd or headTips.hasKey(path):
            continue
        let native = fs(repo, path)
        if native.len > 0 and fileExists(native):
            workFiles[path] = data.hash_object(native, repo)
        elif path notin workDeleted:
            workDeleted.add(path)

    if includeUntracked:
        let matcher = load_clearing(repo)
        for native in walk_worktree(root).files:
            let key = normalize_repo_path(native, root)
            if key.len == 0 or key == "." or is_ignored(matcher, key, false):
                continue
            let trackedInHead = headTips.hasKey(key)
            let stagedAdd = index.hasKey(key) and index[key].action == actionAdd
            let stagedDel = index.hasKey(key) and index[key].action == actionDelete
            if (not trackedInHead and not stagedAdd) or stagedDel:
                untrackedFiles[key] = data.hash_object(native, repo)

    if index.len == 0 and workFiles.len == 0 and workDeleted.len == 0 and untrackedFiles.len == 0:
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
        worktreeDeleted: workDeleted,
        untrackedFiles: untrackedFiles)

    var stashes = return_stashes(repo)
    stashes.insert(entry, 0)
    serialize_and_write_stashes(stashes, repo)

    # Restore worktree and index to clean HEAD
    for path in workFiles.keys():
        if headTips.hasKey(path):
            base.write_worktree_file(repo, path, data.get_object(headTips[path], repo))
        else:
            let native = fs(repo, path)
            if native.len > 0 and fileExists(native):
                removeFile(native)
                remove_empty_parents(root, native)
    for path in workDeleted:
        if headTips.hasKey(path):
            base.write_worktree_file(repo, path, data.get_object(headTips[path], repo))
    for path, idxEntry in index.pairs:
        if idxEntry.action == actionAdd and not headTips.hasKey(path):
            let native = fs(repo, path)
            if native.len > 0 and fileExists(native):
                removeFile(native)
                remove_empty_parents(root, native)
    for path in untrackedFiles.keys():
        let native = fs(repo, path)
        if native.len > 0 and fileExists(native):
            removeFile(native)
            remove_empty_parents(root, native)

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
        let native = fs(repo, path)
        if native.len > 0 and fileExists(native) and hash_file_contents_for_OID(native) != oid:
            fail("untracked file already exists and would be overwritten: " & path)

    var baseTips = initTable[string, string]()
    if entry.baseOid.len > 0:
        let loaded = load_commit(entry.baseOid, repo)
        if loaded.error.len == 0:
            baseTips = snapshot_tips(loaded.commit.commitContent)

    var conflicts: seq[string] = @[]
    var workKeys: seq[string] = @[]
    for path in entry.worktreeFiles.keys():
        workKeys.add(path)
    workKeys.sort()

    for path in workKeys:
        let stashOid = entry.worktreeFiles[path]
        let native = fs(repo, path)
        let baseTip = if baseTips.hasKey(path): baseTips[path] else: ""
        if native.len > 0 and fileExists(native):
            let curText = readFile(native)
            let curOid = hash_contents_for_OID(curText)
            if curOid == stashOid:
                continue
            if baseTip.len > 0 and curOid != baseTip:
                let marked = merge.conflict_text(curText, data.get_object(stashOid, repo), "Stashed changes")
                base.write_worktree_file(repo, path, marked)
                conflicts.add(path)
                continue
            if baseTip.len == 0:
                let marked = merge.conflict_text(curText, data.get_object(stashOid, repo), "Stashed changes")
                base.write_worktree_file(repo, path, marked)
                conflicts.add(path)
                continue
        base.write_worktree_file(repo, path, data.get_object(stashOid, repo))

    for path in entry.worktreeDeleted:
        let native = fs(repo, path)
        if native.len > 0 and fileExists(native):
            let curOid = hash_file_contents_for_OID(native)
            let baseTip = if baseTips.hasKey(path): baseTips[path] else: ""
            if baseTip.len == 0 or curOid == baseTip:
                removeFile(native)
                remove_empty_parents(root, native)
            else:
                conflicts.add(path)

    for path, oid in entry.untrackedFiles.pairs:
        base.write_worktree_file(repo, path, data.get_object(oid, repo))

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
