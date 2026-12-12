import std/[os, sets, strutils, tables]

import jsony

import branch, commitbase, hooks, merge, reflog, stage
import ../lib/[repopath, serializeinteractions, treestore]
import ../TYPEDEFS/[commitObj, indexObj]

type
    RebaseState = object
        ontoOid: string
        upstreamOid: string
        origOid: string
        branch: string
        ontoLabel: string
        todo: seq[string]
        current: string

proc fail(message: string) =
    echo message
    quit(QuitFailure)

proc fs(repo, key: string): string =
    worktree_file(worktree_root(repo), key)

proc state_path(repo: string): string =
    resolve_repo_dir(repo) / "REBASE_STATE.json"

proc read_state(repo: string): tuple[present: bool, state: RebaseState, error: string] =
    let path = state_path(repo)
    if not fileExists(path):
        return
    let raw = readFile(path).strip()
    if raw.len == 0:
        return (false, RebaseState(), "rebase state is unreadable")
    try:
        (true, raw.fromJson(RebaseState), "")
    except CatchableError:
        (false, RebaseState(), "rebase state is unreadable")

proc write_state(repo: string, state: RebaseState) =
    writeFile(state_path(repo), state.toJson() & "\n")

proc clear_state(repo: string) =
    let path = state_path(repo)
    if fileExists(path):
        removeFile(path)

proc short_oid(oid: string): string =
    if oid.len >= 8: oid[0 .. 7] else: oid

proc pick_label(oid, message: string): string =
    let sub = commit_subject(message)
    if sub.len > 0: short_oid(oid) & " " & sub else: short_oid(oid)

proc parent_oid(commit: COMMIT): string =
    if commit.parents.len > 0 and commit.parents[0].len > 0:
        return commit.parents[0]
    ""

proc unresolved(repo: string): bool =
    let index = return_index_as_table(repo)
    for path in read_merge_conflicts(repo):
        if path notin index:
            return true
    false

proc replay_list(repo, headOid, upstreamOid: string): seq[string] =
    ## Oldest-first first-parent commits reachable from HEAD but not from upstream.
    var stop = initHashSet[string]()
    if upstreamOid.len > 0:
        for oid in ancestors(repo, upstreamOid):
            stop.incl(oid)
    var newest: seq[string] = @[]
    var cur = headOid
    var guard = 0
    while cur.len > 0 and cur notin stop and guard < 100000:
        newest.add(cur)
        let loaded = load_commit(cur, repo)
        if loaded.error.len > 0:
            break
        cur = parent_oid(loaded.commit)
        inc guard
    for i in countdown(newest.high, 0):
        result.add(newest[i])

proc no_updates(res: ThreeWayResult): bool =
    res.adds.len == 0 and res.deletes.len == 0 and res.conflicts.len == 0

proc apply_pick(repo, headOid, commitOid, label: string): tuple[conflicts: seq[string], empty: bool, error: string] =
    let loaded = load_commit(commitOid, repo)
    if loaded.error.len > 0:
        return (@[], false, loaded.error)
    let merged = compute_three_way_merge(repo, parent_oid(loaded.commit), headOid, commitOid)
    if merged.error.len > 0:
        return (@[], false, merged.error)
    if no_updates(merged.updates):
        return (@[], true, "")
    var index = return_index_as_table(repo)
    result.conflicts = apply_three_way(repo, merged.updates, label, index)
    serialize_and_write_index(index, repo)
    if result.conflicts.len > 0:
        write_merge_conflicts(result.conflicts, repo)

proc finish_pick(repo, message, authorName, authorEmail: string): tuple[oid, error: string] =
    var msg = message
    let hookErr = prepare_commit_message(repo, msg)
    if hookErr.len > 0:
        return ("", hookErr)
    let head = current_commit_oid(repo)
    let parents = if head.len > 0: @[head] else: @[]
    var baseSnap = initTable[string, seq[string]]()
    var baseModes = initTable[string, string]()
    var baseTree = ""
    if head.len > 0:
        let hc = get_commit(head, repo)
        baseTree = hc.treeOid
        if baseTree.len == 0:
            baseSnap = hc.commitContent
            baseModes = hc.modes
    let oid = stage.commit_staged(msg, parents, baseSnap, repo,
        authorName = authorName, authorEmail = authorEmail,
        baseModes = baseModes, baseTreeOid = baseTree)
    if oid == "nothing to commit":
        return ("", "")
    if not is_oid_hex(oid):
        return ("", oid)
    (oid, "")

proc run_cherry_pick*(args: seq[string]) =
    ## Copies one commit onto HEAD as a new single-parent commit.
    if args.len != 1:
        fail("cherry-pick requires one commit ref or OID")
    let repo = open_repo()
    let blocked = branch.worktree_block(repo)
    if blocked.len > 0:
        fail(blocked)
    if read_state(repo).present:
        fail("rebase in progress")
    let ourOid = current_commit_oid(repo)
    let loaded = load_ref(args[0], repo)
    if loaded.error.len > 0:
        fail(loaded.error)
    if loaded.commit.parents.len > 1:
        fail("cannot cherry-pick a merge commit")
    let label = pick_label(loaded.oid, loaded.commit.commitMessage)
    let applied = apply_pick(repo, ourOid, loaded.oid, label)
    if applied.error.len > 0:
        fail(applied.error)
    if applied.empty:
        echo "nothing to cherry-pick"
        return
    if applied.conflicts.len > 0:
        echo "conflicts:"
        for path in applied.conflicts:
            echo "  " & path
        quit(QuitFailure)
    let made = finish_pick(repo, loaded.commit.commitMessage,
        loaded.commit.authorName, loaded.commit.authorEmail)
    if made.error.len > 0:
        fail(made.error)
    if made.oid.len == 0:
        echo "nothing to cherry-pick"
        return
    clear_merge_state(repo)
    record_reflog(ourOid, made.oid, current_ref_label(repo),
        "cherry-pick: " & commit_subject(loaded.commit.commitMessage), repo)
    echo made.oid

proc remove_extra_files(repo, origOid: string) =
    let origCommit = if origOid.len > 0: get_commit(origOid, repo) else: COMMIT()
    var extras: seq[string] = @[]
    for path, entry in return_index_as_table(repo).pairs:
        if entry.action == actionAdd and (not lookup_commit_entry(repo, origCommit, path).found) and path notin extras:
            extras.add(path)
    for path in read_merge_conflicts(repo):
        if (not lookup_commit_entry(repo, origCommit, path).found) and path notin extras:
            extras.add(path)
    let root = worktree_root(repo)
    for path in extras:
        let native = fs(repo, path)
        if native.len > 0 and entry_exists(native):
            remove_worktree_entry(native)
            remove_empty_parents(root, native)

proc abort_rebase(repo: string, state: RebaseState) =
    if state.origOid.len == 0:
        fail("rebase has no original commit")
    let head = current_commit_oid(repo)
    let label = current_ref_label(repo)
    remove_extra_files(repo, state.origOid)
    branch.switch_to_commit(state.origOid, head, repo, forceRewriteDirty = true)
    update_head_oid(state.origOid, repo)
    serialize_and_write_index(initTable[string, IndexEntry](), repo)
    clear_merge_state(repo)
    clear_state(repo)
    record_reflog(head, state.origOid, label, "rebase: abort", repo)
    echo "rebase aborted"

proc move_to(repo, oid, action: string) =
    let head = current_commit_oid(repo)
    if head == oid:
        return
    branch.switch_to_commit(oid, head, repo)
    update_head_oid(oid, repo)
    serialize_and_write_index(initTable[string, IndexEntry](), repo)
    clear_merge_state(repo)
    record_reflog(head, oid, current_ref_label(repo), action, repo)

proc report_conflicts(conflicts: seq[string]) =
    echo "conflicts:"
    for path in conflicts:
        echo "  " & path
    echo "rebase stopped; fix conflicts, add them, then rebase --continue"

proc replay_fixed(repo: string, state: var RebaseState) =
    let label = current_ref_label(repo)
    while state.todo.len > 0:
        let source = state.todo[0]
        let loaded = load_commit(source, repo)
        if loaded.error.len > 0:
            fail(loaded.error)
        if state.current.len == 0:
            let applied = apply_pick(repo, current_commit_oid(repo), source,
                pick_label(source, loaded.commit.commitMessage))
            if applied.error.len > 0:
                fail(applied.error)
            if applied.empty:
                echo "skipped " & short_oid(source)
                state.todo.delete(0)
                write_state(repo, state)
                continue
            state.current = source
            write_state(repo, state)
            if applied.conflicts.len > 0:
                report_conflicts(applied.conflicts)
                quit(QuitFailure)
        elif unresolved(repo):
            fail("resolve conflicts and add them before continuing")
        let prev = current_commit_oid(repo)
        let made = finish_pick(repo, loaded.commit.commitMessage,
            loaded.commit.authorName, loaded.commit.authorEmail)
        if made.error.len > 0:
            write_state(repo, state)
            echo made.error
            echo "rebase stopped; rebase --continue when the hook passes"
            quit(QuitFailure)
        if made.oid.len == 0:
            echo "skipped " & short_oid(source)
        else:
            record_reflog(prev, made.oid, label,
                "rebase (pick): " & commit_subject(loaded.commit.commitMessage), repo)
        clear_merge_state(repo)
        state.current = ""
        state.todo.delete(0)
        write_state(repo, state)
    clear_state(repo)
    echo "rebased onto " & short_oid(state.ontoOid)

proc start_rebase(repo, upstreamName, ontoName, branchName: string) =
    if read_state(repo).present:
        fail("rebase already in progress")
    if branchName.len > 0:
        if is_detached_head(repo) or read_head(repo) != branchName:
            checkout_branch(branchName, false)
    let blocked = branch.worktree_block(repo)
    if blocked.len > 0:
        fail(blocked)
    let upstream = load_ref(upstreamName, repo)
    if upstream.error.len > 0:
        fail(upstream.error)
    if upstream.oid.len == 0:
        fail("upstream has no commits")
    var ontoOid = upstream.oid
    var ontoLabel = upstreamName
    if ontoName.len > 0:
        let onto = load_ref(ontoName, repo)
        if onto.error.len > 0:
            fail(onto.error)
        if onto.oid.len == 0:
            fail("onto has no commits")
        ontoOid = onto.oid
        ontoLabel = ontoName
    let head = current_commit_oid(repo)
    if head.len == 0:
        fail("no commits")
    let todo = replay_list(repo, head, upstream.oid)
    if todo.len == 0:
        if head == ontoOid:
            echo "already up to date"
            return
        move_to(repo, ontoOid, "rebase: Fast-forward")
        echo "fast-forward"
        return
    var state = RebaseState(
        ontoOid: ontoOid,
        upstreamOid: upstream.oid,
        origOid: head,
        branch: current_ref_label(repo),
        ontoLabel: ontoLabel,
        todo: todo)
    write_state(repo, state)
    move_to(repo, ontoOid, "rebase: checkout " & ontoLabel)
    replay_fixed(repo, state)

proc run_rebase*(args: seq[string], onto: string, continueRebase, abortRebase: bool) =
    ## Replays commits from the current branch onto another ref. Linear, first-parent only.
    if continueRebase and abortRebase:
        fail("choose one of --continue or --abort")
    let repo = open_repo()
    if continueRebase or abortRebase:
        if onto.len > 0 or args.len > 0:
            fail("--continue and --abort take no other arguments")
        let existing = read_state(repo)
        if existing.error.len > 0:
            fail(existing.error)
        if not existing.present:
            fail("no rebase in progress")
        if abortRebase:
            abort_rebase(repo, existing.state)
            return
        var state = existing.state
        replay_fixed(repo, state)
        return
    if args.len == 0 or args.len > 2:
        fail("rebase requires <upstream> [branch]")
    let branchName = if args.len == 2: args[1] else: ""
    start_rebase(repo, args[0], onto, branchName)
