import std/[atomics, httpclient, json, net, os, strutils, tables, tempfiles, unittest]

import mummy

import ../cli/[commitbase, data, stage]
import ../lib/[repopath, serializeinteractions]
import ../TYPEDEFS/indexObj
import ../server/[config, http_app, switches_schema]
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
    ifNoneMatch: string = ""): Response =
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
  if ifNoneMatch.len > 0:
    hdrs["If-None-Match"] = ifNoneMatch
  client.request(baseUrl & path, httpMethod = toHttpMethod(meth), body = body, headers = hdrs)

proc registerAccount(baseUrl, username, email,
    password: string): tuple[id: int64, cookie, csrf: string] =
  let resp = httpReq(baseUrl, "POST", "/api/v1/auth/register", $(%*{
    "username": username, "email": email, "password": password
  }))
  doAssert resp.code == Http201, "register failed: " & resp.body
  let js = parseJson(resp.body)
  (js["user"]["id"].getBiggestInt(), extractSessionCookie(resp), js["csrf_token"].getStr())

proc loginAccount(baseUrl, ident, password: string): tuple[cookie, csrf: string] =
  let resp = httpReq(baseUrl, "POST", "/api/v1/auth/login", $(%*{
    "username_or_email": ident, "password": password
  }))
  doAssert resp.code == Http200, "login failed: " & resp.body
  let js = parseJson(resp.body)
  (extractSessionCookie(resp), js["csrf_token"].getStr())

proc seedBareCommit(repoDir, branch, author, email, message: string,
    files: openArray[(string, string)]): string =
  let tmp = createTempDir("forrest-sw-seed-", "")
  defer: removeDir(tmp)
  var branches = return_branches_as_table(repoDir)
  let parentOid = branches.getOrDefault(branch, "")
  write_head(branch, repoDir)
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
  for (rel, content) in files:
    let tmpFile = tmp / "blob.dat"
    writeFile(tmpFile, content)
    let oid = data.hash_object(tmpFile, repoDir)
    let key = normalize_bare_repo_path(rel).key
    idx[key] = IndexEntry(oid: oid, action: actionAdd)
  serialize_and_write_index(idx, repoDir)
  stage.commit_staged(message, parents, baseSnap, repoDir,
    authorName = author, authorEmail = email, baseTreeOid = baseTree)

suite "switches schema validation":
  test "validates keys, colors, fonts, urls, ints, enums, and rejects CSS/HTML injection":
    check isValidSwitchKey("branding.site_title")
    check isValidSwitchKey("theme.bg_primary")
    check not isValidSwitchKey("Bad.Key")
    check not isValidSwitchKey("no_dot")
    check not isValidSwitchKey("a.b.c")
    check not isValidSwitchKey("theme.bg;evil")

    check isValidCssColor("#0f1419")
    check isValidCssColor("#AABBCC")
    check isValidCssColor("rgb(15, 20, 25)")
    check isValidCssColor("rgb(0,255,128)")
    check not isValidCssColor("#fff")
    check not isValidCssColor("#fff; body{display:none}")
    check not isValidCssColor("rgb(256, 0, 0)")
    check not isValidCssColor("rgb(0, 0, 0); } body { display: none; }")
    check not isValidCssColor("url(https://evil.test/x)")

    check isValidFontFamily("Inter, system-ui, sans-serif")
    check isValidFontFamily("\"JetBrains Mono\", monospace")
    check not isValidFontFamily("Inter; } body { display: none; }")
    check not isValidFontFamily("url(javascript:alert(1))")
    check not isValidFontFamily("expression(alert(1))")
    check not isValidFontFamily("Inter\nbody{color:red}")

    check isValidHelpUrl("")
    check isValidHelpUrl("https://docs.example.com/forrest")
    check isValidHelpUrl("/docs/help")
    check not isValidHelpUrl("javascript:alert(1)")
    check not isValidHelpUrl("//evil.example.com")
    check not isValidHelpUrl("https://example.com/\" onclick=1")

    check allSwitchDefs().len == 39

suite "switches live engine, CSS, feature gates, persistence, and audit":
  test "full switches lifecycle, validation, CSS ETag, feature enforcement, export/import, restart persistence, and reset":
    let dataDir = createTempDir("forrest-sw-web-", "")
    defer: removeDir(dataDir)

    var cfg = defaultConfig()
    cfg.dataDir = dataDir
    cfg.storeKind = "sqlite"
    cfg.secretKey = "switches-test-secret-key-at-least-32-bytes"
    cfg.rateLimitRpm = 0

    var srv = startTestServer(cfg)
    var srvRunning = true
    defer:
      if srvRunning:
        stopTestServer(srv)

    let admin = registerAccount(srv.baseUrl, "admin", "admin@example.com", "adminpass123")
    let modUser = registerAccount(srv.baseUrl, "moduser", "mod@example.com", "modpass12345")
    let bob = registerAccount(srv.baseUrl, "bob", "bob@example.com", "bobpass12345")

    # Promote moduser to moderator
    check httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/users/" & $modUser.id,
      $(%*{"role": "moderator"}), cookie = admin.cookie, csrf = admin.csrf).code == Http200

    # Create a public repo with a commit & README to test repo-level switches
    let repoResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos", $(%*{
      "name": "demo", "description": "Demo repo", "is_private": false
    }), cookie = admin.cookie, csrf = admin.csrf)
    check repoResp.code == Http201
    let diskPath = dataDir / "repos" / "admin" / "demo.Forrest"
    let commit1 = seedBareCommit(diskPath, "main", "Admin", "secret-admin@example.com", "Initial commit", [
      ("README.md", "# Demo Repo\nHello Forrest\n"),
      ("src/app.nim", "echo \"hello switches\"\n")
    ])
    check commit1.len == 64

    # 1. Public switches & CSS + ETag 304
    let pubSw = httpReq(srv.baseUrl, "GET", "/api/v1/switches")
    check pubSw.code == Http200
    let pubJs = parseJson(pubSw.body)
    check pubJs["switches"]["branding.site_title"].getStr() == "Forrest"
    check pubJs["switches"]["features.issues_enabled"].getBool()

    let css1 = httpReq(srv.baseUrl, "GET", "/assets/switches.css")
    check css1.code == Http200
    check "--bg-primary: #0f1419;" in css1.body
    check "--accent-color: #3fb950;" in css1.body
    let etag1 = css1.headers["etag"]
    check etag1.len > 0

    let css304 = httpReq(srv.baseUrl, "GET", "/assets/switches.css", ifNoneMatch = etag1)
    check css304.code == Http304

    # 2. Auth guards: anonymous (401), bob (403), moderator (403), non-admin PAT (403)
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/switches").code == Http401
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/switches", cookie = bob.cookie).code == Http403
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/switches", cookie = modUser.cookie).code == Http403
    check httpReq(srv.baseUrl, "GET", "/admin/switches", cookie = modUser.cookie).code == Http403

    let patNoAdm = httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens", $(%*{
      "name": "readonly", "scopes": ["repo:read"], "expires_days": 0
    }), cookie = admin.cookie, csrf = admin.csrf)
    let rawNoAdm = parseJson(patNoAdm.body)["token"].getStr()
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/switches", bearer = rawNoAdm).code == Http403

    # Admin GET /api/v1/admin/switches and /admin/switches HTML
    let admGet = httpReq(srv.baseUrl, "GET", "/api/v1/admin/switches", cookie = admin.cookie)
    check admGet.code == Http200
    let admJs = parseJson(admGet.body)
    check admJs["categories"].len == 4
    check admJs["switches"].len == 39

    let admHtml = httpReq(srv.baseUrl, "GET", "/admin/switches", cookie = admin.cookie)
    check admHtml.code == Http200
    check "sw-preview-canvas" in admHtml.body
    check "/assets/js/switches.js" in admHtml.body

    # 3. Injection & invalid value rejection (400 switch.invalid_value), atomic rollback
    let badCss = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/switches", $(%*{
      "updates": {
        "branding.site_title": "ShouldNotApply",
        "theme.bg_primary": "#fff; body{display:none}"
      }
    }), cookie = admin.cookie, csrf = admin.csrf)
    check badCss.code == Http400
    check parseJson(badCss.body)["error"]["code"].getStr() == "switch.invalid_value"
    # Verify atomic rollback: site_title did not change
    check parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/switches").body)["switches"]["branding.site_title"].getStr() == "Forrest"

    let badFont = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/switches", $(%*{
      "updates": {"theme.font_sans": "Arial; url(https://evil.test)"}
    }), cookie = admin.cookie, csrf = admin.csrf)
    check badFont.code == Http400
    check parseJson(badFont.body)["error"]["code"].getStr() == "switch.invalid_value"

    let badInt = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/switches", $(%*{
      "updates": {"theme.radius_px": 999}
    }), cookie = admin.cookie, csrf = admin.csrf)
    check badInt.code == Http400

    let badBool = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/switches", $(%*{
      "updates": {"features.issues_enabled": "yes"}
    }), cookie = admin.cookie, csrf = admin.csrf)
    check badBool.code == Http400

    let badUrl = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/switches", $(%*{
      "updates": {"branding.help_url": "javascript:alert(1)"}
    }), cookie = admin.cookie, csrf = admin.csrf)
    check badUrl.code == Http400

    let badKey = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/switches", $(%*{
      "updates": {"unknown.switch": true}
    }), cookie = admin.cookie, csrf = admin.csrf)
    check badKey.code == Http400

    # 4. Apply valid branding, theme, feature, and UI updates live
    let updResp = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/switches", $(%*{
      "updates": {
        "branding.site_title": "Acme <Forrest>",
        "branding.navbar_badge": "INTERNAL",
        "branding.hero_heading": "Engineering Hub",
        "branding.hero_subtitle": "All company repositories",
        "branding.announcement_enabled": true,
        "branding.announcement_level": "warning",
        "branding.announcement_text": "Maintenance <script>alert(1)</script> window",
        "branding.footer_text": "Acme Corp VCS",
        "branding.help_url": "https://docs.acme.test/vcs",
        "theme.color_scheme": "light",
        "theme.accent_color": "#0969da",
        "theme.bg_primary": "rgb(245, 247, 250)",
        "theme.radius_px": 4,
        "theme.density": "compact",
        "features.allow_registration": false,
        "features.allow_user_repo_creation": false,
        "features.allow_private_repos": false,
        "features.issues_enabled": false,
        "features.pulls_enabled": false,
        "features.enable_code_search": false,
        "features.allow_raw_download": false,
        "features.show_oid_timeline": false,
        "features.show_commit_emails": false,
        "ui.diff_style": "split",
        "ui.repo_page_size": 5,
        "ui.commit_page_size": 5,
        "ui.readme_auto_render": false,
        "ui.show_clone_helper": false
      }
    }), cookie = admin.cookie, csrf = admin.csrf)
    check updResp.code == Http200
    let updJs = parseJson(updResp.body)
    check updJs["revision"].getInt() == 2

    # Verify live /assets/switches.css updated with new ETag, color scheme, custom rgb, and compact density
    let css2 = httpReq(srv.baseUrl, "GET", "/assets/switches.css")
    check css2.code == Http200
    check css2.headers["etag"] != etag1
    check "color-scheme: light;" in css2.body
    check "--bg-primary: rgb(245, 247, 250);" in css2.body
    check "--bg-surface: #ffffff;" in css2.body
    check "--accent-color: #0969da;" in css2.body
    check "--radius-px: 4px;" in css2.body
    check "--density: compact;" in css2.body

    # Verify XSS-safe branding & banner in HTML pages
    let expHtml = httpReq(srv.baseUrl, "GET", "/explore")
    check expHtml.code == Http200
    check "Acme &lt;Forrest&gt;" in expHtml.body
    check "INTERNAL" in expHtml.body
    check "Engineering Hub" in expHtml.body
    check "site-banner-warning" in expHtml.body
    check "&lt;script&gt;alert(1)&lt;/script&gt;" in expHtml.body
    check "<script>alert(1)</script>" notin expHtml.body
    check "Acme Corp VCS" in expHtml.body
    check "https://docs.acme.test/vcs" in expHtml.body
    check "href=\"/register\"" notin expHtml.body

    # Verify feature gates in API & HTML
    let regBlocked = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register", $(%*{
      "username": "carol", "email": "carol@example.com", "password": "carolpass123"
    }))
    check regBlocked.code == Http403
    check parseJson(regBlocked.body)["error"]["code"].getStr() == "feature.disabled"
    check httpReq(srv.baseUrl, "GET", "/register").code == Http403

    # Non-admin repo creation blocked; private repo creation blocked even for admin
    let bobRepo = httpReq(srv.baseUrl, "POST", "/api/v1/repos", $(%*{
      "name": "bobrepo", "description": "", "is_private": false
    }), cookie = bob.cookie, csrf = bob.csrf)
    check bobRepo.code == Http403
    check parseJson(bobRepo.body)["error"]["code"].getStr() == "feature.disabled"

    let privBlocked = httpReq(srv.baseUrl, "POST", "/api/v1/repos", $(%*{
      "name": "secret", "description": "", "is_private": true
    }), cookie = admin.cookie, csrf = admin.csrf)
    check privBlocked.code == Http403
    check parseJson(privBlocked.body)["error"]["code"].getStr() == "feature.disabled"

    # Repo UI hides disabled tabs, clone helper, README, OID timeline, Raw, Search
    let treeHtml = httpReq(srv.baseUrl, "GET", "/admin/demo")
    check treeHtml.code == Http200
    check "/admin/demo/issues" notin treeHtml.body
    check "/admin/demo/pulls" notin treeHtml.body
    check "/admin/demo/search" notin treeHtml.body
    check "repo-clone-url" notin treeHtml.body
    check "readme-card" notin treeHtml.body
    check "oid-count-link" notin treeHtml.body

    let blobHtml = httpReq(srv.baseUrl, "GET", "/admin/demo/blob?ref=main&path=src/app.nim")
    check blobHtml.code == Http200
    check "OID Timeline" notin blobHtml.body
    check "/admin/demo/raw" notin blobHtml.body

    let blobApi = httpReq(srv.baseUrl, "GET", "/api/v1/repos/admin/demo/blob?ref=main&path=src/app.nim")
    check blobApi.code == Http200
    check parseJson(blobApi.body)["history"].len == 0

    # Commit detail defaults to split diff and hides commit author email
    let commitHtml = httpReq(srv.baseUrl, "GET", "/admin/demo/commits/" & commit1)
    check commitHtml.code == Http200
    check "data-diff-mode=\"split\"" in commitHtml.body
    check "secret-admin@example.com" notin commitHtml.body

    let commitApi = httpReq(srv.baseUrl, "GET", "/api/v1/repos/admin/demo/commits/" & commit1)
    check commitApi.code == Http200
    check parseJson(commitApi.body)["author_email"].getStr() == ""

    # Issues, Pulls, Grep, Raw APIs return 403 feature.disabled
    for blockedPath in [
      "/api/v1/repos/admin/demo/issues",
      "/api/v1/repos/admin/demo/pulls",
      "/api/v1/repos/admin/demo/compare?source=main&target=main",
      "/api/v1/repos/admin/demo/grep?ref=main&q=hello",
      "/api/v1/repos/admin/demo/raw?ref=main&path=src/app.nim"
    ]:
      let r = httpReq(srv.baseUrl, "GET", blockedPath)
      check r.code == Http403
      check parseJson(r.body)["error"]["code"].getStr() == "feature.disabled"

    # Explore & anonymous read gates
    check httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/switches", $(%*{
      "updates": {"features.explore_enabled": false, "features.allow_anonymous_read": false}
    }), cookie = admin.cookie, csrf = admin.csrf).code == Http200

    check httpReq(srv.baseUrl, "GET", "/explore", cookie = bob.cookie).code == Http403
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos").code == Http403
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/admin/demo").code == Http403
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos", cookie = bob.cookie).code == Http200
    # Health & public switches remain readable anonymously
    check httpReq(srv.baseUrl, "GET", "/healthz").code == Http200
    check httpReq(srv.baseUrl, "GET", "/api/v1/switches").code == Http200

    # Export JSON profile
    let expProf = httpReq(srv.baseUrl, "GET", "/api/v1/admin/switches/export", cookie = admin.cookie)
    check expProf.code == Http200
    let exportedJson = expProf.body
    check parseJson(exportedJson)["switches"]["branding.site_title"].getStr() == "Acme <Forrest>"

    # 5. Persistence across full server restart
    stopTestServer(srv)
    srvRunning = false
    srv = startTestServer(cfg)
    srvRunning = true

    let afterRestartSw = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/switches").body)
    check afterRestartSw["switches"]["branding.site_title"].getStr() == "Acme <Forrest>"
    check not afterRestartSw["switches"]["features.issues_enabled"].getBool()
    check afterRestartSw["switches"]["ui.diff_style"].getStr() == "split"
    check "--accent-color: #0969da;" in httpReq(srv.baseUrl, "GET", "/assets/switches.css").body
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/admin/demo/issues", cookie = admin.cookie).code == Http403

    # Re-login admin and test selective reset, reset all, and import
    let admin2 = loginAccount(srv.baseUrl, "admin", "adminpass123")
    let rstOne = httpReq(srv.baseUrl, "POST", "/api/v1/admin/switches/reset", $(%*{
      "keys": ["features.issues_enabled", "features.allow_anonymous_read"]
    }), cookie = admin2.cookie, csrf = admin2.csrf)
    check rstOne.code == Http200
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/admin/demo/issues").code == Http200

    let rstAll = httpReq(srv.baseUrl, "POST", "/api/v1/admin/switches/reset", $(%*{
      "keys": []
    }), cookie = admin2.cookie, csrf = admin2.csrf)
    check rstAll.code == Http200
    check parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/switches").body)["switches"]["branding.site_title"].getStr() == "Forrest"
    check "--bg-primary: #0f1419;" in httpReq(srv.baseUrl, "GET", "/assets/switches.css").body

    # Import exported profile back
    let impResp = httpReq(srv.baseUrl, "POST", "/api/v1/admin/switches/import", exportedJson,
      cookie = admin2.cookie, csrf = admin2.csrf)
    check impResp.code == Http200
    check parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/switches").body)["switches"]["branding.site_title"].getStr() == "Acme <Forrest>"

    # Verify audit_logs recorded update, reset, and import events
    let auditResp = httpReq(srv.baseUrl, "GET", "/api/v1/admin/audit?action=admin.switches",
      cookie = admin2.cookie)
    check auditResp.code == Http200
    let auditJs = parseJson(auditResp.body)
    var actions: seq[string] = @[]
    for item in auditJs["items"]:
      actions.add(item["action"].getStr())
    check "admin.switches.update" in actions
    check "admin.switches.reset" in actions
    check "admin.switches.import" in actions
