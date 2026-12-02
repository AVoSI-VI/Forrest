import std/[os, tables]

import data, base, branch, commitbase
import ../lib/[repopath, serializeinteractions]
import ../TYPEDEFS/indexObj

proc require_repo(): string =
    result = find_repo_dir()
    if result.len == 0:
        echo "not a Forrest repository"

proc fs(repo, key: string): string =
    let native = worktree_file(worktree_root(repo), key)
    native

proc ancestors(repo, oid: string): seq[string] =
    result = @[]
    var pending = @[oid]
    while pending.len > 0:
        let current = pending.pop()
        if current.len == 0 or current in result:
            continue
        result.add(current)
        for parent in commitbase.get_commit(current, repo).parents:
            pending.add(parent)

proc is_ancestor(repo, older, newer: string): bool =
    if older.len == 0:
        return true
    if newer.len == 0:
        return false
    older in ancestors(repo, newer)

proc merge_base(repo, ours, theirs: string): string =
    let oursAncestors = ancestors(repo, ours)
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

proc conflict_text(ours, theirs, tag: string): string =
    result = "<<<<<<< HEAD\n"
    result.add(ours)
    if ours.len == 0 or ours[^1] != '\n':
        result.add('\n')
    result.add("=======\n")
    result.add(theirs)
    if theirs.len == 0 or theirs[^1] != '\n':
        result.add('\n')
    result.add(">>>>>>> " & tag & "\n")

proc side_text(repo, oid: string): string =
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
    if is_ancestor(repo, theirOid, ourOid):
        echo "already up to date"
        return
    if is_ancestor(repo, ourOid, theirOid):
        branch.switch_to_commit(theirOid, ourOid, repo)
        point_branch(read_head(repo), theirOid, repo)
        echo "fast-forward"
        return
    let baseOid = merge_base(repo, ourOid, theirOid)
    if baseOid.len == 0:
        echo "no common ancestor"
        return
    let baseSnap = commitbase.get_commit(baseOid, repo).commitContent
    let ourSnap = commitbase.get_commit(ourOid, repo).commitContent
    let theirSnap = commitbase.get_commit(theirOid, repo).commitContent
    var paths: seq[string] = @[]
    collect_paths(paths, baseSnap)
    collect_paths(paths, ourSnap)
    collect_paths(paths, theirSnap)
    var index = return_index_as_table(repo)
    var conflicts: seq[string] = @[]
    for path in paths:
        let baseTip = tip(baseSnap, path)
        let ourTip = tip(ourSnap, path)
        let theirTip = tip(theirSnap, path)
        if ourTip == theirTip:
            continue
        elif ourTip == baseTip:
            if theirTip.len == 0:
                take_delete(repo, index, path)
            else:
                take_add(repo, index, path, theirTip)
        elif theirTip == baseTip:
            continue
        else:
            let marked = conflict_text(side_text(repo, ourTip), side_text(repo, theirTip), tag)
            base.write_worktree_file(repo, path, marked)
            conflicts.add(path)
    serialize_and_write_index(index, repo)
    write_merge_head(theirOid, repo)
    if conflicts.len > 0:
        write_merge_conflicts(conflicts, repo)
        echo "conflicts:"
        for path in conflicts:
            echo "  " & path
        return
    echo "merge staged; commit to finish"
