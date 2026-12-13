import std/[httpclient, json, os, osproc, strtabs, strutils, times, unittest]

import scale_helpers
import ../cli/data
import ../lib/[filehasher, headread, historystore, lmdbscan, lmdbstore, lmdbtxn,
  serializeinteractions]

buildBinaries()

proc childEnv(extra: openArray[(string, string)]): StringTableRef =
  result = newStringTable()
  for k, v in envPairs():
    result[k] = v
  result.del("FORREST_CRASH_AT")
  result.del("FORREST_CRASH_SENTINEL")
  result.del("FORREST_STORAGE_STATS")
  for (k, v) in extra:
    result[k] = v

proc killAt(dir, point: string, args: seq[string]) =
  let sentinel = dir / ("crash-" & point)
  if fileExists(sentinel):
    removeFile(sentinel)
  let p = startProcess(cliBin(), workingDir = dir, args = args,
    env = childEnv([
      ("FORREST_CRASH_AT", point),
      ("FORREST_CRASH_SENTINEL", sentinel)]),
    options = {poParentStreams})
  var seen = false
  for _ in 0 ..< 400:
    if fileExists(sentinel):
      seen = true
      break
    if not p.running:
      break
    sleep(50)
  if p.running:
    p.kill()
  discard p.waitForExit()
  p.close()
  check seen

proc noLoose(repo: string) =
  check fileExists(repo / "FORMAT")
  check fileExists(repo / "storage" / "data.mdb")
  check not dirExists(repo / "objects")
  check not dirExists(repo / "trees")
  check not dirExists(repo / "histories")
  check not fileExists(repo / "serialized" / "headtree.bin")
  for path in walkDirRec(repo, yieldFilter = {pcFile}):
    check not path.endsWith(".pack")

proc freshRepo(): string =
  result = makeSandbox()
  check go(result, "init").exitCode == 0
  check go(result, "config", "--set", "user.name", "Ada").exitCode == 0
  check go(result, "config", "--set", "user.email", "ada@example.com").exitCode == 0

proc stageV2(dir: string): string =
  writeFile(dir / "note.txt", "v1\n")
  check go(dir, "add", "note.txt").exitCode == 0
  result = go(dir, "commit", "-m", "v1").output.strip()
  check isOid(result)
  writeFile(dir / "note.txt", "v2\n")
  check go(dir, "add", "note.txt").exitCode == 0

proc assertRetryOnce(dir, oldTip: string) =
  let repo = dir / ".Forrest"
  close_lmdb(repo)
  check repo_support_error(repo).len == 0
  check current_commit_oid(repo) == oldTip
  check not history_stored(repo, "./note.txt")
  check has_commit(oldTip, repo)
  let again = go(dir, "commit", "-m", "v2").output.strip()
  check isOid(again)
  check again != oldTip
  check current_commit_oid(repo) == again
  check has_commit(again, repo)
  check get_path_history(repo, "./note.txt") == @[
    hash_contents_for_OID("v1\n"), hash_contents_for_OID("v2\n")]
  check "nothing to commit" in go(dir, "commit", "-m", "again").output
  check get_path_history(repo, "./note.txt").len == 2
  noLoose(repo)

proc assertPublished(dir, oldTip: string) =
  let repo = dir / ".Forrest"
  close_lmdb(repo)
  check repo_support_error(repo).len == 0
  let tip = current_commit_oid(repo)
  check tip.len == 64
  check tip != oldTip
  check has_commit(tip, repo)
  let committed = load_commit_obj(tip, repo)
  check get_object(hash_contents_for_OID("v2\n"), repo) == "v2\n"
  check get_path_history(repo, "./note.txt") == @[
    hash_contents_for_OID("v1\n"), hash_contents_for_OID("v2\n")]
  let st = go(dir, "status")
  check st.exitCode == 0
  check "  modified:" notin st.output
  check "  new:" notin st.output
  check headtree_header_matches(repo, committed.treeOid)
  noLoose(repo)
  check repo_support_error(repo).len == 0
  let cap = lmdb_capacity(repo)
  check cap.err.len == 0
  check cap.mapBytes >= cap.usedBytes
  check cap.usedBytes > 0
  var objects = 0
  for row in cap.counts:
    if row.name == "objects":
      objects = row.entries
  check objects > 0

proc touchV1(dir: string) =
  createDir(dir / "objects")
  writeFile(dir / "HEAD", "main\n")

suite "v2 crash recovery":
  test "kill before commit or after a batch leaves the old ref and retries once":
    for point in ["before-commit", "after-batch"]:
      let dir = freshRepo()
      defer: removeDir(dir)
      let oldTip = stageV2(dir)
      killAt(dir, point, @["commit", "-m", "v2"])
      assertRetryOnce(dir, oldTip)

  test "kill after the ref publishes a reachable commit and rebuilds the cache":
    let dir = freshRepo()
    defer: removeDir(dir)
    let oldTip = stageV2(dir)
    killAt(dir, "after-ref", @["commit", "-m", "v2"])
    assertPublished(dir, oldTip)

  test "kill during map growth keeps the previous commit and drops the batch":
    let dir = freshRepo()
    defer: removeDir(dir)
    check go(dir, "config", "--set", "storage.compress", "false").exitCode == 0
    writeFile(dir / "note.txt", "v1\n")
    check go(dir, "add", "note.txt").exitCode == 0
    let tip = go(dir, "commit", "-m", "v1").output.strip()
    check isOid(tip)
    let big = repeat('q', 12 * 1024 * 1024)
    writeFile(dir / "big.bin", big)
    let repo = dir / ".Forrest"
    killAt(dir, "during-growth", @["add", "big.bin"])
    close_lmdb(repo)
    check repo_support_error(repo).len == 0
    check current_commit_oid(repo) == tip
    check get_object(hash_contents_for_OID("v1\n"), repo) == "v1\n"
    check not has_object(hash_contents_for_OID(big), repo)
    noLoose(repo)

  test "a finished commit records batch counters without scanning keys":
    let dir = freshRepo()
    defer: removeDir(dir)
    writeFile(dir / "note.txt", "v1\n")
    check go(dir, "add", "note.txt").exitCode == 0
    let stats = dir / "stats.txt"
    let p = startProcess(cliBin(), workingDir = dir, args = @["commit", "-m", "v1"],
      env = childEnv([("FORREST_STORAGE_STATS", stats)]),
      options = {poStdErrToStdOut})
    let output = readToEof(p.outputStream)
    check p.waitForExit() == 0
    p.close()
    check isOid(output.strip)
    let line = readFile(stats)
    check "batches=" in line
    check "resize_retries=" in line
    check "map_bytes=" in line
    check "used_bytes=" in line
    let repo = dir / ".Forrest"
    check repo_support_error(repo).len == 0
    let cap = lmdb_capacity(repo)
    check cap.err.len == 0
    check "map_bytes=" & $cap.mapBytes in line

suite "v2 format refusal":
  test "two processes and Forrest-web refuse unsupported layouts without writing":
    let wt = makeSandbox()
    defer: removeDir(wt)
    let v1 = wt / ".Forrest"
    touchV1(v1)
    let headMt = getLastModificationTime(v1 / "HEAD")
    var procs: seq[Process] = @[]
    for _ in 0 .. 1:
      procs.add(startProcess(cliBin(), workingDir = wt, args = @["status"],
        env = childEnv([]), options = {poStdErrToStdOut}))
    for p in procs.mitems:
      let output = readToEof(p.outputStream)
      check p.waitForExit() != 0
      p.close()
      check "unsupported repository format" in output
    check getLastModificationTime(v1 / "HEAD") == headMt
    check not dirExists(v1 / "storage")

    let inc = makeSandbox()
    defer: removeDir(inc)
    let partial = inc / ".Forrest"
    createDir(partial)
    writeFile(partial / "FORMAT", "FRFM????")
    let fmtMt = getLastModificationTime(partial / "FORMAT")
    var more: seq[Process] = @[]
    for _ in 0 .. 1:
      more.add(startProcess(cliBin(), workingDir = inc, args = @["status"],
        env = childEnv([]), options = {poStdErrToStdOut}))
    for p in more.mitems:
      let output = readToEof(p.outputStream)
      check p.waitForExit() != 0
      p.close()
      check "incomplete repository format" in output
    check getLastModificationTime(partial / "FORMAT") == fmtMt
    check not fileExists(partial / "storage" / "data.mdb")

    let dataDir = makeSandbox()
    defer: removeDir(dataDir)
    let srv = startWebServer(dataDir)
    defer: stopWebServer(srv)
    let reg = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"ada","email":"ada@example.com","password":"correcthorse1"}""")
    check reg.code == Http201
    let legacy = dataDir / "repos" / "ada" / "legacy.Forrest"
    touchV1(legacy)
    let legacyMt = getLastModificationTime(legacy / "HEAD")
    let resp = httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"legacy","description":"old","is_private":false}""",
      cookie = extractCookie(reg),
      csrf = parseJson(reg.body)["csrf_token"].getStr())
    check resp.code != Http201
    check "unsupported repository format" in resp.body
    check getLastModificationTime(legacy / "HEAD") == legacyMt
    check not dirExists(legacy / "storage")

suite "v2 snapshot":
  test "mdb_env_copy restores commit and blob OIDs and skips lock.mdb":
    let srcWork = freshRepo()
    defer: removeDir(srcWork)
    writeFile(srcWork / "note.txt", "v1\n")
    check go(srcWork, "add", "note.txt").exitCode == 0
    let oid = go(srcWork, "commit", "-m", "v1").output.strip()
    check isOid(oid)
    let dstWork = freshRepo()
    defer: removeDir(dstWork)
    let src = srcWork / ".Forrest"
    let dst = dstWork / ".Forrest"
    check snapshot_repo(src, dst).len == 0
    check not fileExists(dst / "storage" / "lock.mdb")
    check fileExists(dst / "FORMAT")
    close_lmdb(dst)
    check current_commit_oid(dst) == oid
    check get_object(hash_contents_for_OID("v1\n"), dst) == "v1\n"
    check has_commit(oid, dst)
    noLoose(dst)
