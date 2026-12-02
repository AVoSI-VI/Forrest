import std/[os, strutils, tables]

import jsony

import data, base, stage
import ../lib/[repopath, serializeinteractions]
import ../TYPEDEFS/commitObj

proc read_tree_commit(repo: string, commitContent: Table[string, seq[string]]) =
    base.empty_current_directory(repo)
    for key, history in commitContent.pairs:
        if history.len == 0:
            continue
        base.write_worktree_file(repo, key, data.get_object(history[^1], repo))

proc looks_like_oid(value: string): bool =
    if value.len != 64:
        return false
    for c in value:
        if c notin {'0' .. '9', 'a' .. 'f'}:
            return false
    true

proc unresolved_conflicts(repo: string): bool =
    let index = return_index_as_table(repo)
    for path in read_merge_conflicts(repo):
        if path notin index:
            return true
    false

proc parents_for_next_commit(repo: string): seq[string] =
    let headOid = current_commit_oid(repo)
    let merging = read_merge_head(repo)
    if merging.len > 0:
        if headOid.len > 0:
            result.add(headOid)
        result.add(merging)
        return
    if headOid.len > 0:
        result.add(headOid)

proc get_commit*(oid: string, repoDir: string = ""): COMMIT =
    let raw = data.get_commit_objects(oid, repoDir).strip()
    if raw.len > 0 and raw[0] == '[':
        let old = raw.fromJson(tuple[commitMessage: string, commitContent: Table[string, seq[string]], changes: Table[string, seq[string]]])
        return COMMIT(commitMessage: old.commitMessage, commitContent: old.commitContent, changes: old.changes, parents: @[])
    raw.fromJson(COMMIT)

proc commit*(message: string, repoDir: string = ""): string =
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    if repo.len == 0 or not dirExists(repo):
        return "not a Forrest repository"
    if unresolved_conflicts(repo):
        return "resolve merge conflicts and add them before committing"
    let headOid = current_commit_oid(repo)
    var baseSnapshot = initTable[string, seq[string]]()
    if headOid.len > 0:
        baseSnapshot = get_commit(headOid, repo).commitContent
    let oid = stage.commit_staged(message, parents_for_next_commit(repo), baseSnapshot, repo)
    if looks_like_oid(oid):
        clear_merge_state(repo)
    oid

proc checkout_commit*(oid: string, repoDir: string = "") =
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    let objectMapAtTimeOfCommit = get_commit(oid, repo)
    read_tree_commit(repo, objectMapAtTimeOfCommit.commitContent)
