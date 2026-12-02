import std/[algorithm, os, strutils, tables]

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

proc is_hex_prefix(value: string): bool =
    if value.len < 8 or value.len >= 64:
        return false
    for c in value:
        if c notin {'0' .. '9', 'a' .. 'f'}:
            return false
    true

proc find_commits_by_prefix(prefix, repoDir: string): seq[string] =
    result = @[]
    let commitsDir = resolve_repo_dir(repoDir) / "commits"
    if not dirExists(commitsDir):
        return
    let bucket = prefix[0 .. 1]
    let shardDir = commitsDir / bucket
    if dirExists(shardDir):
        for kind, path in walkDir(shardDir):
            if kind != pcFile:
                continue
            let oid = bucket & extractFilename(path)
            if is_oid_hex(oid) and oid.startsWith(prefix) and oid notin result:
                result.add(oid)
    for kind, path in walkDir(commitsDir):
        if kind != pcFile:
            continue
        let oid = extractFilename(path)
        if is_oid_hex(oid) and oid.startsWith(prefix) and oid notin result:
            result.add(oid)
    result.sort()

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
    ## Loads a commit. Missing `authorName`, `authorEmail`, `timestamp`, and
    ## `parents` stay empty so commits written before those fields existed still load.
    let raw = data.get_commit_objects(oid, repoDir).strip()
    if raw.len == 0:
        raise newException(ValueError, "commit not found: " & oid)
    if raw[0] == '[':
        let old = raw.fromJson(tuple[commitMessage: string, commitContent: Table[string, seq[string]], changes: Table[string, seq[string]]])
        return COMMIT(
            commitMessage: old.commitMessage,
            authorName: "",
            authorEmail: "",
            timestamp: "",
            commitContent: old.commitContent,
            changes: old.changes,
            parents: @[])
    raw.fromJson(COMMIT)

proc open_repo*(): string =
    result = find_repo_dir()
    if result.len == 0:
        echo "not a Forrest repository"
        quit(QuitFailure)

proc resolve_ref_or_oid*(name, repoDir: string): tuple[oid: string, error: string] =
    ## Resolves `HEAD`, a branch name, a tag name, a full OID, or an 8+ char OID prefix.
    ## Empty `name` means `HEAD`.
    let wanted = name.strip()
    if wanted.len == 0 or wanted == "HEAD":
        let oid = current_commit_oid(repoDir)
        if oid.len == 0:
            return ("", "no commits")
        return (oid, "")
    let branches = return_branches_as_table(repoDir)
    if branches.hasKey(wanted):
        if branches[wanted].len == 0:
            return ("", "no commits")
        return (branches[wanted], "")
    let tags = return_tags_as_table(repoDir)
    if tags.hasKey(wanted):
        if tags[wanted].oid.len == 0:
            return ("", "no commits")
        return (tags[wanted].oid, "")
    if is_oid_hex(wanted):
        return (wanted, "")
    if is_hex_prefix(wanted):
        let matches = find_commits_by_prefix(wanted, repoDir)
        if matches.len == 1:
            return (matches[0], "")
        if matches.len > 1:
            return ("", "ambiguous oid prefix: " & wanted)
    ("", "ref not found: " & wanted)

proc resolve_commit_ref*(name, repoDir: string): tuple[oid: string, error: string] =
    resolve_ref_or_oid(name, repoDir)

proc load_commit*(oid, repoDir: string): tuple[commit: COMMIT, error: string] =
    try:
        (get_commit(oid, repoDir), "")
    except CatchableError:
        (COMMIT(), "commit not found: " & oid)

proc load_ref*(name, repoDir: string): tuple[oid: string, commit: COMMIT, error: string] =
    let resolved = resolve_ref_or_oid(name, repoDir)
    if resolved.error.len > 0:
        return ("", COMMIT(), resolved.error)
    let loaded = load_commit(resolved.oid, repoDir)
    if loaded.error.len > 0:
        return (resolved.oid, COMMIT(), loaded.error)
    (resolved.oid, loaded.commit, "")

proc ancestors*(repo, oid: string): seq[string] =
    result = @[]
    var pending = @[oid]
    while pending.len > 0:
        let current = pending.pop()
        if current.len == 0 or current in result:
            continue
        result.add(current)
        for parent in get_commit(current, repo).parents:
            pending.add(parent)

proc is_ancestor*(repo, older, newer: string): bool =
    if older.len == 0:
        return true
    if newer.len == 0:
        return false
    older in ancestors(repo, newer)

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
    if is_oid_hex(oid):
        clear_merge_state(repo)
    oid

proc checkout_commit*(oid: string, repoDir: string = "") =
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: open_repo()
    let loaded = load_ref(oid, repo)
    if loaded.error.len > 0:
        echo loaded.error
        quit(QuitFailure)
    read_tree_commit(repo, loaded.commit.commitContent)
