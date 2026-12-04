import std/[os, strutils, tables, unittest]

import helpers
import ../cli/[commitbase, reflog]
import ../lib/serializeinteractions

let globalDir = makeSandbox()
putEnv("FORREST_GLOBAL_CONFIG", globalDir / "global.json")
writeFile(globalDir / "global.json", "{}\n")
buildBinaries()

proc go(dir: string, cmd: varargs[string]): RunResult =
  run(cliBin(), dir, cmd)

proc clearAuthor() =
  delEnv("FORREST_AUTHOR_NAME")
  delEnv("FORREST_AUTHOR_EMAIL")

suite "commit --amend":
  test "amend replaces tip commit, keeps parents, and reuses message when -m omitted":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0

    # --amend with no commits fails; commit without -m fails
    let noAmend = go(dir, "commit", "--amend")
    check noAmend.exitCode == QuitFailure
    check "nothing to amend" in noAmend.output
    let noMsg = go(dir, "commit")
    check noMsg.exitCode == QuitFailure
    check "commit requires --message" in noMsg.output

    writeFile(dir / "a.txt", "v1\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c0 = go(dir, "commit", "-m", "initial typo").output.strip
    check isOid(c0)
    let c1 = go(dir, "commit", "--amend", "-m", "initial").output.strip
    check isOid(c1)
    check c1 != c0
    check get_commit(c1, dir / ".Forrest").parents.len == 0

    writeFile(dir / "a.txt", "v2\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c2 = go(dir, "commit", "-m", "second typo").output.strip
    check isOid(c2)

    # Message-only amend with empty index
    let c2Msg = go(dir, "commit", "--amend", "-m", "second fixed").output.strip
    check isOid(c2Msg)
    check c2Msg != c2
    let repo = dir / ".Forrest"
    let rec1 = get_commit(c2Msg, repo)
    check rec1.commitMessage == "second fixed"
    check rec1.parents == @[c1]
    check rec1.changes.hasKey("./a.txt")

    # Stage extra file and amend omitting -m -> reuses "second fixed"
    writeFile(dir / "b.txt", "extra\n")
    check go(dir, "add", "b.txt").exitCode == 0
    let c2Full = go(dir, "commit", "--amend").output.strip
    check isOid(c2Full)
    check c2Full != c2Msg
    let rec2 = get_commit(c2Full, repo)
    check rec2.commitMessage == "second fixed"
    check rec2.parents == @[c1]
    check rec2.changes.hasKey("./a.txt")
    check rec2.changes.hasKey("./b.txt")

    let pathLog = go(dir, "log", "--path", "a.txt", "--oneline")
    check pathLog.exitCode == 0
    check c2Full[0 .. 7] in pathLog.output
    check c1[0 .. 7] in pathLog.output
    check c2[0 .. 7] notin pathLog.output

suite "restore":
  test "restore worktree, --staged, and --source":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0

    writeFile(dir / "a.txt", "v1\n")
    writeFile(dir / "b.txt", "b1\n")
    check go(dir, "add", ".").exitCode == 0
    let c1 = go(dir, "commit", "-m", "c1").output.strip
    check isOid(c1)

    writeFile(dir / "a.txt", "v2\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c2 = go(dir, "commit", "-m", "c2").output.strip
    check isOid(c2)

    # Dirty worktree + staged modification
    writeFile(dir / "a.txt", "staged-v3\n")
    check go(dir, "add", "a.txt").exitCode == 0
    writeFile(dir / "a.txt", "dirty-v4\n")

    # Default restore puts staged version back in worktree
    check go(dir, "restore", "a.txt").exitCode == 0
    check readFile(dir / "a.txt") == "staged-v3\n"

    # --staged unstages without touching worktree
    check go(dir, "restore", "--staged", "a.txt").exitCode == 0
    check readFile(dir / "a.txt") == "staged-v3\n"
    let st = go(dir, "status")
    check "modified: ./a.txt" in st.output
    check return_index_as_table(dir / ".Forrest").len == 0

    # Restore worktree back to HEAD (c2)
    check go(dir, "restore", "a.txt").exitCode == 0
    check readFile(dir / "a.txt") == "v2\n"

    # Restore from --source=c1 into worktree only
    check go(dir, "restore", "--source=" & c1, "a.txt").exitCode == 0
    check readFile(dir / "a.txt") == "v1\n"
    check return_index_as_table(dir / ".Forrest").len == 0

    # Restore --staged --worktree --source=c1 stages c1's version
    check go(dir, "restore", "--staged", "--worktree", "--source=" & c1, "a.txt").exitCode == 0
    check readFile(dir / "a.txt") == "v1\n"
    check return_index_as_table(dir / ".Forrest").hasKey("./a.txt")

    # Unknown and outside paths fail
    check go(dir, "restore", "missing.txt").exitCode == QuitFailure
    check go(dir, "restore", "../escape.txt").exitCode == QuitFailure

suite "reset and reflog":
  test "reset --soft, --mixed, --hard and recovery via reflog":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0

    writeFile(dir / "a.txt", "one\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c1 = go(dir, "commit", "-m", "first").output.strip
    check isOid(c1)

    writeFile(dir / "a.txt", "two\n")
    writeFile(dir / "b.txt", "bee\n")
    check go(dir, "add", ".").exitCode == 0
    let c2 = go(dir, "commit", "-m", "second").output.strip
    check isOid(c2)

    writeFile(dir / "a.txt", "three\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c3 = go(dir, "commit", "-m", "third").output.strip
    check isOid(c3)

    # Conflicting flags refused
    check go(dir, "reset", "--soft", "--hard", c1).exitCode == QuitFailure

    # --soft keeps changes staged
    let softRes = go(dir, "reset", "--soft", c2)
    check softRes.exitCode == 0
    check current_commit_oid(dir / ".Forrest") == c2
    check readFile(dir / "a.txt") == "three\n"
    let stSoft = go(dir, "status").output
    check "modified: ./a.txt" in stSoft
    check return_index_as_table(dir / ".Forrest").hasKey("./a.txt")

    # --mixed clears index, preserves worktree
    let mixedRes = go(dir, "reset", "--mixed", c1)
    check mixedRes.exitCode == 0
    check current_commit_oid(dir / ".Forrest") == c1
    check return_index_as_table(dir / ".Forrest").len == 0
    check readFile(dir / "a.txt") == "three\n"
    check readFile(dir / "b.txt") == "bee\n"
    let stMixed = go(dir, "status").output
    check "modified: ./a.txt" in stMixed
    check "./b.txt" in stMixed

    # Recover back to c3 using reflog, then test --hard to c1
    let rl = go(dir, "reflog")
    check rl.exitCode == 0
    check c3[0 .. 7] in rl.output
    check "commit: third" in rl.output
    check "reset: moving to" in rl.output

    let rlLimited = go(dir, "reflog", "--limit", "2")
    check rlLimited.exitCode == 0
    check rlLimited.output.strip.splitLines.len == 2

    writeFile(dir / "untracked.tmp", "keep me\n")
    let hardBack = go(dir, "reset", "--hard", c3)
    check hardBack.exitCode == 0
    check current_commit_oid(dir / ".Forrest") == c3
    check readFile(dir / "a.txt") == "three\n"
    check readFile(dir / "b.txt") == "bee\n"
    check fileExists(dir / "untracked.tmp")

    # Reset --hard to HEAD~2 (c1): removes b.txt, restores a.txt, keeps untracked.tmp
    let hardC1 = go(dir, "reset", "--hard", "HEAD~2")
    check hardC1.exitCode == 0
    check current_commit_oid(dir / ".Forrest") == c1
    check readFile(dir / "a.txt") == "one\n"
    check not fileExists(dir / "b.txt")
    check fileExists(dir / "untracked.tmp")

    # Recover c3 via HEAD@{1} reflog selector
    let recovered = go(dir, "reset", "--hard", "HEAD@{1}")
    check recovered.exitCode == 0
    check current_commit_oid(dir / ".Forrest") == c3
    check readFile(dir / "a.txt") == "three\n"
    check readFile(dir / "b.txt") == "bee\n"

    # Also verify checkout & fast-forward merge record reflog entries
    removeFile(dir / "untracked.tmp")
    check go(dir, "checkout", "-t", "topic", "-c").exitCode == 0
    writeFile(dir / "c.txt", "topic\n")
    check go(dir, "add", "c.txt").exitCode == 0
    let cTopic = go(dir, "commit", "-m", "topic work").output.strip
    check isOid(cTopic)
    check go(dir, "checkout", "-t", "main").exitCode == 0
    check go(dir, "merge", "-t", "topic").exitCode == 0
    let entries = read_reflog(dir / ".Forrest")
    var sawCheckout = false
    var sawMerge = false
    for e in entries:
      if e.action.startsWith("checkout:"): sawCheckout = true
      if e.action.startsWith("merge topic:"): sawMerge = true
    check sawCheckout
    check sawMerge

suite "revert":
  test "clean revert creates inverse commit and conflicting revert writes markers":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0

    writeFile(dir / "a.txt", "base\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c1 = go(dir, "commit", "-m", "base commit").output.strip
    check isOid(c1)

    writeFile(dir / "a.txt", "feature-a\n")
    writeFile(dir / "added.txt", "temp file\n")
    check go(dir, "add", ".").exitCode == 0
    let c2 = go(dir, "commit", "-m", "add feature").output.strip
    check isOid(c2)

    writeFile(dir / "other.txt", "independent\n")
    check go(dir, "add", "other.txt").exitCode == 0
    let c3 = go(dir, "commit", "-m", "other file").output.strip
    check isOid(c3)

    # Clean revert of c2: restores a.txt to base, deletes added.txt, keeps other.txt
    let rev = go(dir, "revert", c2)
    check rev.exitCode == 0
    let revOid = rev.output.strip
    check isOid(revOid)
    check readFile(dir / "a.txt") == "base\n"
    check not fileExists(dir / "added.txt")
    check readFile(dir / "other.txt") == "independent\n"
    let revCommit = get_commit(revOid, dir / ".Forrest")
    check revCommit.parents == @[c3]
    check "Revert \"add feature\"" in revCommit.commitMessage

    # Clean revert with --noCommit stages inverse without committing
    let revNoCommit = go(dir, "revert", "-n", c3)
    check revNoCommit.exitCode == 0
    check "revert staged" in revNoCommit.output
    check not fileExists(dir / "other.txt")
    check current_commit_oid(dir / ".Forrest") == revOid
    check go(dir, "restore", "--staged", "--worktree", "other.txt").exitCode == 0
    check readFile(dir / "other.txt") == "independent\n"

    # Now create a conflict scenario: modify a.txt in c4 and c5, then revert c4
    writeFile(dir / "a.txt", "edit-one\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c4 = go(dir, "commit", "-m", "edit one").output.strip
    check isOid(c4)

    writeFile(dir / "a.txt", "edit-two\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c5 = go(dir, "commit", "-m", "edit two").output.strip
    check isOid(c5)

    let conflictRev = go(dir, "revert", c4)
    check conflictRev.exitCode == QuitFailure
    check "conflicts:" in conflictRev.output
    let marked = readFile(dir / "a.txt")
    check "<<<<<<< HEAD" in marked
    check "edit-two" in marked
    check "=======" in marked
    check "base" in marked
    check ">>>>>>> parent of" in marked

    # Commit refuses until conflict is resolved and staged
    let blockedCommit = go(dir, "commit", "-m", "try early")
    check "resolve merge conflicts" in blockedCommit.output

    writeFile(dir / "a.txt", "resolved\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let resolvedOid = go(dir, "commit", "-m", "resolved revert").output.strip
    check isOid(resolvedOid)
    check get_commit(resolvedOid, dir / ".Forrest").parents == @[c5]

suite "stash":
  test "stash push, list, apply, pop, drop, untracked, and conflict preservation":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0

    writeFile(dir / ".clearing", "ignored.log\n")
    writeFile(dir / "a.txt", "orig-a\n")
    writeFile(dir / "b.txt", "orig-b\n")
    check go(dir, "add", ".").exitCode == 0
    check isOid(go(dir, "commit", "-m", "seed").output)

    # Clean worktree saves nothing
    let cleanStash = go(dir, "stash", "push")
    check cleanStash.exitCode == 0
    check "No local changes to save" in cleanStash.output
    check go(dir, "stash", "list").output.strip.len == 0

    # Mix staged change, unstaged change, deleted file, untracked file, ignored file
    writeFile(dir / "a.txt", "staged-a\n")
    check go(dir, "add", "a.txt").exitCode == 0
    writeFile(dir / "a.txt", "work-a\n")
    removeFile(dir / "b.txt")
    writeFile(dir / "notes.txt", "untracked note\n")
    writeFile(dir / "ignored.log", "keep ignored\n")

    # Push without -u leaves untracked notes.txt untouched
    let p1 = go(dir, "stash", "push", "-m", "first wip")
    check p1.exitCode == 0
    check "On main: first wip" in p1.output
    check readFile(dir / "a.txt") == "orig-a\n"
    check readFile(dir / "b.txt") == "orig-b\n"
    check fileExists(dir / "notes.txt")
    check fileExists(dir / "ignored.log")
    check return_index_as_table(dir / ".Forrest").len == 0

    # Push with -u captures untracked notes.txt, skips ignored.log
    let p2 = go(dir, "stash", "push", "-u", "-m", "with untracked")
    check p2.exitCode == 0
    check not fileExists(dir / "notes.txt")
    check fileExists(dir / "ignored.log")

    let listed = go(dir, "stash", "list")
    check listed.exitCode == 0
    let lines = listed.output.strip.splitLines
    check lines.len == 2
    check lines[0].startsWith("stash@{0}: On main: with untracked")
    check lines[1].startsWith("stash@{1}: On main: first wip")

    # Apply stash@{0} restores untracked file and keeps stack size 2
    check go(dir, "stash", "apply", "0").exitCode == 0
    check readFile(dir / "notes.txt") == "untracked note\n"
    check go(dir, "stash", "list").output.strip.splitLines.len == 2

    # Drop stash@{0}, leaving first wip at stash@{0}
    check go(dir, "stash", "drop", "stash@{0}").exitCode == 0
    let afterDrop = go(dir, "stash", "list").output.strip.splitLines
    check afterDrop.len == 1
    check afterDrop[0].startsWith("stash@{0}: On main: first wip")

    # Pop restores both worktree (work-a, deleted b.txt) and staged index (staged-a)
    let popped = go(dir, "stash", "pop")
    check popped.exitCode == 0
    check readFile(dir / "a.txt") == "work-a\n"
    check not fileExists(dir / "b.txt")
    let idxAfterPop = return_index_as_table(dir / ".Forrest")
    check idxAfterPop.hasKey("./a.txt")
    check go(dir, "stash", "list").output.strip.len == 0

    # Conflict during stash pop preserves stash entry
    check go(dir, "restore", "--staged", "--worktree", "a.txt", "b.txt").exitCode == 0
    writeFile(dir / "a.txt", "stash-side\n")
    check go(dir, "stash", "push", "-m", "conflict test").exitCode == 0
    writeFile(dir / "a.txt", "head-side\n")
    check go(dir, "add", "a.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "diverge").output)

    let conflictPop = go(dir, "stash", "pop")
    check conflictPop.exitCode == QuitFailure
    check "conflicts:" in conflictPop.output
    check "<<<<<<< HEAD" in readFile(dir / "a.txt")
    check "stash-side" in readFile(dir / "a.txt")
    # Stash entry was NOT dropped on conflict
    check go(dir, "stash", "list").output.strip.splitLines.len == 1
    check go(dir, "stash", "drop", "99").exitCode == QuitFailure
