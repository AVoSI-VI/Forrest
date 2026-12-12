import std/[os, strutils, unittest]

import helpers
import ../lib/[filehasher, objectcodec, repopath]
import ../cli/data

buildBinaries()

let globalDir = makeSandbox()
let globalFile = globalDir / "global.json"
putEnv("FORREST_GLOBAL_CONFIG", globalFile)

proc resetGlobal() =
  writeFile(globalFile, "{}\n")

proc go(dir: string, cmd: varargs[string]): RunResult =
  run(cliBin(), dir, cmd)

proc shardFile(repo, oid: string): string =
  repo / ".Forrest" / "objects" / oid[0 .. 1] / oid[2 .. ^1]

suite "repo paths":
  test "backslash and nested paths become forward-slash keys":
    resetGlobal()
    let dir = makeSandbox()
    let previous = getCurrentDir()
    defer: removeDir(dir)
    defer: setCurrentDir(previous)
    check go(dir, "init").exitCode == 0
    createDir(dir / "a" / "b" / "c")
    writeFile(dir / "a" / "b" / "c" / "note.txt", "deep\n")
    setCurrentDir(dir)
    check classify_repo_path(".\\a.txt", dir).kind == pathOk
    check classify_repo_path(".\\a.txt", dir).key == "./a.txt"
    check classify_repo_path("a\0b", dir).kind == pathInvalid
    check classify_repo_path("C:/Windows/system.ini", dir).kind != pathOk
    check classify_repo_path("../outside.txt", dir).kind == pathOutside
    check classify_repo_path("nested/.git/config", dir).kind == pathInvalid
    check classify_repo_path("nested/.Forrest/HEAD", dir).kind == pathInvalid
    setCurrentDir(dir / "a" / "b" / "c")
    check classify_repo_path(".\\note.txt", dir).key == "./a/b/c/note.txt"
    setCurrentDir(previous)

  test "commands from a nested directory use the parent repository":
    resetGlobal()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    createDir(dir / "a" / "b" / "c")
    writeFile(dir / "a" / "b" / "c" / "note.txt", "deep\n")
    writeFile(dir / ".clearing", "secret.txt\n")
    writeFile(dir / "secret.txt", "hidden\n")
    writeFile(dir / "win.txt", "win\n")
    let nested = dir / "a" / "b" / "c"
    check not dirExists(nested / ".Forrest")
    let added = go(nested, "add", ".\\note.txt")
    check added.exitCode == 0
    let staged = go(nested, "status")
    check staged.exitCode == 0
    check "new: ./a/b/c/note.txt" in staged.output
    check "secret.txt" notin staged.output
    check isOid(go(nested, "commit", "-m", "deep").output)
    let oid = hash_contents_for_OID("deep\n")
    let stored = readFile(shardFile(dir, oid))
    check stored.startsWith("FRZ1")
    check get_object(oid, dir / ".Forrest") == "deep\n"
    check go(nested, "cat_file", "--oid", oid).output.strip == "deep"
    check go(dir, "add", ".\\win.txt").exitCode == 0
    check "new: ./win.txt" in go(dir, "status").output
    writeFile(dir / "abs.txt", "abs\n")
    check go(dir, "add", dir / "abs.txt").exitCode == 0
    check "new: ./abs.txt" in go(dir, "status").output

  when defined(posix):
    test "symlinked worktree root resolves the same as its target":
      resetGlobal()
      let outer = makeSandbox()
      let previous = getCurrentDir()
      defer: removeDir(outer)
      defer: setCurrentDir(previous)
      let realDir = outer / "real"
      let linkDir = outer / "link"
      createDir(realDir)
      createSymlink(realDir, linkDir)
      check go(realDir, "init").exitCode == 0
      writeFile(realDir / "abs.txt", "abs\n")
      writeFile(outer / "escape.txt", "nope\n")
      createDir(outer / "extdir")
      writeFile(outer / "extdir" / "secret.txt", "nope\n")
      createSymlink(outer / "escape.txt", realDir / "escape-link.txt")
      createSymlink(outer / "extdir", realDir / "escape-dir")
      setCurrentDir(realDir)
      check classify_repo_path(".\\a.txt", linkDir).kind == pathOk
      check classify_repo_path(".\\a.txt", linkDir).key == "./a.txt"
      check classify_repo_path("nested/.git/config", linkDir).kind == pathInvalid
      check classify_repo_path("nested/.Forrest/HEAD", linkDir).kind == pathInvalid
      check classify_repo_path("escape-link.txt", realDir).kind == pathOk
      check classify_repo_path("escape-link.txt", realDir).key == "./escape-link.txt"
      check classify_repo_path("escape-dir/secret.txt", realDir).kind == pathInvalid
      setCurrentDir(previous)
      check go(realDir, "add", linkDir / "abs.txt").exitCode == 0
      check "new: ./abs.txt" in go(realDir, "status").output

suite "object storage":
  test "legacy flat objects and sharded objects both decode":
    resetGlobal()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"
    let legacy = "legacy\n"
    let legacyOid = hash_contents_for_OID(legacy)
    writeFile(repo / "objects" / legacyOid, legacy)
    check get_object(legacyOid, repo) == legacy
    let packed = "packed\n"
    let packedOid = hash_contents_for_OID(packed)
    createDir(repo / "objects" / packedOid[0 .. 1])
    writeFile(repo / "objects" / packedOid[0 .. 1] / packedOid[2 .. ^1], encode_object(packed, true))
    check get_object(packedOid, repo) == packed
    writeFile(dir / "hello.txt", "hello\n")
    check go(dir, "add", "hello.txt").exitCode == 0
    let helloOid = hash_contents_for_OID("hello\n")
    check readFile(shardFile(dir, helloOid)).startsWith("FRZ1")
    check not fileExists(repo / "objects" / helloOid)
    check go(dir, "cat_file", "--oid", helloOid).output.strip == "hello"
    check go(dir, "config", "--set", "storage.compress", "false").exitCode == 0
    writeFile(dir / "plain.txt", "plain\n")
    check go(dir, "add", "plain.txt").exitCode == 0
    let plainOid = hash_contents_for_OID("plain\n")
    let plainStored = readFile(shardFile(dir, plainOid))
    check not plainStored.startsWith("FRZ1")
    check plainStored == "plain\n"
    check get_object(plainOid, repo) == "plain\n"

suite "path confinement":
  test "add refuses paths that escape the worktree or name vcs metadata":
    resetGlobal()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    let outside = go(dir, "add", "../outside.txt")
    check outside.exitCode == QuitFailure
    check "outside" in outside.output
    let invalid = go(dir, "add", "nested/.git/config")
    check invalid.exitCode == QuitFailure
    check "invalid" in invalid.output
    let meta = go(dir, "add", ".Forrest/HEAD")
    check meta.exitCode == QuitFailure
    check "invalid" in meta.output
    check "outside.txt" notin go(dir, "status").output
    check ".git" notin go(dir, "status").output

suite "config":
  test "local values override the global file and init uses the default branch":
    resetGlobal()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "config", "--global", "--set", "user.name", "GlobalUser").exitCode == 0
    check go(dir, "config", "--global", "--set", "user.email", "global@example.com").exitCode == 0
    check go(dir, "config", "--global", "--set", "core.defaultBranch", "trunk").exitCode == 0
    let listed = go(dir, "config", "--global", "--list")
    check listed.exitCode == 0
    check "user.name=GlobalUser" in listed.output
    check "storage.compress=true" in listed.output
    check "core.defaultBranch=trunk" in listed.output
    check go(dir, "init").exitCode == 0
    check readFile(dir / ".Forrest" / "HEAD").strip == "trunk"
    check "trunk" in readFile(dir / ".Forrest" / "branches" / "branches.json")
    check go(dir, "config", "--get", "user.name").output.strip == "GlobalUser"
    check go(dir, "config", "--set", "user.name", "LocalUser").exitCode == 0
    check go(dir, "config", "--set", "user.email", "local@example.com").exitCode == 0
    check go(dir, "config", "--get", "user.name").output.strip == "LocalUser"
    check go(dir, "config", "--global", "--get", "user.name").output.strip == "GlobalUser"
    check go(dir, "config", "--get", "user.email").output.strip == "local@example.com"
    let bad = go(dir, "config", "--set", "storage.compress", "nope")
    check bad.exitCode == QuitFailure
    check "invalid config value" in bad.output
    check go(dir, "config", "--get", "storage.compress").output.strip == "true"
    let unknown = go(dir, "config", "--get", "user.password")
    check unknown.exitCode == QuitFailure
    check "unknown config key" in unknown.output
    createDir(dir / "a" / "b" / "c")
    check go(dir / "a" / "b" / "c", "config", "--set", "user.name", "DeepUser").exitCode == 0
    check go(dir, "config", "--get", "user.name").output.strip == "DeepUser"
    check "user.name" in readFile(dir / ".Forrest" / "config.json")
