import std/[os, strutils, unittest]

import helpers
import ../cli/[commitbase, hooks, merge]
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

proc repoOf(dir: string): string =
  dir / ".Forrest"

proc writeHook(dir, name, body: string, executable: bool) =
  createDir(dir / ".Forrest" / "hooks")
  let path = dir / ".Forrest" / "hooks" / name
  writeFile(path, body)
  if executable:
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead, fpOthersRead})
  else:
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})

suite "blame":
  test "attributes lines across multiple commits":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    putEnv("FORREST_AUTHOR_NAME", "Ada")
    writeFile(dir / "a.txt", "one\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c1 = go(dir, "commit", "-m", "first").output.strip
    check isOid(c1)
    putEnv("FORREST_AUTHOR_NAME", "Bea")
    writeFile(dir / "a.txt", "one\ntwo\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c2 = go(dir, "commit", "-m", "second").output.strip
    check isOid(c2)
    putEnv("FORREST_AUTHOR_NAME", "Cy")
    writeFile(dir / "a.txt", "one\ntwo\nthree\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c3 = go(dir, "commit", "-m", "third").output.strip
    check isOid(c3)
    let blamed = go(dir, "blame", "a.txt")
    check blamed.exitCode == 0
    let lines = blamed.output.strip.splitLines()
    check lines.len == 3
    check c1[0 .. 7] in lines[0]
    check "Ada" in lines[0]
    check lines[0].endsWith("1) one")
    check c2[0 .. 7] in lines[1]
    check "Bea" in lines[1]
    check lines[1].endsWith("2) two")
    check c3[0 .. 7] in lines[2]
    check "Cy" in lines[2]
    check lines[2].endsWith("3) three")
    let earlier = go(dir, "blame", "--ref", c2, "a.txt")
    check earlier.exitCode == 0
    check earlier.output.strip.splitLines().len == 2
    check "three" notin earlier.output
    clearAuthor()

suite "grep":
  test "searches the selected ref, with case, line numbers, and literal mode":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    writeFile(dir / "a.txt", "Alpha\n")
    check go(dir, "add", "a.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "main-text").output.strip)
    check go(dir, "checkout", "-t", "feature", "-c").exitCode == 0
    writeFile(dir / "a.txt", "Alpha\nextra\n")
    writeFile(dir / "b.txt", "beta\n")
    check go(dir, "add", ".").exitCode == 0
    check isOid(go(dir, "commit", "-m", "feature-text").output.strip)
    check go(dir, "checkout", "-t", "main").exitCode == 0

    let numbered = go(dir, "grep", "-n", "Alpha")
    check numbered.exitCode == 0
    check "./a.txt:1:Alpha" in numbered.output
    check "beta" notin numbered.output
    let folded = go(dir, "grep", "-i", "alpha")
    check folded.exitCode == 0
    check "./a.txt:Alpha" in folded.output
    let onFeature = go(dir, "grep", "--ref", "feature", "-n", "beta")
    check onFeature.exitCode == 0
    check "./b.txt:1:beta" in onFeature.output
    let absent = go(dir, "grep", "beta")
    check absent.exitCode == 0
    check absent.output.strip.len == 0
    let regex = go(dir, "grep", "A.pha")
    check regex.exitCode == 0
    check "./a.txt:Alpha" in regex.output
    let literal = go(dir, "grep", "--literal", "A.pha")
    check literal.exitCode == 0
    check literal.output.strip.len == 0
    let bad = go(dir, "grep", "[unterminated")
    check bad.exitCode == QuitFailure
    check "invalid pattern" in bad.output

suite "cherry-pick":
  test "applies a clean commit and stops on a conflicting one without writing the merge":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    putEnv("FORREST_AUTHOR_NAME", "Pat")
    writeFile(dir / "a.txt", "base\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let base = go(dir, "commit", "-m", "base").output.strip
    check isOid(base)
    check go(dir, "checkout", "-t", "topic", "-c").exitCode == 0
    writeFile(dir / "a.txt", "base\nfrom-topic\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let topic = go(dir, "commit", "-m", "add topic line").output.strip
    check isOid(topic)
    check go(dir, "checkout", "-t", "main").exitCode == 0
    writeFile(dir / "b.txt", "side\n")
    check go(dir, "add", "b.txt").exitCode == 0
    putEnv("FORREST_AUTHOR_NAME", "Other")
    let mainTip = go(dir, "commit", "-m", "main side").output.strip
    check isOid(mainTip)

    let picked = go(dir, "cherry_pick", topic)
    check picked.exitCode == 0
    let newOid = picked.output.strip
    check isOid(newOid)
    check readFile(dir / "a.txt") == "base\nfrom-topic\n"
    check readFile(dir / "b.txt") == "side\n"
    let rec = get_commit(newOid, repoOf(dir))
    check rec.commitMessage == "add topic line"
    check rec.authorName == "Pat"
    check rec.parents == @[mainTip]

    writeFile(dir / "a.txt", "main-edit\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let edited = go(dir, "commit", "-m", "edit on main").output.strip
    check isOid(edited)
    check go(dir, "checkout", "-t", "topic").exitCode == 0
    writeFile(dir / "a.txt", "topic-edit\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let clash = go(dir, "commit", "-m", "edit on topic").output.strip
    check isOid(clash)
    check go(dir, "checkout", "-t", "main").exitCode == 0
    let headBefore = current_commit_oid(repoOf(dir))
    let pure = compute_three_way_merge(repoOf(dir), topic, headBefore, clash)
    check pure.error.len == 0
    check pure.updates.conflicts.len == 1
    check readFile(dir / "a.txt") == "main-edit\n"
    check current_commit_oid(repoOf(dir)) == headBefore
    let conflicted = go(dir, "cherry_pick", clash)
    check conflicted.exitCode == QuitFailure
    check "conflicts:" in conflicted.output
    check "<<<<<<< HEAD" in readFile(dir / "a.txt")
    check "topic-edit" in readFile(dir / "a.txt")
    check current_commit_oid(repoOf(dir)) == headBefore
    clearAuthor()

suite "rebase":
  test "replays a feature branch and can retarget with --onto":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    writeFile(dir / "a.txt", "base\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let base = go(dir, "commit", "-m", "base").output.strip
    check isOid(base)
    check go(dir, "checkout", "-t", "feature", "-c").exitCode == 0
    writeFile(dir / "a.txt", "base\nfeat\n")
    check go(dir, "add", "a.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "feat-line").output.strip)
    check go(dir, "checkout", "-t", "main").exitCode == 0
    writeFile(dir / "b.txt", "side\n")
    check go(dir, "add", "b.txt").exitCode == 0
    let side = go(dir, "commit", "-m", "side").output.strip
    check isOid(side)
    check go(dir, "checkout", "-t", "feature").exitCode == 0
    let replayed = go(dir, "rebase", "main")
    check replayed.exitCode == 0
    check "rebased onto" in replayed.output
    check readFile(dir / "a.txt") == "base\nfeat\n"
    check readFile(dir / "b.txt") == "side\n"
    let head = current_commit_oid(repoOf(dir))
    let rec = get_commit(head, repoOf(dir))
    check rec.commitMessage == "feat-line"
    check rec.parents == @[side]

    check go(dir, "checkout", "-t", "main").exitCode == 0
    check go(dir, "checkout", "-t", "other", "-c").exitCode == 0
    writeFile(dir / "c.txt", "other\n")
    check go(dir, "add", "c.txt").exitCode == 0
    let other = go(dir, "commit", "-m", "other").output.strip
    check isOid(other)
    check go(dir, "rebase", "--onto", "other", "main", "feature").exitCode == 0
    check readFile(dir / "c.txt") == "other\n"
    check readFile(dir / "a.txt") == "base\nfeat\n"
    let moved = get_commit(current_commit_oid(repoOf(dir)), repoOf(dir))
    check moved.commitMessage == "feat-line"
    check moved.parents == @[other]

  test "stops on conflict, aborts, then continues after the file is added":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    writeFile(dir / "a.txt", "base\n")
    check go(dir, "add", "a.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "base").output.strip)
    check go(dir, "branch", "feature").exitCode == 0
    writeFile(dir / "a.txt", "main\n")
    check go(dir, "add", "a.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "main-side").output.strip)
    check go(dir, "checkout", "-t", "feature").exitCode == 0
    writeFile(dir / "a.txt", "feat\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let feature = go(dir, "commit", "-m", "feat-side").output.strip
    check isOid(feature)
    let stopped = go(dir, "rebase", "main")
    check stopped.exitCode == QuitFailure
    check "conflicts:" in stopped.output
    check fileExists(repoOf(dir) / "REBASE_STATE.json")
    check "<<<<<<< HEAD" in readFile(dir / "a.txt")
    let aborted = go(dir, "rebase", "--abort")
    check aborted.exitCode == 0
    check "rebase aborted" in aborted.output
    check not fileExists(repoOf(dir) / "REBASE_STATE.json")
    check current_commit_oid(repoOf(dir)) == feature
    check readFile(dir / "a.txt") == "feat\n"
    let again = go(dir, "rebase", "main")
    check again.exitCode == QuitFailure
    let early = go(dir, "rebase", "--continue")
    check early.exitCode == QuitFailure
    check "resolve conflicts" in early.output
    writeFile(dir / "a.txt", "resolved\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let finished = go(dir, "rebase", "--continue")
    check finished.exitCode == 0
    check "rebased onto" in finished.output
    check readFile(dir / "a.txt") == "resolved\n"
    check not fileExists(repoOf(dir) / "REBASE_STATE.json")
    check get_commit(current_commit_oid(repoOf(dir)), repoOf(dir)).commitMessage == "feat-side"

suite "hooks":
  test "pre-commit and commit-msg can pass, rewrite, or abort":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    writeFile(dir / "a.txt", "v1\n")
    check go(dir, "add", "a.txt").exitCode == 0
    writeHook(dir, "pre-commit", "#!/bin/sh\necho no-commit\nexit 1\n", true)
    let rejected = go(dir, "commit", "-m", "should fail")
    check rejected.exitCode == QuitFailure
    check "pre-commit hook failed" in rejected.output
    check "no-commit" in rejected.output
    check "no commits" in go(dir, "log").output

    writeHook(dir, "pre-commit", "#!/bin/sh\nexit 0\n", true)
    writeHook(dir, "commit-msg", "#!/bin/sh\necho rewritten > \"$1\"\nexit 0\n", true)
    let rewritten = go(dir, "commit", "-m", "original")
    check rewritten.exitCode == 0
    let oid = rewritten.output.strip
    check isOid(oid)
    check get_commit(oid, repoOf(dir)).commitMessage == "rewritten"

    writeFile(dir / "a.txt", "v2\n")
    check go(dir, "add", "a.txt").exitCode == 0
    writeHook(dir, "commit-msg", "#!/bin/sh\necho no-msg\nexit 1\n", true)
    let msgRejected = go(dir, "commit", "-m", "later")
    check msgRejected.exitCode == QuitFailure
    check "commit-msg hook failed" in msgRejected.output
    check current_commit_oid(repoOf(dir)) == oid

    writeFile(dir / "a.txt", "v3\n")
    check go(dir, "add", "a.txt").exitCode == 0
    writeHook(dir, "commit-msg", "#!/bin/sh\ncat \"$1\" > \"$FORREST_WORK_TREE/seen-msg\"\nexit 0\n", true)
    let literal = go(dir, "commit", "-m", "$(echo pwned)")
    check literal.exitCode == 0
    check get_commit(literal.output.strip, repoOf(dir)).commitMessage == "$(echo pwned)"
    check readFile(dir / "seen-msg").strip == "$(echo pwned)"

    writeHook(dir, "pre-push", "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$FORREST_WORK_TREE/push-args\"\nexit 0\n", true)
    let pushed = run_hook(repoOf(dir), "pre-push", @["origin", "http://example.test/repo"])
    check pushed.ran
    check pushed.code == 0
    check readFile(dir / "push-args").strip == "origin\nhttp://example.test/repo"

  when not defined(windows):
    test "a non-executable hook is ignored":
      clearAuthor()
      let dir = makeSandbox()
      defer: removeDir(dir)
      check go(dir, "init").exitCode == 0
      writeHook(dir, "pre-commit", "#!/bin/sh\nexit 1\n", false)
      writeFile(dir / "a.txt", "v1\n")
      check go(dir, "add", "a.txt").exitCode == 0
      let committed = go(dir, "commit", "-m", "kept")
      check committed.exitCode == 0
      check isOid(committed.output.strip)
