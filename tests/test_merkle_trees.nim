import std/[httpclient, json, net, os, osproc, strtabs, strutils, tables, unittest]

import jsony

import helpers
import ../cli/data
import ../lib/[filehasher, repopath, serializeinteractions, treestore]
import ../TYPEDEFS/commitObj

buildBinaries()

let globalDir = makeSandbox()
putEnv("FORREST_GLOBAL_CONFIG", globalDir / "global.json")
writeFile(globalDir / "global.json", "{}\n")

proc go(dir: string, cmd: varargs[string]): RunResult =
  run(cliBin(), dir, cmd)

proc runCliEnv(dir: string, envExtra: openArray[(string, string)],
    cmd: varargs[string]): RunResult =
  var argv: seq[string] = @[]
  for part in cmd:
    argv.add(part)
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env.del("FORREST_TOKEN")
  for (k, v) in envExtra:
    env[k] = v
  var p = startProcess(cliBin(), workingDir = dir, args = argv, env = env,
    options = {poStdErrToStdOut})
  result.output = readToEof(p.outputStream)
  result.exitCode = p.waitForExit()
  p.close()

proc countFilesUnder(dir: string): int =
  if not dirExists(dir):
    return 0
  for kind, path in walkDir(dir):
    if kind == pcDir:
      result += countFilesUnder(path)
    elif kind == pcFile:
      inc result

proc pickFreePort(): int =
  let sock = newSocket()
  sock.bindAddr(Port(0), "127.0.0.1")
  let (_, p) = sock.getLocalAddr()
  sock.close()
  int(p)

proc httpReq(baseUrl, meth, path: string, body: string = "",
    cookie: string = "", csrf: string = "", bearer: string = ""): Response =
  let client = newHttpClient(timeout = 15_000)
  defer: client.close()
  var hdrs = newHttpHeaders()
  if body.len > 0:
    hdrs["Content-Type"] = "application/json"
  if cookie.len > 0:
    hdrs["Cookie"] = cookie
  if csrf.len > 0:
    hdrs["X-CSRF-Token"] = csrf
  if bearer.len > 0:
    hdrs["Authorization"] = "Bearer " & bearer
  let hm = case meth
    of "POST": HttpPost
    of "PATCH": HttpPatch
    of "DELETE": HttpDelete
    else: HttpGet
  client.request(baseUrl & path, httpMethod = hm, body = body, headers = hdrs)

proc extractCookie(resp: Response): string =
  if not resp.headers.hasKey("set-cookie"):
    return ""
  for raw in seq[string](resp.headers["set-cookie"]):
    for part in raw.split(';'):
      let t = part.strip()
      if t.startsWith("forrest_session="):
        return t
  ""

proc startWebServer(dataDir: string): tuple[procHandle: Process, baseUrl: string] =
  let port = pickFreePort()
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["FORREST_LISTEN_ADDR"] = "127.0.0.1"
  env["FORREST_LISTEN_PORT"] = $port
  env["FORREST_DATA_DIR"] = dataDir
  env["FORREST_STORE"] = "sqlite"
  env["FORREST_SECRET_KEY"] = "0123456789abcdef0123456789abcdef0123456789"
  env["FORREST_RATE_LIMIT_RPM"] = "0"
  env["FORREST_WEB_DIR"] = repoRoot() / "web"
  let p = startProcess(webBin(), workingDir = repoRoot(), args = @["serve"],
    env = env, options = {poStdErrToStdOut})
  let baseUrl = "http://127.0.0.1:" & $port
  var ready = false
  for _ in 0 ..< 60:
    try:
      let r = httpReq(baseUrl, "GET", "/healthz")
      if r.code == Http200:
        ready = true
        break
    except CatchableError:
      discard
    sleep(100)
  doAssert ready, "Forrest-web failed to start"
  (p, baseUrl)

suite "Phase 16 Merkle trees & sharded histories":
  test "O(depth) 1-file commit touches only ancestor tree shards and 1 history shard":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    for d in 0 ..< 10:
      let sub = dir / ("pkg_" & $d) / "sub"
      createDir(sub)
      for f in 0 ..< 10:
        writeFile(sub / ("file_" & $f & ".txt"), "pkg " & $d & " file " & $f & "\n")
    check go(dir, "add", ".").exitCode == 0
    let c1Res = go(dir, "commit", "-m", "initial 100 files")
    check c1Res.exitCode == 0
    let c1Oid = c1Res.output.strip()
    let repo = dir / ".Forrest"

    let c1Raw = get_commit_objects(c1Oid, repo)
    let c1Obj = load_commit_obj(c1Oid, repo)
    check c1Obj.treeOid.len == 64
    check c1Obj.commitContent.len == 0
    check c1Obj.modes.len == 0
    check not fileExists(repo / "serialized" / "Forrest.json")
    check countFilesUnder(repo / "histories") == 0 # lazy: 1-rev files resolved from HEAD tree
    let treesBefore = countFilesUnder(repo / "trees")
    check treesBefore == 21 # root + 10 pkg_d + 10 pkg_d/sub

    # Edit 1 nested file at depth 3 (./pkg_3/sub/file_5.txt)
    writeFile(dir / "pkg_3" / "sub" / "file_5.txt", "updated nested content\n")
    check go(dir, "add", "pkg_3/sub/file_5.txt").exitCode == 0
    let c2Res = go(dir, "commit", "-m", "edit one nested file")
    check c2Res.exitCode == 0
    let c2Oid = c2Res.output.strip()
    let c2Raw = get_commit_objects(c2Oid, repo)
    check c2Raw.len < 1024 # compact <1 KB commit header
    let treesAfter = countFilesUnder(repo / "trees")
    check (treesAfter - treesBefore) == 3 # root, pkg_3, pkg_3/sub only
    check countFilesUnder(repo / "histories") == 1 # only edited file materialized

    # Verify history and rollback across sharded histories
    let hRes = go(dir, "show_oid_history", "--fileandpath=pkg_3/sub/file_5.txt")
    check hRes.exitCode == 0
    let oldOid = hash_contents_for_OID("pkg 3 file 5\n")
    let newOid = hash_contents_for_OID("updated nested content\n")
    check oldOid in hRes.output
    check newOid in hRes.output
    check go(dir, "roll_back_file", "--fileandpath=pkg_3/sub/file_5.txt", "--oid=" & oldOid).exitCode == 0
    check readFile(dir / "pkg_3" / "sub" / "file_5.txt") == "pkg 3 file 5\n"

    # Verify reset --hard restores dirty worktree even when target == HEAD
    let resetRes = go(dir, "reset", "--hard", "HEAD")
    check resetRes.exitCode == 0
    check readFile(dir / "pkg_3" / "sub" / "file_5.txt") == "updated nested content\n"

    # Verify mv preserves history across shards
    check go(dir, "mv", "pkg_3/sub/file_5.txt", "pkg_3/sub/renamed.txt").exitCode == 0
    let c3Res = go(dir, "commit", "-m", "rename nested file")
    check c3Res.exitCode == 0
    let mvHist = go(dir, "show_oid_history", "--fileandpath=pkg_3/sub/renamed.txt")
    check mvHist.exitCode == 0
    check oldOid in mvHist.output
    check newOid in mvHist.output

    # Verify diff_trees skips unchanged subtrees cleanly
    let dRes = go(dir, "diff", "--from=" & c1Oid, "--to=" & c2Oid)
    check dRes.exitCode == 0
    check "-pkg 3 file 5" in dRes.output
    check "+updated nested content" in dRes.output
    check "pkg_0" notin dRes.output
    discard c1Raw

  test "file <-> directory replacement, empty tree commit, and subtree 3-way merge":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    writeFile(dir / "item", "file version\n")
    writeFile(dir / "keep.txt", "keep\n")
    check go(dir, "add", ".").exitCode == 0
    let c1 = go(dir, "commit", "-m", "file item").output.strip()

    # Replace file `item` with directory `item/child.txt`
    removeFile(dir / "item")
    createDir(dir / "item")
    writeFile(dir / "item" / "child.txt", "dir version\n")
    check go(dir, "add", ".").exitCode == 0
    let c2 = go(dir, "commit", "-m", "dir item").output.strip()
    let diffFD = go(dir, "diff", "--from=" & c1, "--to=" & c2)
    check diffFD.exitCode == 0
    check "-file version" in diffFD.output
    check "+dir version" in diffFD.output

    # Branch off c1 for clean 3-way subtree merge
    check go(dir, "checkout", "--tag=" & c1).exitCode == 0
    check go(dir, "checkout", "--create", "--tag=feat").exitCode == 0
    createDir(dir / "other")
    writeFile(dir / "other" / "new.txt", "feature file\n")
    check go(dir, "add", ".").exitCode == 0
    check go(dir, "commit", "-m", "feat add").exitCode == 0

    check go(dir, "checkout", "--tag=main").exitCode == 0
    let mRes = go(dir, "merge", "--tag=feat")
    check mRes.exitCode == 0
    check "merge staged" in mRes.output
    check go(dir, "commit", "-m", "merge feat").exitCode == 0
    check readFile(dir / "item" / "child.txt") == "dir version\n"
    check readFile(dir / "other" / "new.txt") == "feature file\n"

    # Deleting all files produces canonical empty Merkle tree
    check go(dir, "rm", "keep.txt", "item/child.txt", "other/new.txt").exitCode == 0
    let emptyC = go(dir, "commit", "-m", "empty tree").output.strip()
    let emptyObj = load_commit_obj(emptyC, dir / ".Forrest")
    check emptyObj.treeOid == empty_tree_oid()

  test "legacy v1 commit interoperability and lazy log with capped changes":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    # Construct a legacy v1 commit (no treeOid, inline commitContent + Forrest.json)
    let blob1 = hash_contents_for_OID("legacy v1 text\n")
    write_object_raw(blob1, "legacy v1 text\n", repo)
    var v1Snap = initTable[string, seq[string]]()
    v1Snap["./legacy.txt"] = @[blob1]
    var v1Changes = initTable[string, seq[string]]()
    v1Changes["./legacy.txt"] = @[blob1]
    let v1Commit = COMMIT(
      commitMessage: "legacy v1 commit",
      authorName: "Old",
      authorEmail: "old@example.com",
      timestamp: "2024-01-01T00:00:00Z",
      commitContent: v1Snap,
      changes: v1Changes,
      modes: initTable[string, string](),
      parents: @[])
    let v1Oid = write_commit_objects(v1Commit.toJson(), repo)
    point_branch("main", v1Oid, repo)
    serialize_and_write_forrest(v1Snap, repo)
    writeFile(dir / "legacy.txt", "legacy v1 text\n")

    # Status, log, show, and committing v2 on top of v1 parent all work seamlessly
    check "legacy.txt" notin go(dir, "status").output
    writeFile(dir / "legacy.txt", "v2 on top of v1\n")
    check go(dir, "add", "legacy.txt").exitCode == 0
    let v2Oid = go(dir, "commit", "-m", "v2 child commit").output.strip()
    let v2Obj = load_commit_obj(v2Oid, repo)
    check v2Obj.treeOid.len == 64
    check v2Obj.parents == @[v1Oid]
    let d = go(dir, "diff", "--from=" & v1Oid, "--to=" & v2Oid)
    check "-legacy v1 text" in d.output
    check "+v2 on top of v1" in d.output
    let hist = go(dir, "show_oid_history", "--fileandpath=legacy.txt")
    check blob1 in hist.output
    check hash_contents_for_OID("v2 on top of v1\n") in hist.output

    # Lazy log --limit=1 does NOT fail even if a deep ancestor commit is missing
    let missingParent = "0".repeat(64)
    let brokenChild = COMMIT(
      commitMessage: "broken parent commit",
      authorName: "Test",
      authorEmail: "t@e.com",
      timestamp: "2025-01-01T00:00:00Z",
      treeOid: v2Obj.treeOid,
      parents: @[missingParent])
    let bcOid = write_commit_objects(brokenChild.toJson(), repo)
    let tipChild = COMMIT(
      commitMessage: "top commit",
      authorName: "Test",
      authorEmail: "t@e.com",
      timestamp: "2026-01-01T00:00:00Z",
      treeOid: v2Obj.treeOid,
      parents: @[bcOid])
    let tipOid = write_commit_objects(tipChild.toJson(), repo)
    let lazyLog = go(dir, "log", "--oid=" & tipOid, "--oneline", "--limit=1")
    check lazyLog.exitCode == 0
    check "top commit" in lazyLog.output

    # Capped commit (>1024 files): inline changes omitted, header <1KB, log --path works via tree
    let bigDir = makeSandbox()
    defer: remove_dir_safe(bigDir)
    check go(bigDir, "init").exitCode == 0
    createDir(bigDir / "many")
    for i in 0 ..< 1050:
      writeFile(bigDir / "many" / ("f" & $i & ".txt"), "val " & $i & "\n")
    check go(bigDir, "add", ".").exitCode == 0
    let bigOid = go(bigDir, "commit", "-m", "big initial commit").output.strip()
    let bigRepo = bigDir / ".Forrest"
    let bigRaw = get_commit_objects(bigOid, bigRepo)
    check bigRaw.len < 1024
    let bigObj = load_commit_obj(bigOid, bigRepo)
    check bigObj.changes.len == 0
    check bigObj.changedCount == 1050
    let bigPathLog = go(bigDir, "log", "--oneline", "--path=many/f42.txt")
    check bigPathLog.exitCode == 0
    check "big initial commit" in bigPathLog.output

  test "web /tree, /blob at older ref, PR merge, and chunked HTTP sync":
    let dataDir = makeSandbox()
    defer: remove_dir_safe(dataDir)
    let srv = startWebServer(dataDir)
    defer:
      srv.procHandle.kill()
      discard srv.procHandle.waitForExit()

    let reg = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"alice","email":"alice@test.local","password":"alicepassword123"}""")
    check reg.code == Http201
    let cookie = extractCookie(reg)
    let csrf = parseJson(reg.body)["csrf_token"].getStr()

    let tokResp = httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
      """{"name":"cli","scopes":["repo:read","repo:write"],"expires_days":0}""",
      cookie = cookie, csrf = csrf)
    check tokResp.code == Http201
    let pat = parseJson(tokResp.body)["token"].getStr()

    let repoResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"merkle","description":"v2 sync test","is_private":false}""",
      cookie = cookie, csrf = csrf)
    check repoResp.code == Http201

    # Push initial v2 commit with >2000 files so chunked stage_only push is exercised!
    let clientA = makeSandbox()
    defer: remove_dir_safe(clientA)
    check go(clientA, "init").exitCode == 0
    createDir(clientA / "src")
    writeFile(clientA / "README.md", "# Merkle Repo\n")
    writeFile(clientA / "src" / "app.nim", "echo \"v1\"\n")
    for g in 0 ..< 22:
      let gdir = clientA / "gen" / ("g" & $g)
      createDir(gdir)
      for i in 0 ..< 100:
        writeFile(gdir / ("x" & $i & ".txt"), "item " & $g & "-" & $i & "\n")
    check go(clientA, "add", ".").exitCode == 0
    let c1 = go(clientA, "commit", "-m", "initial 2202 files").output.strip()
    let remoteUrl = srv.baseUrl & "/api/v1/repos/alice/merkle"
    check go(clientA, "set_remote", "-r", "origin", "--remoteorigin=" & remoteUrl).exitCode == 0
    let push1 = runCliEnv(clientA, [("FORREST_TOKEN", pat)], "push", "origin", "main")
    check push1.exitCode == 0

    # Edit 1 file, commit c2, incremental push
    writeFile(clientA / "src" / "app.nim", "echo \"v2\"\n")
    check go(clientA, "add", "src/app.nim").exitCode == 0
    let c2 = go(clientA, "commit", "-m", "update app to v2").output.strip()
    let push2 = runCliEnv(clientA, [("FORREST_TOKEN", pat)], "push", "origin", "main")
    check push2.exitCode == 0

    # Web /tree reads single directory cleanly
    let treeResp = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/merkle/tree?ref=main&path=src")
    check treeResp.code == Http200
    let treeJ = parseJson(treeResp.body)
    check treeJ["entries"].len == 1
    check treeJ["entries"][0]["name"].getStr() == "app.nim"
    check treeJ["entries"][0]["oid_count"].getInt() == 2

    # Web /blob at older ref c1 MUST return v1 content and 1-item history, NOT v2!
    let blobOld = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/merkle/blob?ref=" & c1 & "&path=src/app.nim")
    check blobOld.code == Http200
    let blobOldJ = parseJson(blobOld.body)
    check blobOldJ["content"].getStr() == "echo \"v1\"\n"
    check blobOldJ["history"].len == 1

    let blobNew = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/merkle/blob?ref=main&path=src/app.nim")
    check blobNew.code == Http200
    let blobNewJ = parseJson(blobNew.body)
    check blobNewJ["content"].getStr() == "echo \"v2\"\n"
    check blobNewJ["history"].len == 2

    # Feature branch push + Web PR merge creating v2 merge commit
    check go(clientA, "checkout", "--tag=" & c1).exitCode == 0
    check go(clientA, "checkout", "--create", "--tag=feat").exitCode == 0
    writeFile(clientA / "src" / "feat.nim", "echo \"feat\"\n")
    check go(clientA, "add", "src/feat.nim").exitCode == 0
    check go(clientA, "commit", "-m", "add feat").exitCode == 0
    check runCliEnv(clientA, [("FORREST_TOKEN", pat)], "push", "origin", "feat").exitCode == 0

    let prResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/merkle/pulls",
      """{"title":"Add feat","body":"Merkle PR","source_branch":"feat","target_branch":"main"}""",
      cookie = cookie, csrf = csrf)
    check prResp.code == Http201
    let mergeResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/merkle/pulls/1/merge",
      """{"message":"Merge feat PR"}""", cookie = cookie, csrf = csrf)
    check mergeResp.code == Http200
    let mergeJ = parseJson(mergeResp.body)
    check mergeJ["strategy"].getStr() == "merge-commit"

    # Full clone + sparse clone + pull from v2 server
    let sparseDir = makeSandbox()
    defer: remove_dir_safe(sparseDir)
    check go(sparseDir, "clone_file_sparse", "--remoterepotag=" & remoteUrl,
      "--fileandpath=src/app.nim").exitCode == 0
    check readFile(sparseDir / "src" / "app.nim") == "echo \"v2\"\n"
    check not fileExists(sparseDir / "README.md")
    let sparseHist = go(sparseDir, "show_oid_history", "--fileandpath=src/app.nim")
    check hash_contents_for_OID("echo \"v1\"\n") in sparseHist.output
    check hash_contents_for_OID("echo \"v2\"\n") in sparseHist.output

    check go(clientA, "checkout", "--tag=main").exitCode == 0
    let pullRes = runCliEnv(clientA, [("FORREST_TOKEN", pat)], "pull", "origin", "main")
    check pullRes.exitCode == 0
    check readFile(clientA / "src" / "feat.nim") == "echo \"feat\"\n"
    discard c2
