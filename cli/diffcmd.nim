import std/[algorithm, strutils, tables]

import commitbase, data, treediff
import ../lib/[diffengine, filehasher, headcache, repopath, serializeinteractions, statcache, treestore]
import ../TYPEDEFS/[commitObj, indexObj]

proc path_selected(path: string, keys: seq[string]): bool =
    filter_matches(keys, path)

proc sorted_union(left, right: Table[string, string]): seq[string] =
    for path in left.keys:
        result.add(path)
    for path in right.keys:
        if path notin left:
            result.add(path)
    result.sort()

type
    FileSide = object
        present: bool
        oid: string
        mode: string
        data: string
        missing: bool

    CommitFileDiff* = object
        path*: string
        status*: string
        oldOid*: string
        newOid*: string
        oldMode*: string
        newMode*: string
        additions*: int
        deletions*: int
        binary*: bool
        patch*: string

proc absent_side(): FileSide =
    FileSide(present: false)

proc side_from_oid(repo, oid: string, present: bool, mode: string = modeRegular): FileSide =
    if not present:
        return absent_side()
    result.present = true
    result.oid = oid
    result.mode = normalize_mode(mode)
    try:
        result.data = get_object(oid, repo)
    except CatchableError:
        result.missing = true

proc side_from_worktree(repo, path: string): FileSide =
    let root = worktree_root(repo)
    if not worktree_entry_exists(root, path):
        return absent_side()
    let native = worktree_file(root, path)
    try:
        let entry = read_worktree_entry_bytes(native)
        result.data = entry.data
        result.mode = entry.mode
        result.present = true
    except CatchableError:
        return absent_side()

proc emit_pair(path: string, oldSide, newSide: FileSide): tuple[body: string, row: StatRow, changed: bool] =
    if oldSide.missing or newSide.missing:
        result.changed = true
        result.row.path = path
        result.body = "diff --forrest a/" & path & " b/" & path & "\n"
        if oldSide.missing:
            result.body.add("missing object " & oldSide.oid & "\n")
        if newSide.missing:
            result.body.add("missing object " & newSide.oid & "\n")
        return
    compare_file(path, oldSide.data, newSide.data, oldSide.present, newSide.present,
        oldSide.mode, newSide.mode)

proc finish(parts: seq[string], rows: seq[StatRow]): tuple[body, stat: string] =
    (parts.join(""), render_stat(rows))

proc render_tree_diffs(repo: string, diffs: seq[TreeDiffEntry]): seq[CommitFileDiff] =
    result = @[]
    for d in diffs:
        let compared = emit_pair(d.path,
            side_from_oid(repo, d.oldOid, d.oldPresent, d.oldMode),
            side_from_oid(repo, d.newOid, d.newPresent, d.newMode))
        if compared.changed:
            let st =
                if not d.oldPresent: "added"
                elif not d.newPresent: "deleted"
                else: "modified"
            result.add(CommitFileDiff(
                path: d.path,
                status: st,
                oldOid: d.oldOid,
                newOid: d.newOid,
                oldMode: d.oldMode,
                newMode: d.newMode,
                additions: compared.row.additions,
                deletions: compared.row.deletions,
                binary: compared.row.binary,
                patch: compared.body))

proc diff_commit_pair_files*(repo: string, oldCommit, newCommit: COMMIT,
        keys: seq[string] = @[]): seq[CommitFileDiff] =
    ## Per-file diffs between two commits using O(1) subtree-skipping Merkle diff.
    render_tree_diffs(repo, diff_commits(repo, oldCommit, newCommit, keys))

proc diff_snapshot_files*(repo: string, oldSnap, newSnap: Table[string, seq[string]],
        keys: seq[string] = @[],
        oldModes: Table[string, string] = initTable[string, string](),
        newModes: Table[string, string] = initTable[string, string]()): seq[CommitFileDiff] =
    ## Per-file diffs between two v1 snapshots (pure read, zero worktree access).
    let oldTips = snapshot_tips(oldSnap)
    let newTips = snapshot_tips(newSnap)
    for path in sorted_union(oldTips, newTips):
        if not path_selected(path, keys):
            continue
        let oldPresent = oldTips.hasKey(path)
        let newPresent = newTips.hasKey(path)
        let oldOid = if oldPresent: oldTips[path] else: ""
        let newOid = if newPresent: newTips[path] else: ""
        let oldMode = if oldPresent: mode_of(oldModes, path) else: ""
        let newMode = if newPresent: mode_of(newModes, path) else: ""
        if oldPresent and newPresent and oldOid == newOid and oldMode == newMode:
            continue
        let compared = emit_pair(path,
            side_from_oid(repo, oldOid, oldPresent, oldMode),
            side_from_oid(repo, newOid, newPresent, newMode))
        if compared.changed:
            let st =
                if not oldPresent: "added"
                elif not newPresent: "deleted"
                else: "modified"
            result.add(CommitFileDiff(
                path: path,
                status: st,
                oldOid: oldOid,
                newOid: newOid,
                oldMode: oldMode,
                newMode: newMode,
                additions: compared.row.additions,
                deletions: compared.row.deletions,
                binary: compared.row.binary,
                patch: compared.body))

proc diff_commit_files*(repo: string, commit: COMMIT,
        keys: seq[string] = @[]): tuple[files: seq[CommitFileDiff], error: string] =
    ## Per-file diffs of `commit` against its first parent (pure read, zero worktree access).
    var parentCommit = COMMIT()
    if commit.parents.len > 0 and commit.parents[0].len > 0:
        let parent = load_commit(commit.parents[0], repo)
        if parent.error.len > 0:
            return (@[], "missing commit " & commit.parents[0])
        parentCommit = parent.commit
    result.files = diff_commit_pair_files(repo, parentCommit, commit, keys)

proc files_to_rendered(files: seq[CommitFileDiff]): tuple[body, stat: string] =
    var parts = newSeqOfCap[string](files.len)
    var rows = newSeqOfCap[StatRow](files.len)
    for f in files:
        parts.add(f.patch)
        rows.add(StatRow(path: f.path, additions: f.additions, deletions: f.deletions, binary: f.binary))
    finish(parts, rows)

proc render_commit*(repo: string, commit: COMMIT, keys: seq[string]): tuple[body, stat: string] =
    ## Unified diff and diffstat of `commit` against its first parent.
    let diffed = diff_commit_files(repo, commit, keys)
    if diffed.error.len > 0:
        return (diffed.error & "\n", "")
    files_to_rendered(diffed.files)

proc head_state(repo: string, keys: seq[string] = @[]): tuple[tips, modes: Table[string, string]] =
    result.tips = initTable[string, string]()
    result.modes = initTable[string, string]()
    let oid = current_commit_oid(repo)
    if oid.len == 0:
        return
    let loaded = load_commit(oid, repo)
    if loaded.error.len > 0:
        echo loaded.error
        quit(QuitFailure)
    if is_unscoped_filters(keys) and loaded.commit.treeOid.len > 0:
        return headtree_to_tips_and_modes(load_or_build_headtree(repo, loaded.commit.treeOid))
    commit_tips_and_modes(repo, loaded.commit, keys)

proc staged_state(repo: string, head: tuple[tips, modes: Table[string, string]],
        keys: seq[string]): tuple[tips, modes: Table[string, string]] =
    result.tips = initTable[string, string]()
    result.modes = initTable[string, string]()
    for path, oid in head.tips.pairs:
        result.tips[path] = oid
    for path, mode in head.modes.pairs:
        if is_symlink_mode(mode):
            result.modes[path] = modeSymlink
    for path, entry in return_index_as_table(repo).pairs:
        if not path_selected(path, keys):
            continue
        if entry.action == actionDelete:
            if result.tips.hasKey(path):
                result.tips.del(path)
            if result.modes.hasKey(path):
                result.modes.del(path)
        else:
            result.tips[path] = entry.oid
            let m = normalize_mode(entry.mode)
            if is_symlink_mode(m):
                result.modes[path] = modeSymlink
            elif result.modes.hasKey(path):
                result.modes.del(path)

proc render_staged(repo: string, keys: seq[string]): tuple[body, stat: string] =
    let index = return_index_as_table(repo)
    var paths: seq[string] = @[]
    for path in index.keys:
        if path_selected(path, keys):
            paths.add(path)
    paths.sort()
    if paths.len == 0:
        return ("", "")
    let head = head_state(repo, paths)
    var parts: seq[string] = @[]
    var rows: seq[StatRow] = @[]
    for path in paths:
        let entry = index[path]
        let oldPresent = head.tips.hasKey(path)
        let oldOid = if oldPresent: head.tips[path] else: ""
        let oldMode = if oldPresent: mode_of(head.modes, path) else: ""
        var compared: tuple[body: string, row: StatRow, changed: bool]
        if entry.action == actionDelete:
            if not oldPresent:
                continue
            compared = emit_pair(path, side_from_oid(repo, oldOid, true, oldMode), absent_side())
        else:
            let newMode = normalize_mode(entry.mode)
            if oldPresent and oldOid == entry.oid and oldMode == newMode:
                continue
            compared = emit_pair(path,
                side_from_oid(repo, oldOid, oldPresent, oldMode),
                side_from_oid(repo, entry.oid, true, newMode))
        if compared.changed:
            parts.add(compared.body)
            rows.add(compared.row)
    finish(parts, rows)

proc render_worktree_against(repo: string, tips, modes: Table[string, string],
        extraPaths: seq[string], keys: seq[string]): tuple[body, stat: string] =
    let root = worktree_root(repo)
    var paths = newSeqOfCap[string](tips.len + extraPaths.len)
    for path in tips.keys:
        if path_selected(path, keys):
            paths.add(path)
    for path in extraPaths:
        if path notin tips and path_selected(path, keys):
            paths.add(path)
    paths.sort()
    let useCache = keys.len == 0 or paths.len > 8
    var cache = if useCache: load_statcache(repo) else: init_statcache()
    var dirCache = initTable[string, bool]()
    var parts: seq[string] = @[]
    var rows: seq[StatRow] = @[]
    for path in paths:
        let oldPresent = tips.hasKey(path)
        let oldOid = if oldPresent: tips[path] else: ""
        let oldMode = if oldPresent: mode_of(modes, path) else: ""
        var work = absent_side()
        if not cached_has_symlink_ancestor(root, path, dirCache):
            let native = worktree_file(root, path)
            let st = lstat_entry(native)
            if st.ok and not st.isDir:
                if useCache:
                    let hit = stat_matches(cache, path, st)
                    if hit.hit:
                        if oldPresent and hit.oid == oldOid and hit.mode == oldMode:
                            continue
                        work = side_from_worktree(repo, path)
                    else:
                        work = side_from_worktree(repo, path)
                        if work.present and not work.missing:
                            let workOid = hash_contents_for_OID(work.data)
                            record_stat_from(cache, path, st, workOid, work.mode)
                            if oldPresent and work.mode == oldMode and workOid == oldOid:
                                continue
                else:
                    work = side_from_worktree(repo, path)
                    if work.present and not work.missing:
                        let workOid = hash_contents_for_OID(work.data)
                        if oldPresent and work.mode == oldMode and workOid == oldOid:
                            continue
        let compared = emit_pair(path, side_from_oid(repo, oldOid, oldPresent, oldMode), work)
        if compared.changed:
            parts.add(compared.body)
            rows.add(compared.row)
    if useCache and cache.dirty:
        save_statcache(repo, cache)
    finish(parts, rows)

proc render_worktree(repo: string, keys: seq[string]): tuple[body, stat: string] =
    let staged = staged_state(repo, head_state(repo, keys), keys)
    render_worktree_against(repo, staged.tips, staged.modes, @[], keys)

proc render_commit_worktree(repo: string, commit: COMMIT, keys: seq[string]): tuple[body, stat: string] =
    let state =
        if is_unscoped_filters(keys) and commit.treeOid.len > 0:
            let cached = try_load_headtree(repo, commit.treeOid)
            if cached.hit: headtree_to_tips_and_modes(cached.tree)
            else: commit_tips_and_modes(repo, commit, keys)
        else:
            commit_tips_and_modes(repo, commit, keys)
    var extras: seq[string] = @[]
    for path, entry in return_index_as_table(repo).pairs:
        if entry.action == actionAdd and path notin state.tips and path_selected(path, keys):
            extras.add(path)
    render_worktree_against(repo, state.tips, state.modes, extras, keys)

proc must_ref(name, repo: string): tuple[oid: string, commit: COMMIT] =
    let loaded = load_ref(name, repo)
    if loaded.error.len > 0:
        echo loaded.error
        quit(QuitFailure)
    (loaded.oid, loaded.commit)

proc run_diff*(paths: seq[string], staged: bool, fromRef, toRef: string) =
    if staged and (fromRef.len > 0 or toRef.len > 0):
        echo "--staged cannot be combined with --from or --to"
        quit(QuitFailure)
    let repo = open_repo()
    let selected = user_path_keys(paths, worktree_root(repo))
    if selected.error.len > 0:
        echo selected.error
        quit(QuitFailure)
    var rendered: tuple[body, stat: string]
    if fromRef.len > 0 and toRef.len == 0:
        let base = must_ref(fromRef, repo)
        rendered = render_commit_worktree(repo, base.commit, selected.keys)
    elif fromRef.len > 0 or toRef.len > 0:
        let left = must_ref(if fromRef.len > 0: fromRef else: "HEAD", repo)
        let right = must_ref(if toRef.len > 0: toRef else: "HEAD", repo)
        rendered = files_to_rendered(diff_commit_pair_files(repo, left.commit, right.commit, selected.keys))
    elif staged:
        rendered = render_staged(repo, selected.keys)
    else:
        rendered = render_worktree(repo, selected.keys)
    if rendered.body.len > 0:
        stdout.write(rendered.body)
