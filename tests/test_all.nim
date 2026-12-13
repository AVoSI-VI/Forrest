import std/[os, strutils, unittest]

import helpers

buildBinaries()

proc go(dir: string, cmd: varargs[string]): RunResult =
  run(cliBin(), dir, cmd)

suite "build flavors":
  test "CLI-only help omits serve":
    let help = run(cliBin(), repoRoot(), "--help")
    check help.exitCode == 0
    check not hasSubcommand(help.output, "serve")

  test "web help includes serve and validates config":
    let help = run(webBin(), repoRoot(), "--help")
    check help.exitCode == 0
    check hasSubcommand(help.output, "serve")
    let serveHelp = run(webBin(), repoRoot(), "serve", "--help")
    check serveHelp.exitCode == 0
    check "listenAddr" in serveHelp.output or "port" in serveHelp.output

suite "staging and commit":
  test "init add status unstage commit":
    let dir = makeSandbox()
    defer: removeDir(dir)
    let init = go(dir, "init")
    check init.exitCode == 0
    check "Initalized empty Forrest repository" in init.output
    check not dirExists(dir / ".Forrest" / "objects")
    check not dirExists(dir / ".Forrest" / "commits")
    check not dirExists(dir / ".Forrest" / "trees")
    check fileExists(dir / ".Forrest" / "FORMAT")
    check fileExists(dir / ".Forrest" / "storage" / "data.mdb")
    check fileExists(dir / ".Forrest" / "HEAD")

    writeFile(dir / "a.txt", "hello\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let staged = go(dir, "status")
    check "new: ./a.txt" in staged.output

    check go(dir, "unstage", "a.txt").exitCode == 0
    let unstaged = go(dir, "status")
    check "new: ./a.txt" notin unstaged.output
    check "./a.txt" in unstaged.output

    check go(dir, "add", "a.txt").exitCode == 0
    let committed = go(dir, "commit", "-m", "first")
    check committed.exitCode == 0
    check isOid(committed.output)
    let clean = go(dir, "status")
    check "new: ./a.txt" notin clean.output
    check "./a.txt" notin clean.output

suite "branches and merge":
  test "checkout branch and fast-forward merge":
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    writeFile(dir / "a.txt", "hello\n")
    check go(dir, "add", "a.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "first").output)

    let created = go(dir, "checkout", "-t", "feature", "-c")
    check created.exitCode == 0
    check "switched to new branch feature" in created.output
    writeFile(dir / "b.txt", "world\n")
    check go(dir, "add", "b.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "second").output)

    let branches = go(dir, "branch")
    check "* feature" in branches.output
    check "main" in branches.output

    let back = go(dir, "checkout", "-t", "main")
    check back.exitCode == 0
    check "switched to main" in back.output
    let merged = go(dir, "merge", "-t", "feature")
    check merged.exitCode == 0
    check "fast-forward" in merged.output
    check readFile(dir / "b.txt") == "world\n"
    let after = go(dir, "branch")
    check "* main" in after.output
    check "feature" in after.output

suite "clearing":
  test "ignored paths stay out of status":
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    writeFile(dir / ".clearing", "secret.txt\n")
    writeFile(dir / "secret.txt", "hidden\n")
    writeFile(dir / "visible.txt", "shown\n")
    let status = go(dir, "status")
    check status.exitCode == 0
    check "secret.txt" notin status.output
    check "./visible.txt" in status.output

suite "local clone":
  test "clone_repo copies the remote store and writes the worktree":
    let src = makeSandbox()
    defer: removeDir(src)
    check go(src, "init").exitCode == 0
    writeFile(src / "a.txt", "hello\n")
    check go(src, "add", "a.txt").exitCode == 0
    check isOid(go(src, "commit", "-m", "first").output)
    check not dirExists(src / ".Forrest" / "trees")
    check fileExists(src / ".Forrest" / "storage" / "data.mdb")
    check "./a.txt" in go(src, "show_oid_history", "--fileandpath=a.txt").output or
      go(src, "show_oid_history", "--fileandpath=a.txt").output.startsWith("@[\"")

    let dst = makeSandbox()
    defer: removeDir(dst)
    check go(dst, "init").exitCode == 0
    let origin = src / ".Forrest"
    check go(dst, "set_remote", "-r", "origin", "--remoteorigin=" & origin).exitCode == 0
    check go(dst, "clone_repo", "-r", "origin").exitCode == 0
    check not dirExists(dst / ".Forrest" / "objects")
    check not dirExists(dst / ".Forrest" / "trees")
    check not dirExists(dst / ".Forrest" / "commits")
    check fileExists(dst / ".Forrest" / "storage" / "data.mdb")
    check readFile(dst / "a.txt") == "hello\n"
