import std/[algorithm, os, strutils, tables]

import data, base, hooks, stage, reflog
import ../lib/[headcache, repopath, serializeinteractions, statcache, treestore]
import ../TYPEDEFS/[commitObj, indexObj]

proc read_tree_commit(repo: string, commit: COMMIT) =
    let leaves =
        if commit.treeOid.len > 0:
            let cached = try_load_headtree(repo, commit.treeOid)
            if cached.hit: headtree_to_leaves(cached.tree)
            else: walk_commit_entries(repo, commit)
        else:
            walk_commit_entries(repo, commit)
    var keys = newSeqOfCap[string](leaves.len)
    var modes = initTable[string, string]()
    for leaf in leaves:
        keys.add(leaf.path)
        if is_symlink_mode(leaf.mode):
            modes[leaf.path] = modeSymlink
    let root = worktree_root(repo)
    let checkErr = base.validate_tree_materialization(root, keys, modes)
    if checkErr.len > 0:
        echo checkErr
        quit(QuitFailure)
    base.empty_current_directory(repo)
    var cache = init_statcache()
    for leaf in leaves:
        let err = base.write_worktree_entry(repo, leaf.path, data.get_object(leaf.oid, repo), leaf.mode)
        if err.len > 0:
            echo err
            quit(QuitFailure)
        record_stat(cache, leaf.path, worktree_file(root, leaf.path), leaf.oid, leaf.mode)
    save_statcache(repo, cache)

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
    ## Loads a commit via `data.load_commit_obj`.
    data.load_commit_obj(oid, repoDir)

proc open_repo*(): string =
    result = find_repo_dir()
    if result.len == 0:
        echo "not a Forrest repository"
        quit(QuitFailure)

proc resolve_base_ref(wanted, repoDir: string): tuple[oid: string, error: string] =
    if wanted.len == 0 or wanted == "HEAD":
        let oid = current_commit_oid(repoDir)
        if oid.len == 0:
            return ("", "no commits")
        return (oid, "")
    if wanted.startsWith("HEAD@{") and wanted.endsWith("}"):
        return resolve_reflog_index(wanted, repoDir)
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
    if '/' in wanted:
        let remoteRefs = return_remote_refs_as_table(repoDir)
        for rName, rBranches in remoteRefs.pairs:
            let prefix = rName & "/"
            if wanted.startsWith(prefix):
                let bName = wanted[prefix.len .. ^1]
                if rBranches.hasKey(bName):
                    if rBranches[bName].len == 0:
                        return ("", "no commits")
                    return (rBranches[bName], "")
    if is_oid_hex(wanted):
        return (wanted, "")
    if is_hex_prefix(wanted):
        let matches = find_commits_by_prefix(wanted, repoDir)
        if matches.len == 1:
            return (matches[0], "")
        if matches.len > 1:
            return ("", "ambiguous oid prefix: " & wanted)
    ("", "ref not found: " & wanted)

proc walk_first_parent(startOid: string, steps: int, repoDir: string): tuple[oid: string, error: string] =
    var cur = startOid
    for i in 0 ..< steps:
        discard i
        try:
            let c = get_commit(cur, repoDir)
            if c.parents.len == 0 or c.parents[0].len == 0:
                return ("", "parent not found for: " & cur)
            cur = c.parents[0]
        except CatchableError:
            return ("", "commit not found: " & cur)
    (cur, "")

proc resolve_ref_or_oid*(name, repoDir: string): tuple[oid: string, error: string] =
    ## Resolves `HEAD`, `HEAD@{n}`, branch/tag names, full OIDs, 8+ char OID prefixes,
    ## and optional `~N` / `^` first-parent suffixes. Empty `name` means `HEAD`.
    let wanted = name.strip()
    if wanted.len == 0:
        return resolve_base_ref("", repoDir)
    if '~' in wanted:
        let idx = wanted.find('~')
        let baseName = wanted[0 ..< idx]
        let suffix = wanted[idx + 1 .. ^1]
        var steps = 1
        if suffix.len > 0:
            try:
                steps = parseInt(suffix)
            except ValueError:
                return ("", "ref not found: " & wanted)
        if steps < 0:
            return ("", "ref not found: " & wanted)
        let baseRes = resolve_base_ref(baseName, repoDir)
        if baseRes.error.len > 0:
            return baseRes
        return walk_first_parent(baseRes.oid, steps, repoDir)
    if wanted.endsWith("^"):
        var count = 0
        var endIdx = wanted.len - 1
        while endIdx >= 0 and wanted[endIdx] == '^':
            inc count
            dec endIdx
        let baseName = if endIdx >= 0: wanted[0 .. endIdx] else: ""
        let baseRes = resolve_base_ref(baseName, repoDir)
        if baseRes.error.len > 0:
            return baseRes
        return walk_first_parent(baseRes.oid, count, repoDir)
    resolve_base_ref(wanted, repoDir)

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

proc snapshot_tips*(snapshot: Table[string, seq[string]]): Table[string, string] =
    result = initTable[string, string]()
    for path, history in snapshot.pairs:
        if history.len > 0:
            result[path] = history[^1]

proc commit_subject*(message: string): string =
    let trimmed = message.strip()
    if trimmed.len == 0:
        return ""
    trimmed.splitLines()[0].strip()

proc commit*(message: string = "", amend: bool = false, repoDir: string = ""): string =
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    if repo.len == 0 or not dirExists(repo):
        return "not a Forrest repository"
    if unresolved_conflicts(repo):
        return "resolve merge conflicts and add them before committing"
    let headOid = current_commit_oid(repo)
    let refLabel = current_ref_label(repo)
    if amend:
        if headOid.len == 0:
            return "nothing to amend"
        let prev = get_commit(headOid, repo)
        var finalMsg = if message.len > 0: message else: prev.commitMessage
        let hookErr = prepare_commit_message(repo, finalMsg)
        if hookErr.len > 0:
            return hookErr
        var diffBase = initTable[string, seq[string]]()
        var diffBaseModes = initTable[string, string]()
        var diffBaseTree = ""
        if prev.parents.len > 0 and prev.parents[0].len > 0:
            let pCommit = get_commit(prev.parents[0], repo)
            diffBaseTree = pCommit.treeOid
            if diffBaseTree.len == 0:
                diffBase = pCommit.commitContent
                diffBaseModes = pCommit.modes
        let oid = stage.commit_staged(
            finalMsg,
            prev.parents,
            if prev.treeOid.len > 0: initTable[string, seq[string]]() else: prev.commitContent,
            repo,
            allowEmpty = true,
            useDiffBase = true,
            diffBaseSnapshot = diffBase,
            baseModes = prev.modes,
            diffBaseModes = diffBaseModes,
            baseTreeOid = prev.treeOid,
            diffBaseTreeOid = diffBaseTree)
        if is_oid_hex(oid):
            clear_merge_state(repo)
            record_reflog(headOid, oid, refLabel, "commit (amend): " & commit_subject(finalMsg), repo)
        return oid
    if message.len == 0:
        return "commit requires --message"
    let merging = read_merge_head(repo).len > 0
    if return_index_as_table(repo).len == 0 and not merging:
        return "nothing to commit"
    var finalMsg = message
    let hookErr = prepare_commit_message(repo, finalMsg)
    if hookErr.len > 0:
        return hookErr
    var baseSnapshot = initTable[string, seq[string]]()
    var baseModes = initTable[string, string]()
    var baseTree = ""
    if headOid.len > 0:
        let headCommit = get_commit(headOid, repo)
        baseTree = headCommit.treeOid
        if baseTree.len == 0:
            baseSnapshot = headCommit.commitContent
            baseModes = headCommit.modes
    let oid = stage.commit_staged(finalMsg, parents_for_next_commit(repo), baseSnapshot, repo,
        baseModes = baseModes, baseTreeOid = baseTree)
    if is_oid_hex(oid):
        clear_merge_state(repo)
        let actionPrefix = if merging: "commit (merge): " else: "commit: "
        record_reflog(headOid, oid, refLabel, actionPrefix & commit_subject(finalMsg), repo)
    oid

proc checkout_commit*(oid: string, repoDir: string = "") =
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: open_repo()
    let loaded = load_ref(oid, repo)
    if loaded.error.len > 0:
        echo loaded.error
        quit(QuitFailure)
    read_tree_commit(repo, loaded.commit)
