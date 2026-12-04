import std/[algorithm, os, strutils, tables]

import commitbase, data
import ../lib/[diffengine, filehasher, repopath, serializeinteractions]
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
        data: string
        missing: bool

proc absent_side(): FileSide =
    FileSide(present: false)

proc side_from_oid(repo, oid: string, present: bool): FileSide =
    if not present:
        return absent_side()
    result.present = true
    result.oid = oid
    try:
        result.data = get_object(oid, repo)
    except CatchableError:
        result.missing = true

proc side_from_worktree(repo, path: string): FileSide =
    let native = worktree_file(worktree_root(repo), path)
    if native.len == 0 or not fileExists(native):
        return absent_side()
    try:
        result.data = readFile(native)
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
    compare_file(path, oldSide.data, newSide.data, oldSide.present, newSide.present)

proc finish(parts: seq[string], rows: seq[StatRow]): tuple[body, stat: string] =
    (parts.join(""), render_stat(rows))

proc diff_tips(repo: string, oldTips, newTips: Table[string, string], keys: seq[string]): tuple[body, stat: string] =
    var parts: seq[string] = @[]
    var rows: seq[StatRow] = @[]
    for path in sorted_union(oldTips, newTips):
        if not path_selected(path, keys):
            continue
        let oldPresent = oldTips.hasKey(path)
        let newPresent = newTips.hasKey(path)
        let oldOid = if oldPresent: oldTips[path] else: ""
        let newOid = if newPresent: newTips[path] else: ""
        if oldPresent and newPresent and oldOid == newOid:
            continue
        let compared = emit_pair(path,
            side_from_oid(repo, oldOid, oldPresent),
            side_from_oid(repo, newOid, newPresent))
        if compared.changed:
            parts.add(compared.body)
            rows.add(compared.row)
    finish(parts, rows)

proc head_tips(repo: string): Table[string, string] =
    result = initTable[string, string]()
    let oid = current_commit_oid(repo)
    if oid.len == 0:
        return
    let loaded = load_commit(oid, repo)
    if loaded.error.len > 0:
        echo loaded.error
        quit(QuitFailure)
    result = snapshot_tips(loaded.commit.commitContent)

proc staged_tips(repo: string, head: Table[string, string]): Table[string, string] =
    result = initTable[string, string]()
    for path, oid in head.pairs:
        result[path] = oid
    for path, entry in return_index_as_table(repo).pairs:
        if entry.action == actionDelete:
            if result.hasKey(path):
                result.del(path)
        else:
            result[path] = entry.oid

type
    CommitFileDiff* = object
        path*: string
        status*: string
        oldOid*: string
        newOid*: string
        additions*: int
        deletions*: int
        binary*: bool
        patch*: string

proc diff_snapshot_files*(repo: string, oldSnap, newSnap: Table[string, seq[string]],
        keys: seq[string] = @[]): seq[CommitFileDiff] =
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
        if oldPresent and newPresent and oldOid == newOid:
            continue
        let compared = emit_pair(path,
            side_from_oid(repo, oldOid, oldPresent),
            side_from_oid(repo, newOid, newPresent))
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
                additions: compared.row.additions,
                deletions: compared.row.deletions,
                binary: compared.row.binary,
                patch: compared.body
            ))

proc diff_commit_files*(repo: string, commit: COMMIT, keys: seq[string] = @[]): tuple[files: seq[CommitFileDiff], error: string] =
    ## Per-file diffs of `commit` against its first parent (pure read, zero worktree access).
    var oldSnap = initTable[string, seq[string]]()
    if commit.parents.len > 0 and commit.parents[0].len > 0:
        let parent = load_commit(commit.parents[0], repo)
        if parent.error.len > 0:
            return (@[], "missing commit " & commit.parents[0])
        oldSnap = parent.commit.commitContent
    result.files = diff_snapshot_files(repo, oldSnap, commit.commitContent, keys)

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
    let head = head_tips(repo)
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
        let oldPresent = head.hasKey(path)
        let oldOid = if oldPresent: head[path] else: ""
        var compared: tuple[body: string, row: StatRow, changed: bool]
        if entry.action == actionDelete:
            if not oldPresent:
                continue
            compared = emit_pair(path, side_from_oid(repo, oldOid, true), absent_side())
        else:
            if oldPresent and oldOid == entry.oid:
                continue
            compared = emit_pair(path,
                side_from_oid(repo, oldOid, oldPresent),
                side_from_oid(repo, entry.oid, true))
        if compared.changed:
            parts.add(compared.body)
            rows.add(compared.row)
    finish(parts, rows)

proc render_worktree(repo: string, keys: seq[string]): tuple[body, stat: string] =
    let staged = staged_tips(repo, head_tips(repo))
    var paths: seq[string] = @[]
    for path in staged.keys:
        paths.add(path)
    paths.sort()
    var parts: seq[string] = @[]
    var rows: seq[StatRow] = @[]
    for path in paths:
        if not path_selected(path, keys):
            continue
        let basePresent = staged.hasKey(path)
        let baseOid = if basePresent: staged[path] else: ""
        let work = side_from_worktree(repo, path)
        if basePresent and work.present and not work.missing and
                hash_contents_for_OID(work.data) == baseOid:
            continue
        let oldSide = if basePresent: side_from_oid(repo, baseOid, true) else: absent_side()
        let compared = emit_pair(path, oldSide, work)
        if compared.changed:
            parts.add(compared.body)
            rows.add(compared.row)
    finish(parts, rows)

proc render_commit_worktree(repo: string, commit: COMMIT, keys: seq[string]): tuple[body, stat: string] =
    let tips = snapshot_tips(commit.commitContent)
    let index = return_index_as_table(repo)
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
        let work = side_from_worktree(repo, path)
        if oldPresent and work.present and hash_contents_for_OID(work.data) == oldOid:
            continue
        let compared = emit_pair(path, side_from_oid(repo, oldOid, oldPresent), work)
        if compared.changed:
            parts.add(compared.body)
            rows.add(compared.row)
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
        rendered = diff_tips(repo, snapshot_tips(left.commit.commitContent), snapshot_tips(right.commit.commitContent), selected.keys)
    elif staged:
        rendered = render_staged(repo, selected.keys)
    else:
        rendered = render_worktree(repo, selected.keys)
    if rendered.body.len > 0:
        stdout.write(rendered.body)
