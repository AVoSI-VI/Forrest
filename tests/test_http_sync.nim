import std/[base64, httpclient, json, net, os, osproc, strtabs, strutils, unittest]

import tiny_sqlite

import helpers
import ../lib/[binio, filehasher, lmdbscan, lmdbstore, lmdbtxn, objectcodec]

buildBinaries()

proc pickFreePort(): int =
  let sock = newSocket()
  sock.bindAddr(Port(0), "127.0.0.1")
  let (_, p) = sock.getLocalAddr()
  sock.close()
  int(p)

proc toHttpMethod(m: string): HttpMethod =
  case m
  of "GET": HttpGet
  of "POST": HttpPost
  of "PUT": HttpPut
  of "PATCH": HttpPatch
  of "DELETE": HttpDelete
  else: HttpGet

proc httpReq(baseUrl, meth, path: string, body: string = "",
    cookie: string = "", csrf: string = "", bearer: string = ""): Response =
  let client = newHttpClient(timeout = 10_000)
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
  client.request(baseUrl & path, httpMethod = toHttpMethod(meth), body = body, headers = hdrs)

proc extractSessionCookie(resp: Response): string =
  if not resp.headers.hasKey("set-cookie"):
    return ""
  for raw in seq[string](resp.headers["set-cookie"]):
    for part in raw.split(';'):
      let t = part.strip()
      if t.startsWith("forrest_session="):
        return t
  ""

proc runCli(dir: string, envExtra: openArray[(string, string)],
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

proc go(dir: string, cmd: varargs[string]): RunResult =
  runCli(dir, [], cmd)

proc goTok(dir, token: string, cmd: varargs[string]): RunResult =
  runCli(dir, [("FORREST_TOKEN", token)], cmd)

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
  for _ in 0 ..< 100:
    try:
      let r = httpReq(baseUrl, "GET", "/healthz")
      if r.code == Http200:
        ready = true
        break
    except CatchableError:
      discard
    sleep(50)
  doAssert ready, "Forrest-web server did not become ready on " & baseUrl
  (p, baseUrl)

proc stopWebServer(p: Process) =
  try:
    p.terminate()
  except CatchableError:
    discard
  discard p.waitForExit()
  p.close()

proc listStoredObjectOids(repoWorkDir: string): seq[string] =
  let repo = repoWorkDir / ".Forrest"
  doAssert repo_support_error(repo).len == 0
  let rows = lmdb_pairs(repo, dbObjects)
  doAssert rows.err.len == 0
  for row in rows.rows:
    if row.key.len != 32:
      continue
    var raw: array[32, uint8]
    copyMem(addr raw[0], unsafeAddr row.key[0], 32)
    result.add(raw32_to_hex(raw))

suite "remote management":
  test "set_remote, set_remote_url, rename_remote, remove_remote":
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    check go(dir, "set_remote", "-r", "origin", "--remoteorigin=http://example.test/a/b").exitCode == 0
    check "origin" in go(dir, "list_remotes").output
    check go(dir, "set_remote_url", "origin", "http://example.test/a/c").exitCode == 0
    check "http://example.test/a/c" in go(dir, "list_remotes").output
    check go(dir, "rename_remote", "origin", "upstream").exitCode == 0
    let listed = go(dir, "list_remotes").output
    check "upstream" in listed
    check "origin" notin listed
    check go(dir, "remove_remote", "upstream").exitCode == 0
    check "upstream" notin go(dir, "list_remotes").output
    check go(dir, "remove_remote", "missing").exitCode != 0

suite "HTTP remote sync (CLI-only <-> Forrest-web)":
  test "round-trip push, clone_repo, pull, non-FF 409, force, auth, sparse clone, hooks, and guards":
    let dataDir = makeSandbox()
    defer: removeDir(dataDir)
    let srv = startWebServer(dataDir)
    defer: stopWebServer(srv.procHandle)

    # Register Alice (admin) and Bob (user)
    let regAlice = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"Alice","email":"alice@example.com","password":"correcthorse1"}""")
    check regAlice.code == Http201
    let aliceCookie = extractSessionCookie(regAlice)
    let aliceCsrf = parseJson(regAlice.body)["csrf_token"].getStr()

    let regBob = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"Bob","email":"bob@example.com","password":"correcthorse2"}""")
    check regBob.code == Http201
    let bobCookie = extractSessionCookie(regBob)
    let bobCsrf = parseJson(regBob.body)["csrf_token"].getStr()

    # Create public repo `demo` and private repo `secret`
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"demo","description":"Sync test","is_private":false}""",
      cookie = aliceCookie, csrf = aliceCsrf).code == Http201
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"secret","description":"Private sync","is_private":true}""",
      cookie = aliceCookie, csrf = aliceCsrf).code == Http201

    # Mint PATs
    let alicePat = parseJson(httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
      """{"name":"cli-rw","scopes":["repo:read","repo:write"],"expires_days":7}""",
      cookie = aliceCookie, csrf = aliceCsrf).body)["token"].getStr()
    let aliceReadOnlyPat = parseJson(httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
      """{"name":"cli-ro","scopes":["repo:read"],"expires_days":7}""",
      cookie = aliceCookie, csrf = aliceCsrf).body)["token"].getStr()
    let bobPat = parseJson(httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
      """{"name":"bob-rw","scopes":["repo:read","repo:write"],"expires_days":7}""",
      cookie = bobCookie, csrf = bobCsrf).body)["token"].getStr()

    let demoApiUrl = srv.baseUrl & "/api/v1/repos/alice/demo"
    let demoBrowserUrl = srv.baseUrl & "/Alice/demo"
    let secretApiUrl = srv.baseUrl & "/api/v1/repos/alice/secret"

    # Build local repo in workA with 2 commits & multiple files
    let workA = makeSandbox()
    defer: removeDir(workA)
    check go(workA, "init").exitCode == 0
    check go(workA, "config", "--set", "user.name", "Alice").exitCode == 0
    check go(workA, "config", "--set", "user.email", "alice@example.com").exitCode == 0
    createDir(workA / "src")
    createDir(workA / "assets")
    let readmeBody = "# Demo Sync\n"
    let appV1 = "echo \"v1\"\n"
    let appV2 = "echo \"v2\"\n"
    let otherBody = "unrequested file content\n"
    let binBody = "BIN\x00\x01\x02PAYLOAD"

    writeFile(workA / "README.md", readmeBody)
    writeFile(workA / "src" / "app.nim", appV1)
    writeFile(workA / "src" / "other.nim", otherBody)
    writeFile(workA / "assets" / "big.bin", binBody)
    check go(workA, "add", ".").exitCode == 0
    let c1 = go(workA, "commit", "-m", "Initial commit").output.strip()
    check isOid(c1)

    writeFile(workA / "src" / "app.nim", appV2)
    check go(workA, "add", "src/app.nim").exitCode == 0
    let c2 = go(workA, "commit", "-m", "Update app to v2").output.strip()
    check isOid(c2)
    check go(workA, "tag", "v1.0", "-m", "Release 1.0").exitCode == 0
    check go(workA, "set_remote", "-r", "origin", "--remoteorigin=" & demoApiUrl).exitCode == 0

    # Unauthorized push refusals
    let noAuthPush = go(workA, "push", "origin", "main")
    check noAuthPush.exitCode != 0
    check "401" in noAuthPush.output

    let readOnlyPush = goTok(workA, aliceReadOnlyPat, "push", "origin", "main")
    check readOnlyPush.exitCode != 0
    check "403" in readOnlyPush.output

    let bobNoPermPush = goTok(workA, bobPat, "push", "origin", "main")
    check bobNoPermPush.exitCode != 0
    check "403" in bobNoPermPush.output

    # Install server-side post-receive hook on bare repo (POSIX)
    let serverDemoBare = dataDir / "repos" / "alice" / "demo.Forrest"
    let hookLog = dataDir / "post-receive.log"
    when defined(posix):
      createDir(serverDemoBare / "hooks")
      let hookPath = serverDemoBare / "hooks" / "post-receive"
      writeFile(hookPath, "#!/bin/sh\ncat >> \"" & hookLog & "\"\n")
      setFilePermissions(hookPath, {fpUserRead, fpUserWrite, fpUserExec})

    # Authorized push with --tags via FORREST_TOKEN
    let push1 = goTok(workA, alicePat, "push", "origin", "main", "--tags")
    check push1.exitCode == 0
    check "pushed main" in push1.output
    when defined(posix):
      check fileExists(hookLog)
      check (c2 & " refs/heads/main") in readFile(hookLog)

    # Verify pushed content is browsable on web server immediately
    let treeResp = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/tree")
    check treeResp.code == Http200
    check parseJson(treeResp.body)["commit_oid"].getStr() == c2
    let blobResp = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/blob?path=src/app.nim")
    check blobResp.code == Http200
    check parseJson(blobResp.body)["content"].getStr() == appV2
    check parseJson(blobResp.body)["history"].len == 2

    # Clone into workB using browser-style URL directly (no prior init/set_remote)
    let workB = makeSandbox()
    defer: removeDir(workB)
    check go(workB, "clone_repo", "-r", demoBrowserUrl).exitCode == 0
    check readFile(workB / "src" / "app.nim") == appV2
    check readFile(workB / "README.md") == readmeBody
    check readFile(workB / "assets" / "big.bin") == binBody

    # Edit in workB and push using auth.token stored in repo config
    check go(workB, "config", "--set", "user.name", "Alice").exitCode == 0
    check go(workB, "config", "--set", "auth.token", alicePat).exitCode == 0
    writeFile(workB / "README.md", "# Demo Sync\n\nUpdated from clone.\n")
    check go(workB, "add", "README.md").exitCode == 0
    let c3 = go(workB, "commit", "-m", "Update README from workB").output.strip()
    check isOid(c3)
    let pushB = go(workB, "push", "origin", "main")
    check pushB.exitCode == 0

    # Fetch + inspect origin/main + pull in workA
    let fetchA = go(workA, "fetch", "origin")
    check fetchA.exitCode == 0
    check c3[0 .. 7] in go(workA, "log", "--oid", "origin/main", "--oneline").output
    let pullA = go(workA, "pull", "origin", "main")
    check pullA.exitCode == 0
    check "fast-forward" in pullA.output
    check "Updated from clone." in readFile(workA / "README.md")

    # Divergent commits: non-fast-forward 409 rejection, then clean 3-way pull + push
    writeFile(workB / "src" / "other.nim", "changed on B\n")
    check go(workB, "add", "src/other.nim").exitCode == 0
    let cB = go(workB, "commit", "-m", "Change other on B").output.strip()
    check isOid(cB)
    check go(workB, "push", "origin", "main").exitCode == 0

    writeFile(workA / "src" / "app.nim", "echo \"v3-from-A\"\n")
    check go(workA, "add", "src/app.nim").exitCode == 0
    let cA = go(workA, "commit", "-m", "Change app on A").output.strip()
    check isOid(cA)

    let rejected = goTok(workA, alicePat, "push", "origin", "main")
    check rejected.exitCode != 0
    check "409" in rejected.output
    check "push.non_fast_forward" in rejected.output

    # Pull merges cleanly, then push succeeds
    let pullMerge = go(workA, "pull", "origin", "main")
    check pullMerge.exitCode == 0
    check "merged" in pullMerge.output
    check readFile(workA / "src" / "other.nim") == "changed on B\n"
    check readFile(workA / "src" / "app.nim") == "echo \"v3-from-A\"\n"
    check goTok(workA, alicePat, "push", "origin", "main").exitCode == 0

    # Force push permission: write collaborator cannot force-push default branch, owner can
    check httpReq(srv.baseUrl, "PUT", "/api/v1/repos/alice/demo/collaborators/bob",
      """{"permission":"write"}""", cookie = aliceCookie, csrf = aliceCsrf).code == Http200
    check go(workB, "reset", "--hard", "HEAD~1").exitCode == 0
    let bobForceMain = goTok(workB, bobPat, "push", "origin", "main", "-f")
    check bobForceMain.exitCode != 0
    check "403" in bobForceMain.output

    # Owner force-push on non-default branch `dev` succeeds
    check go(workB, "checkout", "-t", "dev", "-c").exitCode == 0
    check goTok(workB, bobPat, "push", "origin", "dev").exitCode == 0
    check go(workB, "commit", "--amend", "-m", "Amended dev").exitCode == 0
    check goTok(workB, bobPat, "push", "origin", "dev", "-f").exitCode == 0

    # Sparse HTTP clone: ONLY target file OIDs downloaded to .Forrest/objects!
    let sparseDir = makeSandbox()
    defer: removeDir(sparseDir)
    let sparseRes = go(sparseDir, "clone_file_sparse", "-r", demoApiUrl, "-f", "src/app.nim")
    check sparseRes.exitCode == 0
    check fileExists(sparseDir / "src" / "app.nim")
    check readFile(sparseDir / "src" / "app.nim") == "echo \"v3-from-A\"\n"
    check not fileExists(sparseDir / "README.md")
    check not fileExists(sparseDir / "src" / "other.nim")
    check not fileExists(sparseDir / "assets" / "big.bin")

    let downloadedOids = listStoredObjectOids(sparseDir)
    let oidAppV1 = hash_contents_for_OID(appV1)
    let oidAppV2 = hash_contents_for_OID(appV2)
    let oidAppV3 = hash_contents_for_OID("echo \"v3-from-A\"\n")
    let oidReadme = hash_contents_for_OID(readmeBody)
    let oidOther = hash_contents_for_OID(otherBody)
    let oidBin = hash_contents_for_OID(binBody)
    check oidAppV1 in downloadedOids
    check oidAppV2 in downloadedOids
    check oidAppV3 in downloadedOids
    check oidReadme notin downloadedOids
    check oidOther notin downloadedOids
    check oidBin notin downloadedOids
    check downloadedOids.len == 3

    # Rollback and OID history work inside the sparse clone!
    check oidAppV1 in go(sparseDir, "show_oid_history", "-f", "src/app.nim").output
    check go(sparseDir, "roll_back_file", "-f", "src/app.nim", "--oid=" & oidAppV1).exitCode == 0
    check readFile(sparseDir / "src" / "app.nim") == appV1

    # Local clone_file_sparse also copies only requested file OIDs
    let localSparseDir = makeSandbox()
    defer: removeDir(localSparseDir)
    check go(localSparseDir, "clone_file_sparse", "-r", workA / ".Forrest", "-f", "README.md").exitCode == 0
    check fileExists(localSparseDir / "README.md")
    check not fileExists(localSparseDir / "assets" / "big.bin")
    check oidBin notin listStoredObjectOids(localSparseDir)

    # HTTP clone_file_full and clone_file_multi
    let singleDir = makeSandbox()
    defer: removeDir(singleDir)
    check go(singleDir, "clone_file_full", "-r", demoApiUrl, "-f", "README.md").exitCode == 0
    check fileExists(singleDir / "README.md")
    check not fileExists(singleDir / "src" / "app.nim")

    let multiDir = makeSandbox()
    defer: removeDir(multiDir)
    check go(multiDir, "clone_file_multi", "-r", demoApiUrl, "-f", "README.md,src/app.nim").exitCode == 0
    check fileExists(multiDir / "README.md")
    check fileExists(multiDir / "src" / "app.nim")
    check not fileExists(multiDir / "assets" / "big.bin")

    # Private repo sync requires auth
    let privWork = makeSandbox()
    defer: removeDir(privWork)
    check go(privWork, "init").exitCode == 0
    writeFile(privWork / "vault.txt", "secret-val\n")
    check go(privWork, "add", "vault.txt").exitCode == 0
    check isOid(go(privWork, "commit", "-m", "Secret init").output.strip())
    check go(privWork, "set_remote", "-r", "origin", "--remoteorigin=" & secretApiUrl).exitCode == 0
    check go(privWork, "push", "origin", "main").exitCode != 0
    check goTok(privWork, alicePat, "push", "origin", "main").exitCode == 0

    let privCloneAnon = makeSandbox()
    defer: removeDir(privCloneAnon)
    check go(privCloneAnon, "clone_repo", "-r", secretApiUrl).exitCode != 0
    let privCloneAuth = makeSandbox()
    defer: removeDir(privCloneAuth)
    check goTok(privCloneAuth, alicePat, "clone_repo", "-r", secretApiUrl).exitCode == 0
    check readFile(privCloneAuth / "vault.txt") == "secret-val\n"

    # Server OID integrity verification rejects tampered blob payloads
    let fakeOid = hash_contents_for_OID("expected bytes")
    let badPayload = base64.encode(encode_object("tampered bytes", true))
    let badPushResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/demo/sync/push",
      """{"branch":"tamper","old_oid":"","new_oid":"""" & fakeOid & """","force":false,"commits":[],"blobs":[{"oid":"""" & fakeOid & """","data":"""" & badPayload & """"}],"tags":{}}""",
      bearer = alicePat)
    check badPushResp.code == Http400
    check parseJson(badPushResp.body)["error"]["code"].getStr() == "input.invalid"

    # Client pre-push hook aborts push before reaching server
    when defined(posix):
      createDir(privWork / ".Forrest" / "hooks")
      let prePushPath = privWork / ".Forrest" / "hooks" / "pre-push"
      writeFile(prePushPath, "#!/bin/sh\necho 'blocked by pre-push'\nexit 1\n")
      setFilePermissions(prePushPath, {fpUserRead, fpUserWrite, fpUserExec})
      writeFile(privWork / "vault.txt", "secret-v2\n")
      check go(privWork, "add", "vault.txt").exitCode == 0
      check isOid(go(privWork, "commit", "-m", "Blocked commit").output.strip())
      let hooked = goTok(privWork, alicePat, "push", "origin", "main")
      check hooked.exitCode != 0
      check "pre-push hook failed" in hooked.output
      removeFile(prePushPath)

    # Archived and quarantined repository guards
    let db = openDatabase(dataDir / "forrest.db")
    defer: db.close()
    db.exec("UPDATE repositories SET is_archived = 1 WHERE name_norm = 'demo'")
    writeFile(workA / "README.md", "archived edit\n")
    check go(workA, "add", "README.md").exitCode == 0
    check isOid(go(workA, "commit", "-m", "Try push to archived").output.strip())
    let archPush = goTok(workA, alicePat, "push", "origin", "main")
    check archPush.exitCode != 0
    check "403" in archPush.output
    check "repo.archived" in archPush.output
    # Read still works when archived
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/sync/refs").code == Http200

    db.exec("UPDATE repositories SET is_archived = 0, is_quarantined = 1 WHERE name_norm = 'demo'")
    let quarRead = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/sync/refs")
    check quarRead.code == Http423
    check parseJson(quarRead.body)["error"]["code"].getStr() == "repo.quarantined"
    let quarBobPush = goTok(workB, bobPat, "push", "origin", "dev", "-f")
    check quarBobPush.exitCode != 0
    check "423" in quarBobPush.output
    check "repo.quarantined" in quarBobPush.output
