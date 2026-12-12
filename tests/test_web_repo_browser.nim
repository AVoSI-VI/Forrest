import std/[atomics, httpclient, json, net, os, strutils, tables, tempfiles, unittest, uri]

import mummy

import ../cli/[commitbase, data, stage, tagcmd]
import ../lib/[filehasher, repopath, serializeinteractions]
import ../TYPEDEFS/indexObj
import ../server/[config, http_app, middleware]
import ../server/store/store_iface

type
  ServerThreadArgs = object
    cfg: ServerConfig
    serverPtr: ptr Atomic[pointer]
    readyFlag: ptr Atomic[bool]

proc runServerThread(args: ServerThreadArgs) {.thread.} =
  let state = newAppState(args.cfg)
  let server = createHttpServer(state, workerThreads = 2)
  args.serverPtr[].store(cast[pointer](server), moRelease)
  args.readyFlag[].store(true, moRelease)
  try:
    server.serve(Port(args.cfg.listenPort), args.cfg.listenAddr)
  except CatchableError:
    discard
  state.store.closeStore()

proc pickFreePort(): int =
  let sock = newSocket()
  sock.bindAddr(Port(0), "127.0.0.1")
  let (_, p) = sock.getLocalAddr()
  sock.close()
  int(p)

type
  TestServerHandle = object
    serverPtr: ptr Atomic[pointer]
    readyFlag: ptr Atomic[bool]
    thread: Thread[ServerThreadArgs]
    baseUrl: string

proc startTestServer(cfg: var ServerConfig): TestServerHandle =
  cfg.listenAddr = "127.0.0.1"
  cfg.listenPort = pickFreePort()
  cfg.pbkdf2Iterations = 1000
  cfg.webDir = currentSourcePath.parentDir.parentDir / "web"
  result.serverPtr = cast[ptr Atomic[pointer]](allocShared0(sizeof(Atomic[pointer])))
  result.readyFlag = cast[ptr Atomic[bool]](allocShared0(sizeof(Atomic[bool])))
  result.baseUrl = "http://127.0.0.1:" & $cfg.listenPort
  createThread(result.thread, runServerThread, ServerThreadArgs(
    cfg: cfg, serverPtr: result.serverPtr, readyFlag: result.readyFlag
  ))
  while not result.readyFlag[].load(moAcquire):
    sleep(5)
  let srv = cast[Server](result.serverPtr[].load(moAcquire))
  srv.waitUntilReady(5.0)

proc stopTestServer(h: var TestServerHandle) =
  let srv = cast[Server](h.serverPtr[].load(moAcquire))
  if srv != nil:
    srv.close()
  joinThread(h.thread)
  deallocShared(h.serverPtr)
  deallocShared(h.readyFlag)

proc extractSessionCookie(resp: Response): string =
  if not resp.headers.hasKey("set-cookie"):
    return ""
  for raw in seq[string](resp.headers["set-cookie"]):
    for part in raw.split(';'):
      let t = part.strip()
      if t.startsWith("forrest_session="):
        return t
  ""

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
  let client = newHttpClient(timeout = 5000)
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

proc seedBareCommit(repoDir, branch, author, email, message: string,
    files: openArray[(string, string)], deletes: openArray[string] = @[]): string =
  ## Commits files directly into a bare `.Forrest` repo using core VCS modules.
  let tmp = createTempDir("forrest-seed-blob-", "")
  defer: removeDir(tmp)
  var branches = return_branches_as_table(repoDir)
  let parentOid = branches.getOrDefault(branch, "")
  write_head(branch, repoDir)
  if not branches.hasKey(branch):
    branches[branch] = parentOid
    serialize_and_write_branch(branches, repoDir)
  var baseSnap = initTable[string, seq[string]]()
  var baseTree = ""
  var parents: seq[string] = @[]
  if parentOid.len > 0:
    let pc = get_commit(parentOid, repoDir)
    baseTree = pc.treeOid
    if baseTree.len == 0:
      baseSnap = pc.commitContent
    parents.add(parentOid)

  var idx = initTable[string, IndexEntry]()
  for (relPath, content) in files:
    let tmpFile = tmp / "blob.dat"
    writeFile(tmpFile, content)
    let oid = data.hash_object(tmpFile, repoDir)
    let key = normalize_bare_repo_path(relPath).key
    idx[key] = IndexEntry(oid: oid, action: actionAdd)
  for relPath in deletes:
    let key = normalize_bare_repo_path(relPath).key
    idx[key] = IndexEntry(oid: "", action: actionDelete)
  serialize_and_write_index(idx, repoDir)
  result = stage.commit_staged(
    message, parents, baseSnap, repoDir,
    authorName = author, authorEmail = email, baseTreeOid = baseTree
  )

suite "web repository browser, diffs, blame, grep, and oid timeline":
  test "tree, blob, raw, oid timeline, commits, diffs, blame, grep, xss escaping, and private guards":
    let tmpDir = createTempDir("forrest-web-browser-", "")
    defer: removeDir(tmpDir)

    var cfg = defaultConfig()
    cfg.dataDir = tmpDir
    cfg.storeKind = "sqlite"
    cfg.secretKey = "0123456789abcdef0123456789abcdef0123456789"
    cfg.rateLimitRpm = 0

    var srv = startTestServer(cfg)
    defer: stopTestServer(srv)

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

    # Create public repo `demo` and private repo `secret`
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"demo","description":"Browser demo repo","is_private":false}""",
      cookie = aliceCookie, csrf = aliceCsrf).code == Http201
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"secret","description":"Private code","is_private":true}""",
      cookie = aliceCookie, csrf = aliceCsrf).code == Http201

    # Empty repo checks
    let emptyTree = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/tree")
    check emptyTree.code == Http200
    let emptyTreeJ = parseJson(emptyTree.body)
    check emptyTreeJ["empty"].getBool()
    check emptyTreeJ["entries"].len == 0
    check httpReq(srv.baseUrl, "GET", "/Alice/demo").code == Http200
    check "This repository is empty" in httpReq(srv.baseUrl, "GET", "/Alice/demo").body
    check httpReq(srv.baseUrl, "GET", "/assets/js/repo.js").code == Http200

    # Seed commits, branches (including slash in branch name), and lightweight + annotated tags
    let demoRepo = tmpDir / "repos" / "alice" / "demo.Forrest"
    let binPayload = "PNG\x00\x01\x02\x03BIN"
    let readmeText = "# Demo Repo\n\nSafe text with <script>alert(1)</script> and [bad](javascript:alert(2)) and [ok](https://example.com).\n"
    let appV1 = "echo \"hello\"\necho \"world\"\n"
    let appV2 = "echo \"hello\"\necho \"forrest\"\necho \"v2\"\n"
    let appV3 = "echo \"hello\"\necho \"forrest\"\necho \"feature-ui\"\n"
    let xssHtml = "<div><script>alert(\"xss\")</script></div>\n"

    let c1 = seedBareCommit(demoRepo, "main", "Ada", "ada@example.com", "Initial commit", [
      ("README.md", readmeText),
      ("src/app.nim", appV1),
      ("assets/logo.bin", binPayload)
    ])
    check is_oid_hex(c1)

    let c2 = seedBareCommit(demoRepo, "main", "Bea", "bea@example.com", "Update app and add xss sample\n\nDetailed commit body.", [
      ("src/app.nim", appV2),
      ("src/xss.html", xssHtml)
    ])
    check is_oid_hex(c2)

    check create_tag("v0.1", c1, "", repoDir = demoRepo).error.len == 0
    check create_tag("v0.2", c2, "Release v0.2", repoDir = demoRepo).error.len == 0

    # Branch `feature/ui` off c2
    var bTbl = return_branches_as_table(demoRepo)
    bTbl["feature/ui"] = c2
    serialize_and_write_branch(bTbl, demoRepo)
    let c3 = seedBareCommit(demoRepo, "feature/ui", "Cy", "cy@example.com", "Add feature notes", [
      ("src/app.nim", appV3),
      ("docs/notes.txt", "feature-only-marker\nsecond line\n")
    ])
    check is_oid_hex(c3)
    write_head("main", demoRepo)

    # Seed private repo too
    let secretRepo = tmpDir / "repos" / "alice" / "secret.Forrest"
    let sc1 = seedBareCommit(secretRepo, "main", "Ada", "ada@example.com", "Secret init", [
      ("vault.txt", "top-secret-token\n")
    ])
    check is_oid_hex(sc1)

    # 1. Tree traversal (root, subdir, tag, branch with '/')
    let rootTree = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/tree").body)
    check not rootTree["empty"].getBool()
    check rootTree["ref"].getStr() == "main"
    check rootTree["commit_oid"].getStr() == c2
    check rootTree["readme_name"].getStr() == "README.md"
    # Dirs sorted first (`assets`, `src`), then files (`README.md`)
    check rootTree["entries"].len == 3
    check rootTree["entries"][0]["name"].getStr() == "assets"
    check rootTree["entries"][0]["kind"].getStr() == "dir"
    check rootTree["entries"][1]["name"].getStr() == "src"
    check rootTree["entries"][1]["kind"].getStr() == "dir"
    check rootTree["entries"][2]["name"].getStr() == "README.md"
    check rootTree["entries"][2]["kind"].getStr() == "file"

    let srcTree = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/tree?path=src").body)
    check srcTree["entries"].len == 2
    check srcTree["entries"][0]["path"].getStr() == "src/app.nim"
    check srcTree["entries"][0]["oid_count"].getInt() == 2

    let tagTree = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/tree?ref=v0.1&path=src").body)
    check tagTree["commit_oid"].getStr() == c1
    check tagTree["entries"].len == 1
    check tagTree["entries"][0]["oid_count"].getInt() == 1

    let featTree = parseJson(httpReq(srv.baseUrl, "GET",
      "/api/v1/repos/alice/demo/tree?ref=" & encodeUrl("feature/ui", usePlus = false) & "&path=docs").body)
    check featTree["commit_oid"].getStr() == c3
    check featTree["entries"].len == 1
    check featTree["entries"][0]["name"].getStr() == "notes.txt"

    # 2. Path traversal and invalid path rejections (400 path.invalid)
    for badPath in ["../secret", "src/../../etc/passwd", "/etc/passwd", "C:/Windows/win.ini", ".Forrest/HEAD", ".git/config"]:
      let ep = encodeUrl(badPath, usePlus = false)
      let rTree = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/tree?path=" & ep)
      check rTree.code == Http400
      check parseJson(rTree.body)["error"]["code"].getStr() == "path.invalid"
      let rBlob = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/blob?path=" & ep)
      check rBlob.code == Http400
      check parseJson(rBlob.body)["error"]["code"].getStr() == "path.invalid"
      let rRaw = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/raw?path=" & ep)
      check rRaw.code == Http400
      let rBlame = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/blame?path=" & ep)
      check rBlame.code == Http400

    # Unknown ref and missing file -> 404
    let badRef = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/tree?ref=no-such-branch")
    check badRef.code == Http404
    check parseJson(badRef.body)["error"]["code"].getStr() == "ref.not_found"

    let badFile = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/blob?path=missing.txt")
    check badFile.code == Http404
    check parseJson(badFile.body)["error"]["code"].getStr() == "blob.not_found"

    # 3. Blob view + per-file OID timeline + historical OID lookup
    let blobResp = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/blob?path=src/app.nim")
    check blobResp.code == Http200
    let blobJ = parseJson(blobResp.body)
    check not blobJ["is_binary"].getBool()
    check blobJ["content"].getStr() == appV2
    check blobJ["history"].len == 2
    check blobJ["history"][0]["revision"].getInt() == 2
    check blobJ["history"][0]["author_name"].getStr() == "Bea"
    check blobJ["history"][1]["revision"].getInt() == 1
    check blobJ["history"][1]["author_name"].getStr() == "Ada"

    let oldOid = blobJ["history"][1]["oid"].getStr()
    let oldBlobJ = parseJson(httpReq(srv.baseUrl, "GET",
      "/api/v1/repos/alice/demo/blob?path=src/app.nim&oid=" & oldOid).body)
    check oldBlobJ["oid"].getStr() == oldOid
    check oldBlobJ["content"].getStr() == appV1

    # Foreign OID not in file's history -> 404
    let logoOid = hash_contents_for_OID(binPayload)
    check httpReq(srv.baseUrl, "GET",
      "/api/v1/repos/alice/demo/blob?path=src/app.nim&oid=" & logoOid).code == Http404

    # 4. Binary blob & raw download safety headers
    let binBlobJ = parseJson(httpReq(srv.baseUrl, "GET",
      "/api/v1/repos/alice/demo/blob?path=assets/logo.bin").body)
    check binBlobJ["is_binary"].getBool()
    check binBlobJ["content"].getStr() == ""
    check binBlobJ["size"].getInt() == binPayload.len

    let rawBin = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/raw?path=assets/logo.bin")
    check rawBin.code == Http200
    check rawBin.body == binPayload
    check "application/octet-stream" in $rawBin.headers["content-type"]
    check ($rawBin.headers["content-disposition"]).startsWith("inline")

    let rawXss = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/raw?path=src/xss.html")
    check rawXss.code == Http200
    check rawXss.body == xssHtml
    check "text/plain" in $rawXss.headers["content-type"]
    check "sandbox" in $rawXss.headers["content-security-policy"]
    check $rawXss.headers["x-content-type-options"] == "nosniff"

    # 5. Commits list, path filter, pagination, and commit detail diffs
    let commitsJ = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/commits?limit=1&offset=0").body)
    check commitsJ["items"].len == 1
    check commitsJ["items"][0]["oid"].getStr() == c2
    check commitsJ["has_more"].getBool()

    let commitsPage2 = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/commits?limit=1&offset=1").body)
    check commitsPage2["items"].len == 1
    check commitsPage2["items"][0]["oid"].getStr() == c1
    check not commitsPage2["has_more"].getBool()

    let detailJ = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/commits/" & c2[0 .. 7]).body)
    check detailJ["oid"].getStr() == c2
    check detailJ["files_changed"].getInt() == 2
    check detailJ["additions"].getInt() == 3
    check detailJ["deletions"].getInt() == 1
    check detailJ["files"][0]["path"].getStr() == "src/app.nim"
    check detailJ["files"][0]["status"].getStr() == "modified"
    check "+echo \"forrest\"" in detailJ["files"][0]["patch"].getStr()
    check detailJ["files"][1]["path"].getStr() == "src/xss.html"
    check detailJ["files"][1]["status"].getStr() == "added"

    # 6. Blame (text and binary)
    let blameJ = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/blame?path=src/app.nim").body)
    check not blameJ["is_binary"].getBool()
    check blameJ["lines"].len == 3
    check blameJ["lines"][0]["author_name"].getStr() == "Ada"
    check blameJ["lines"][0]["commit_oid"].getStr() == c1
    check blameJ["lines"][1]["author_name"].getStr() == "Bea"
    check blameJ["lines"][1]["commit_oid"].getStr() == c2

    let binBlameJ = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/blame?path=assets/logo.bin").body)
    check binBlameJ["is_binary"].getBool()
    check binBlameJ["lines"].len == 0

    # 7. Grep (ref-scoped, regex, case-insensitive, invalid pattern)
    let grepMain = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/grep?q=feature-only-marker").body)
    check grepMain["matches"].len == 0

    let grepFeat = parseJson(httpReq(srv.baseUrl, "GET",
      "/api/v1/repos/alice/demo/grep?ref=" & encodeUrl("feature/ui", usePlus = false) & "&q=feature-only-marker").body)
    check grepFeat["matches"].len == 1
    check grepFeat["matches"][0]["path"].getStr() == "docs/notes.txt"
    check grepFeat["matches"][0]["line_no"].getInt() == 1

    let grepCase = parseJson(httpReq(srv.baseUrl, "GET",
      "/api/v1/repos/alice/demo/grep?q=FORREST&ignore_case=1&path=src").body)
    check grepCase["matches"].len == 1
    check grepCase["matches"][0]["path"].getStr() == "src/app.nim"

    let badRegex = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/grep?q=" & encodeUrl("[unterminated", usePlus = false))
    check badRegex.code == Http400
    check parseJson(badRegex.body)["error"]["code"].getStr() == "input.invalid"

    # 8. HTML pages & strict XSS escaping
    let treeHtml = httpReq(srv.baseUrl, "GET", "/Alice/demo")
    check treeHtml.code == Http200
    check "README.md" in treeHtml.body
    check "&lt;script&gt;alert(1)&lt;/script&gt;" in treeHtml.body
    check "<script>alert(1)</script>" notin treeHtml.body
    check "javascript:alert(2)" notin treeHtml.body or "href=\"javascript:" notin treeHtml.body
    check "https://example.com" in treeHtml.body

    let blobHtml = httpReq(srv.baseUrl, "GET", "/Alice/demo/blob?path=src/xss.html")
    check blobHtml.code == Http200
    check "id=\"L1\"" in blobHtml.body
    check "&lt;script&gt;alert(&quot;xss&quot;)&lt;/script&gt;" in blobHtml.body
    check "<script>alert(\"xss\")</script>" notin blobHtml.body

    let blameHtml = httpReq(srv.baseUrl, "GET", "/Alice/demo/blob?path=src/app.nim&tab=blame")
    check blameHtml.code == Http200
    check "Ada" in blameHtml.body
    check "Bea" in blameHtml.body

    let histHtml = httpReq(srv.baseUrl, "GET", "/Alice/demo/blob?path=src/app.nim&tab=history")
    check histHtml.code == Http200
    check "OID Timeline" in histHtml.body
    check oldOid[0 .. 7] in histHtml.body

    let diffSplitHtml = httpReq(srv.baseUrl, "GET", "/Alice/demo/commits/" & c2 & "?diff=split")
    check diffSplitHtml.code == Http200
    check "diff-split" in diffSplitHtml.body
    check "diff-unified" in diffSplitHtml.body
    check "&lt;script&gt;alert(&quot;xss&quot;)&lt;/script&gt;" in diffSplitHtml.body
    check "<script>alert(\"xss\")</script>" notin diffSplitHtml.body

    let refsHtml = httpReq(srv.baseUrl, "GET", "/Alice/demo/branches")
    check refsHtml.code == Http200
    check "feature/ui" in refsHtml.body
    check "v0.1" in refsHtml.body
    check "v0.2" in refsHtml.body
    check "Release v0.2" in refsHtml.body

    let searchHtml = httpReq(srv.baseUrl, "GET",
      "/Alice/demo/search?ref=" & encodeUrl("feature/ui", usePlus = false) & "&q=feature-only-marker")
    check searchHtml.code == Http200
    check "docs/notes.txt" in searchHtml.body

    # 9. Private repository guards across every code-browsing endpoint
    for ep in [
      "/api/v1/repos/alice/secret/tree",
      "/api/v1/repos/alice/secret/blob?path=vault.txt",
      "/api/v1/repos/alice/secret/raw?path=vault.txt",
      "/api/v1/repos/alice/secret/commits",
      "/api/v1/repos/alice/secret/commits/" & sc1,
      "/api/v1/repos/alice/secret/blame?path=vault.txt",
      "/api/v1/repos/alice/secret/grep?q=secret",
      "/Alice/secret",
      "/Alice/secret/blob?path=vault.txt",
      "/Alice/secret/raw?path=vault.txt"
    ]:
      check httpReq(srv.baseUrl, "GET", ep).code == Http404
      check httpReq(srv.baseUrl, "GET", ep, cookie = bobCookie).code == Http404
      check httpReq(srv.baseUrl, "GET", ep, cookie = aliceCookie).code == Http200

    # Grant Bob read access -> Bob can read private repo code endpoints
    check httpReq(srv.baseUrl, "PUT", "/api/v1/repos/alice/secret/collaborators/bob",
      """{"permission":"read"}""", cookie = aliceCookie, csrf = aliceCsrf).code == Http200
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/secret/blob?path=vault.txt",
      cookie = bobCookie).code == Http200
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/secret/raw?path=vault.txt",
      cookie = bobCookie).body == "top-secret-token\n"

    # PAT scope enforcement on private repo reads
    let writeOnlyTok = parseJson(httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
      """{"name":"write-only","scopes":["repo:write"],"expires_days":1}""",
      cookie = aliceCookie, csrf = aliceCsrf).body)["token"].getStr()
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/secret/tree",
      bearer = writeOnlyTok).code == Http403

    let readTok = parseJson(httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
      """{"name":"read-ok","scopes":["repo:read"],"expires_days":1}""",
      cookie = aliceCookie, csrf = aliceCsrf).body)["token"].getStr()
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/secret/tree",
      bearer = readTok).code == Http200
