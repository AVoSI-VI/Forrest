import std/[atomics, httpclient, json, net, os, strutils, tempfiles, unittest]

import mummy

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
    cookie: string = "", csrf: string = "", bearer: string = "",
    extraHeaders: seq[(string, string)] = @[]): Response =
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
  for (k, v) in extraHeaders:
    hdrs[k] = v
  client.request(baseUrl & path, httpMethod = toHttpMethod(meth), body = body, headers = hdrs)

suite "web auth, tokens, repos, and security":
  test "full auth, csrf, pat, repo permissions, bare storage, and xss escaping (sqlite)":
    let tmpDir = createTempDir("forrest-web-test-", "")
    defer: removeDir(tmpDir)

    var cfg = defaultConfig()
    cfg.dataDir = tmpDir
    cfg.storeKind = "sqlite"
    cfg.secretKey = "0123456789abcdef0123456789abcdef0123456789"
    cfg.adminBootstrapToken = "boot-secret-once"
    cfg.rateLimitRpm = 0

    var srv = startTestServer(cfg)
    defer: stopTestServer(srv)

    # Health & static assets
    let health = httpReq(srv.baseUrl, "GET", "/healthz")
    check health.code == Http200
    let hj = parseJson(health.body)
    check hj["ok"].getBool()
    check hj["version"].getStr() == ForrestVersion

    let css = httpReq(srv.baseUrl, "GET", "/assets/css/base.css")
    check css.code == Http200
    check "--bg-primary" in css.body

    let js = httpReq(srv.baseUrl, "GET", "/assets/js/app.js")
    check js.code == Http200
    check "ForrestApp" in js.body

    let badAsset = httpReq(srv.baseUrl, "GET", "/assets/css/nonexistent.css")
    check badAsset.code == Http404

    # First user becomes admin automatically
    let regAlice = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"Alice","email":"alice@example.com","password":"correcthorse1"}""")
    check regAlice.code == Http201
    let aliceCookie = extractSessionCookie(regAlice)
    check aliceCookie.startsWith("forrest_session=")
    let aliceJson = parseJson(regAlice.body)
    check aliceJson["user"]["role"].getStr() == "admin"
    let aliceCsrf = aliceJson["csrf_token"].getStr()
    check aliceCsrf.len >= 32

    # Second user gets regular user role
    let regBob = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"Bob","email":"bob@example.com","password":"correcthorse2"}""")
    check regBob.code == Http201
    let bobCookie = extractSessionCookie(regBob)
    let bobJson = parseJson(regBob.body)
    check bobJson["user"]["role"].getStr() == "user"
    let bobCsrf = bobJson["csrf_token"].getStr()

    # Third user uses one-time bootstrap token -> admin
    let regCarol = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"Carol","email":"carol@example.com","password":"correcthorse3","bootstrap_token":"boot-secret-once"}""")
    check regCarol.code == Http201
    let carolCookie = extractSessionCookie(regCarol)
    check parseJson(regCarol.body)["user"]["role"].getStr() == "admin"

    # Fourth user reusing bootstrap token -> regular user
    let regDave = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"Dave","email":"dave@example.com","password":"correcthorse4","bootstrap_token":"boot-secret-once"}""")
    check regDave.code == Http201
    check parseJson(regDave.body)["user"]["role"].getStr() == "user"

    # Validation & duplicates
    let badUser = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"-bad","email":"x@example.com","password":"correcthorse1"}""")
    check badUser.code == Http400
    check parseJson(badUser.body)["error"]["code"].getStr() == "input.invalid"

    let shortPw = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"eve","email":"eve@example.com","password":"short"}""")
    check shortPw.code == Http400

    let dupUser = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"alice","email":"other@example.com","password":"correcthorse1"}""")
    check dupUser.code == Http409
    check parseJson(dupUser.body)["error"]["code"].getStr() == "user.exists"

    # Login by email and invalid password refusal
    let badLogin = httpReq(srv.baseUrl, "POST", "/api/v1/auth/login",
      """{"username_or_email":"alice@example.com","password":"wrongpassword"}""")
    check badLogin.code == Http401
    check parseJson(badLogin.body)["error"]["code"].getStr() == "auth.invalid"

    let emailLogin = httpReq(srv.baseUrl, "POST", "/api/v1/auth/login",
      """{"username_or_email":"alice@example.com","password":"correcthorse1"}""")
    check emailLogin.code == Http200

    # CSRF refusal on cookie mutation
    let noCsrf = httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"pub-repo","description":"hello","is_private":false}""",
      cookie = aliceCookie)
    check noCsrf.code == Http403
    check parseJson(noCsrf.body)["error"]["code"].getStr() == "auth.csrf_invalid"

    let badCsrf = httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"pub-repo","description":"hello","is_private":false}""",
      cookie = aliceCookie, csrf = "wrong-token")
    check badCsrf.code == Http403

    # Create public repo with XSS payload in description and private repo
    let createPub = httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"pub-repo","description":"<script>alert(1)</script> safe","is_private":false}""",
      cookie = aliceCookie, csrf = aliceCsrf)
    check createPub.code == Http201
    check dirExists(tmpDir / "repos" / "alice" / "pub-repo.Forrest")
    check fileExists(tmpDir / "repos" / "alice" / "pub-repo.Forrest" / "bare")
    check fileExists(tmpDir / "repos" / "alice" / "pub-repo.Forrest" / "HEAD")

    let createPriv = httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"secret-repo","description":"top secret","is_private":true}""",
      cookie = aliceCookie, csrf = aliceCsrf)
    check createPriv.code == Http201
    check dirExists(tmpDir / "repos" / "alice" / "secret-repo.Forrest")

    # Duplicate repo conflict
    let dupRepo = httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"PUB-REPO","description":"","is_private":false}""",
      cookie = aliceCookie, csrf = aliceCsrf)
    check dupRepo.code == Http409
    check parseJson(dupRepo.body)["error"]["code"].getStr() == "repo.exists"

    # Private repo access control
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/secret-repo").code == Http404
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/secret-repo", cookie = bobCookie).code == Http404
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/secret-repo", cookie = aliceCookie).code == Http200
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/secret-repo", cookie = carolCookie).code == Http200

    # List visibility filtering
    let anonList = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos").body)
    check anonList["total"].getInt() == 1
    let bobListBefore = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos", cookie = bobCookie).body)
    check bobListBefore["total"].getInt() == 1

    # Add Bob as read collaborator -> gains read, still cannot PATCH
    let addCollab = httpReq(srv.baseUrl, "PUT", "/api/v1/repos/alice/secret-repo/collaborators/bob",
      """{"permission":"read"}""", cookie = aliceCookie, csrf = aliceCsrf)
    check addCollab.code == Http200
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/secret-repo", cookie = bobCookie).code == Http200
    let bobListAfter = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos", cookie = bobCookie).body)
    check bobListAfter["total"].getInt() == 2

    let bobPatch = httpReq(srv.baseUrl, "PATCH", "/api/v1/repos/alice/secret-repo",
      """{"description":"hijack"}""", cookie = bobCookie, csrf = bobCsrf)
    check bobPatch.code == Http403
    check parseJson(bobPatch.body)["error"]["code"].getStr() == "auth.forbidden"

    # Remove Bob collaborator -> loses access
    let delCollab = httpReq(srv.baseUrl, "DELETE", "/api/v1/repos/alice/secret-repo/collaborators/bob",
      cookie = aliceCookie, csrf = aliceCsrf)
    check delCollab.code == Http204
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/secret-repo", cookie = bobCookie).code == Http404

    # Personal Access Token (Bearer fpat_...) skips CSRF & enforces scopes
    let mkWriteTok = httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
      """{"name":"cli-write","scopes":["repo:read","repo:write"],"expires_days":30}""",
      cookie = aliceCookie, csrf = aliceCsrf)
    check mkWriteTok.code == Http201
    let tokJson = parseJson(mkWriteTok.body)
    let rawPat = tokJson["token"].getStr()
    let tokId = tokJson["id"].getInt()
    check rawPat.startsWith("fpat_")

    let meViaPat = httpReq(srv.baseUrl, "GET", "/api/v1/auth/me", bearer = rawPat)
    check meViaPat.code == Http200
    check parseJson(meViaPat.body)["user"]["username"].getStr() == "Alice"

    let createViaPat = httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"pat-repo","description":"via token","is_private":false}""",
      bearer = rawPat)
    check createViaPat.code == Http201

    let mkReadTok = httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
      """{"name":"cli-read","scopes":["repo:read"],"expires_days":0}""",
      cookie = aliceCookie, csrf = aliceCsrf)
    check mkReadTok.code == Http201
    let readPat = parseJson(mkReadTok.body)["token"].getStr()
    let readCreateFail = httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"nope","description":"","is_private":false}""",
      bearer = readPat)
    check readCreateFail.code == Http403

    let delTok = httpReq(srv.baseUrl, "DELETE", "/api/v1/auth/tokens/" & $tokId,
      cookie = aliceCookie, csrf = aliceCsrf)
    check delTok.code == Http204
    check httpReq(srv.baseUrl, "GET", "/api/v1/auth/me", bearer = rawPat).code == Http401

    # PATCH default branch & description
    let patchPub = httpReq(srv.baseUrl, "PATCH", "/api/v1/repos/alice/pub-repo",
      """{"default_branch":"trunk"}""", cookie = aliceCookie, csrf = aliceCsrf)
    check patchPub.code == Http200
    check parseJson(patchPub.body)["default_branch"].getStr() == "trunk"
    check readFile(tmpDir / "repos" / "alice" / "pub-repo.Forrest" / "HEAD").strip() == "trunk"

    # HTML rendering strictly escapes XSS payload in description
    let exploreHtml = httpReq(srv.baseUrl, "GET", "/explore")
    check exploreHtml.code == Http200
    check "&lt;script&gt;alert(1)&lt;/script&gt;" in exploreHtml.body
    check "<script>alert(1)</script>" notin exploreHtml.body

    let repoHtml = httpReq(srv.baseUrl, "GET", "/Alice/pub-repo")
    check repoHtml.code == Http200
    check "&lt;script&gt;alert(1)&lt;/script&gt;" in repoHtml.body
    check "<script>alert(1)</script>" notin repoHtml.body

    # DELETE repo removes DB record and bare directory
    let delRepo = httpReq(srv.baseUrl, "DELETE", "/api/v1/repos/alice/secret-repo",
      cookie = aliceCookie, csrf = aliceCsrf)
    check delRepo.code == Http204
    check not dirExists(tmpDir / "repos" / "alice" / "secret-repo.Forrest")
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/secret-repo", cookie = aliceCookie).code == Http404

    # Logout invalidates session
    let logout = httpReq(srv.baseUrl, "POST", "/api/v1/auth/logout",
      cookie = aliceCookie, csrf = aliceCsrf)
    check logout.code == Http204
    check httpReq(srv.baseUrl, "GET", "/api/v1/auth/me", cookie = aliceCookie).code == Http401

  test "body size limit (413) and rate limit (429) on MemStore":
    let tmpDir = createTempDir("forrest-web-limits-", "")
    defer: removeDir(tmpDir)

    var cfg = defaultConfig()
    cfg.dataDir = tmpDir
    cfg.storeKind = "mem"
    cfg.secretKey = "mem-test-secret-key-0123456789abcdef"
    cfg.maxBodyBytes = 1024
    cfg.rateLimitRpm = 3

    var srv = startTestServer(cfg)
    defer: stopTestServer(srv)

    let huge = """{"username":"a","email":"a@b.c","password":"""" & repeat('x', 2000) & """"}"""
    let r1 = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register", huge)
    check r1.code == Http413
    check parseJson(r1.body)["error"]["code"].getStr() == "payload.too_large"

    discard httpReq(srv.baseUrl, "POST", "/api/v1/auth/login", """{"username_or_email":"x","password":"y"}""")
    discard httpReq(srv.baseUrl, "POST", "/api/v1/auth/login", """{"username_or_email":"x","password":"y"}""")
    let r4 = httpReq(srv.baseUrl, "POST", "/api/v1/auth/login", """{"username_or_email":"x","password":"y"}""")
    check r4.code == Http429
    check parseJson(r4.body)["error"]["code"].getStr() == "rate.limited"
