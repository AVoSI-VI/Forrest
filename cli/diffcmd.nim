import std/[algorithm, strutils, tables]

import commitbase, data
import ../lib/[diffengine, filehasher, repopath, serializeinteractions, statcache]
import ../TYPEDEFS/[commitObj, indexObj]

proc path_selected(path: string, keys: seq[string]): bool =
    if keys.len == 0:
        return true
    for key in keys:
        if path_is_under(key, path):
            return true
    false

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

proc diff_tips(repo: string, oldTips, newTips: Table[string, string], keys: seq[string],
        oldModes: Table[string, string] = initTable[string, string](),
        newModes: Table[string, string] = initTable[string, string]()): tuple[body, stat: string] =
    var parts: seq[string] = @[]
    var rows: seq[StatRow] = @[]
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
            parts.add(compared.body)
            rows.add(compared.row)
    finish(parts, rows)

proc head_state(repo: string): tuple[tips, modes: Table[string, string]] =
    result.tips = initTable[string, string]()
    result.modes = initTable[string, string]()
    let oid = current_commit_oid(repo)
    if oid.len == 0:
        return
    let loaded = load_commit(oid, repo)
    if loaded.error.len > 0:
        echo loaded.error
        quit(QuitFailure)
    result.tips = snapshot_tips(loaded.commit.commitContent)
    result.modes = loaded.commit.modes

proc staged_state(repo: string, head: tuple[tips, modes: Table[string, string]]): tuple[tips, modes: Table[string, string]] =
    result.tips = initTable[string, string]()
    result.modes = initTable[string, string]()
    for path, oid in head.tips.pairs:
        result.tips[path] = oid
    for path, mode in head.modes.pairs:
        if is_symlink_mode(mode):
            result.modes[path] = modeSymlink
    for path, entry in return_index_as_table(repo).pairs:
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

type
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

proc diff_snapshot_files*(repo: string, oldSnap, newSnap: Table[string, seq[string]],
        keys: seq[string] = @[],
        oldModes: Table[string, string] = initTable[string, string](),
        newModes: Table[string, string] = initTable[string, string]()): seq[CommitFileDiff] =
    ## Per-file diffs between two snapshots (pure read, zero worktree access).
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
                patch: compared.body
            ))

proc diff_commit_files*(repo: string, commit: COMMIT, keys: seq[string] = @[]): tuple[files: seq[CommitFileDiff], error: string] =
    ## Per-file diffs of `commit` against its first parent (pure read, zero worktree access).
    var oldSnap = initTable[string, seq[string]]()
    var oldModes = initTable[string, string]()
    if commit.parents.len > 0 and commit.parents[0].len > 0:
        let parent = load_commit(commit.parents[0], repo)
        if parent.error.len > 0:
            return (@[], "missing commit " & commit.parents[0])
        oldSnap = parent.commit.commitContent
        oldModes = parent.commit.modes
    result.files = diff_snapshot_files(repo, oldSnap, commit.commitContent, keys, oldModes, commit.modes)

proc render_commit*(repo: string, commit: COMMIT, keys: seq[string]): tuple[body, stat: string] =
    ## Unified diff and diffstat of `commit` against its first parent.
    let diffed = diff_commit_files(repo, commit, keys)
    if diffed.error.len > 0:
        return (diffed.error & "\n", "")
    var parts: seq[string] = @[]
    var rows: seq[StatRow] = @[]
    for f in diffed.files:
        parts.add(f.patch)
        rows.add(StatRow(path: f.path, additions: f.additions, deletions: f.deletions, binary: f.binary))
    finish(parts, rows)

proc render_staged(repo: string, keys: seq[string]): tuple[body, stat: string] =
    let head = head_state(repo)
    let index = return_index_as_table(repo)
    var paths: seq[string] = @[]
    for path in index.keys:
        paths.add(path)
    paths.sort()
    var parts: seq[string] = @[]
    var rows: seq[StatRow] = @[]
    for path in paths:
        if not path_selected(path, keys):
            continue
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

proc render_worktree(repo: string, keys: seq[string]): tuple[body, stat: string] =
    let staged = staged_state(repo, head_state(repo))
    let root = worktree_root(repo)
    var cache = load_statcache(repo)
    var dirCache = initTable[string, bool]()
    var paths: seq[string] = @[]
    for path in staged.tips.keys:
        paths.add(path)
    paths.sort()
    var parts: seq[string] = @[]
    var rows: seq[StatRow] = @[]
    for path in paths:
        if not path_selected(path, keys):
            continue
        let basePresent = staged.tips.hasKey(path)
        let baseOid = if basePresent: staged.tips[path] else: ""
        let baseMode = if basePresent: mode_of(staged.modes, path) else: ""
        var work = absent_side()
        if not cached_has_symlink_ancestor(root, path, dirCache):
            let native = worktree_file(root, path)
            let st = lstat_entry(native)
            if st.ok and not st.isDir:
                let hit = stat_matches(cache, path, st)
                if hit.hit:
                    if basePresent and hit.oid == baseOid and hit.mode == baseMode:
                        continue
                    work = side_from_worktree(repo, path)
                else:
                    work = side_from_worktree(repo, path)
                    if work.present and not work.missing:
                        let workOid = hash_contents_for_OID(work.data)
                        record_stat_from(cache, path, st, workOid, work.mode)
                        if basePresent and work.mode == baseMode and workOid == baseOid:
                            continue
        let oldSide = if basePresent: side_from_oid(repo, baseOid, true, baseMode) else: absent_side()
        let compared = emit_pair(path, oldSide, work)
        if compared.changed:
            parts.add(compared.body)
            rows.add(compared.row)
    if cache.dirty:
        save_statcache(repo, cache)
    finish(parts, rows)

proc render_commit_worktree(repo: string, commit: COMMIT, keys: seq[string]): tuple[body, stat: string] =
    let tips = snapshot_tips(commit.commitContent)
    let index = return_index_as_table(repo)
    let root = worktree_root(repo)
    var cache = load_statcache(repo)
    var dirCache = initTable[string, bool]()
    var paths: seq[string] = @[]
    for path in tips.keys:
        paths.add(path)
    for path, entry in index.pairs:
        if entry.action == actionAdd and path notin tips:
            paths.add(path)
    paths.sort()
    var parts: seq[string] = @[]
    var rows: seq[StatRow] = @[]
    for path in paths:
        if not path_selected(path, keys):
            continue
        let oldPresent = tips.hasKey(path)
        let oldOid = if oldPresent: tips[path] else: ""
        let oldMode = if oldPresent: commit_mode_of(commit, path) else: ""
        var work = absent_side()
        if not cached_has_symlink_ancestor(root, path, dirCache):
            let native = worktree_file(root, path)
            let st = lstat_entry(native)
            if st.ok and not st.isDir:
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
        let compared = emit_pair(path, side_from_oid(repo, oldOid, oldPresent, oldMode), work)
        if compared.changed:
            parts.add(compared.body)
            rows.add(compared.row)
    if cache.dirty:
        save_statcache(repo, cache)
    finish(parts, rows)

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
        rendered = diff_tips(repo, snapshot_tips(left.commit.commitContent),
            snapshot_tips(right.commit.commitContent), selected.keys,
            left.commit.modes, right.commit.modes)
    elif staged:
        rendered = render_staged(repo, selected.keys)
    else:
        rendered = render_worktree(repo, selected.keys)
    if rendered.body.len > 0:
        stdout.write(rendered.body)
