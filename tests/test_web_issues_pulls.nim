import std/[atomics, httpclient, json, net, os, strutils, tables, tempfiles, unittest, uri]

import mummy, tiny_sqlite

import ../cli/[commitbase, data, stage]
import ../lib/[repopath, serializeinteractions, treestore]
import ../TYPEDEFS/indexObj
import ../server/[config, http_app]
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
    files: openArray[(string, string)], baseBranch: string = ""): string =
  let tmp = createTempDir("forrest-pr-seed-", "")
  defer: removeDir(tmp)
  var branches = return_branches_as_table(repoDir)
  var parentOid = branches.getOrDefault(branch, "")
  if parentOid.len == 0 and baseBranch.len > 0:
    parentOid = branches.getOrDefault(baseBranch, "")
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
  for (relPath, content) in files:
    let tmpFile = tmp / "blob.dat"
    writeFile(tmpFile, content)
    let oid = data.hash_object(tmpFile, repoDir)
    let key = normalize_bare_repo_path(relPath).key
    idx[key] = IndexEntry(oid: oid, action: actionAdd)
  serialize_and_write_index(idx, repoDir)
  result = stage.commit_staged(message, parents, baseSnap, repoDir,
    authorName = author, authorEmail = email, baseTreeOid = baseTree)

suite "web issues and pull requests (merge requests)":
  test "issue lifecycle, filters, comments, locking, RBAC, XSS escaping, and private repo isolation":
    let tmpDir = createTempDir("forrest-web-issues-", "")
    defer: removeDir(tmpDir)

    var cfg = defaultConfig()
    cfg.dataDir = tmpDir
    cfg.storeKind = "sqlite"
    cfg.secretKey = "0123456789abcdef0123456789abcdef0123456789"
    cfg.rateLimitRpm = 0

    var srv = startTestServer(cfg)
    defer: stopTestServer(srv)

    # Register Alice (admin / repo owner), Bob (author), Carol (outsider)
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

    let regCarol = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"Carol","email":"carol@example.com","password":"correcthorse3"}""")
    check regCarol.code == Http201
    let carolCookie = extractSessionCookie(regCarol)
    let carolCsrf = parseJson(regCarol.body)["csrf_token"].getStr()

    check httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"demo","description":"Collab demo","is_private":false}""",
      cookie = aliceCookie, csrf = aliceCsrf).code == Http201
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"secret","description":"Private","is_private":true}""",
      cookie = aliceCookie, csrf = aliceCsrf).code == Http201

    # Unauthenticated create -> 401; missing CSRF -> 403
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/demo/issues",
      """{"title":"No auth","body":""}""").code == Http401
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/demo/issues",
      """{"title":"No csrf","body":""}""", cookie = bobCookie).code == Http403

    # Validation: blank title -> 400
    let badIss = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/demo/issues",
      """{"title":"   ","body":"hi"}""", cookie = bobCookie, csrf = bobCsrf)
    check badIss.code == Http400
    check parseJson(badIss.body)["error"]["code"].getStr() == "input.invalid"

    # Bob opens issue #1 with XSS payload and labels
    let create1 = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/demo/issues",
      """{"title":"Fix <script>alert(1)</script> bug","body":"Details with <img src=x onerror=alert(2)>","labels":["bug","UI","bug"]}""",
      cookie = bobCookie, csrf = bobCsrf)
    check create1.code == Http201
    let i1 = parseJson(create1.body)
    check i1["number"].getInt() == 1
    check i1["author"].getStr() == "Bob"
    check i1["state"].getStr() == "open"
    check i1["labels"].len == 2

    # Alice opens issue #2
    let create2 = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/demo/issues",
      """{"title":"Write docs","body":"Add setup guide","labels":["docs"]}""",
      cookie = aliceCookie, csrf = aliceCsrf)
    check create2.code == Http201
    check parseJson(create2.body)["number"].getInt() == 2

    # Filter by label and search query
    let bugList = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/issues?label=ui").body)
    check bugList["total"].getInt() == 1
    check bugList["items"][0]["number"].getInt() == 1

    let qList = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/issues?q=setup").body)
    check qList["total"].getInt() == 1
    check qList["items"][0]["number"].getInt() == 2

    # Carol posts a comment on issue #1
    let c1 = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/demo/issues/1/comments",
      """{"body":"Confirming <script>bad()</script>"}""",
      cookie = carolCookie, csrf = carolCsrf)
    check c1.code == Http201
    check parseJson(c1.body)["author"].getStr() == "Carol"

    let detail1 = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/issues/1").body)
    check detail1["comment_count"].getInt() == 1
    check detail1["comments"].len == 1

    # RBAC: Carol cannot edit Bob's issue; Bob cannot lock; Alice CAN lock
    check httpReq(srv.baseUrl, "PATCH", "/api/v1/repos/alice/demo/issues/1",
      """{"state":"closed"}""", cookie = carolCookie, csrf = carolCsrf).code == Http403
    check httpReq(srv.baseUrl, "PATCH", "/api/v1/repos/alice/demo/issues/1",
      """{"is_locked":true}""", cookie = bobCookie, csrf = bobCsrf).code == Http403
    # Bob (author) CAN close his own unlocked issue
    let closedByBob = httpReq(srv.baseUrl, "PATCH", "/api/v1/repos/alice/demo/issues/1",
      """{"state":"closed"}""", cookie = bobCookie, csrf = bobCsrf)
    check closedByBob.code == Http200
    check parseJson(closedByBob.body)["state"].getStr() == "closed"

    # State filtering
    check parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/issues?state=closed").body)["total"].getInt() == 1
    check parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/demo/issues?state=open").body)["total"].getInt() == 1

    # Alice locks issue #1 -> comments and author edits return 423 thread.locked
    let locked = httpReq(srv.baseUrl, "PATCH", "/api/v1/repos/alice/demo/issues/1",
      """{"is_locked":true}""", cookie = aliceCookie, csrf = aliceCsrf)
    check locked.code == Http200
    check parseJson(locked.body)["is_locked"].getBool()

    let lockedComment = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/demo/issues/1/comments",
      """{"body":"Should be rejected"}""", cookie = carolCookie, csrf = carolCsrf)
    check lockedComment.code == Http423
    check parseJson(lockedComment.body)["error"]["code"].getStr() == "thread.locked"

    let lockedAuthorEdit = httpReq(srv.baseUrl, "PATCH", "/api/v1/repos/alice/demo/issues/1",
      """{"state":"open"}""", cookie = bobCookie, csrf = bobCsrf)
    check lockedAuthorEdit.code == Http423

    # Unlocking restores commenting
    check httpReq(srv.baseUrl, "PATCH", "/api/v1/repos/alice/demo/issues/1",
      """{"is_locked":false}""", cookie = aliceCookie, csrf = aliceCsrf).code == Http200
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/demo/issues/1/comments",
      """{"body":"Unlocked now"}""", cookie = bobCookie, csrf = bobCsrf).code == Http201

    # HTML rendering & XSS escaping
    let issListHtml = httpReq(srv.baseUrl, "GET", "/Alice/demo/issues?state=all")
    check issListHtml.code == Http200
    check "&lt;script&gt;alert(1)&lt;/script&gt;" in issListHtml.body
    check "<script>alert(1)</script>" notin issListHtml.body

    let issDetailHtml = httpReq(srv.baseUrl, "GET", "/Alice/demo/issues/1")
    check issDetailHtml.code == Http200
    check "&lt;script&gt;bad()&lt;/script&gt;" in issDetailHtml.body
    check "<script>bad()</script>" notin issDetailHtml.body
    check "<img src=x" notin issDetailHtml.body
    check httpReq(srv.baseUrl, "GET", "/assets/js/collab.js").code == Http200

    # Private repo isolation -> 404 to Bob
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/secret/issues", cookie = bobCookie).code == Http404
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/secret/issues",
      """{"title":"Sneak","body":""}""", cookie = bobCookie, csrf = bobCsrf).code == Http404

  test "pull request diff preview, clean 3-way merge, fast-forward merge, conflicts, and archived guards":
    let tmpDir = createTempDir("forrest-web-pulls-", "")
    defer: removeDir(tmpDir)

    var cfg = defaultConfig()
    cfg.dataDir = tmpDir
    cfg.storeKind = "sqlite"
    cfg.secretKey = "0123456789abcdef0123456789abcdef0123456789"
    cfg.rateLimitRpm = 0

    var srv = startTestServer(cfg)
    defer: stopTestServer(srv)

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

    check httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"app","description":"PR demo","is_private":false}""",
      cookie = aliceCookie, csrf = aliceCsrf).code == Http201

    let repoDisk = tmpDir / "repos" / "alice" / "app.Forrest"
    let c1 = seedBareCommit(repoDisk, "main", "Alice", "alice@example.com", "Initial commit", [
      ("README.md", "# App\n"),
      ("src/app.nim", "echo \"v1\"\n")
    ])
    check is_oid_hex(c1)

    # Diverged branches off c1 before main moves to c2
    let cleanFeatOid = seedBareCommit(repoDisk, "feat/clean", "Bob", "bob@example.com", "Add helper module", [
      ("src/helper.nim", "proc greet*(): string = \"hi\"\n")
    ], baseBranch = "main")
    check is_oid_hex(cleanFeatOid)

    let conflictFeatOid = seedBareCommit(repoDisk, "feat/conflict", "Bob", "bob@example.com", "Conflict edit to app.nim", [
      ("src/app.nim", "echo \"from-branch\"\n")
    ], baseBranch = "main")
    check is_oid_hex(conflictFeatOid)

    # Advance main to c2 touching src/app.nim (so feat/clean merges cleanly via 3-way, feat/conflict conflicts!)
    let c2 = seedBareCommit(repoDisk, "main", "Alice", "alice@example.com", "Update app.nim on main", [
      ("src/app.nim", "echo \"from-main\"\n")
    ])
    check is_oid_hex(c2)

    # Branch comparison endpoint
    let cmpClean = parseJson(httpReq(srv.baseUrl, "GET",
      "/api/v1/repos/alice/app/compare?source=" & encodeUrl("feat/clean", usePlus = false) & "&target=main").body)
    check cmpClean["mergeable"].getBool()
    check cmpClean["merge_strategy"].getStr() == "merge-commit"
    check cmpClean["commits"].len == 1
    check cmpClean["files_changed"].getInt() == 1
    check cmpClean["files"][0]["path"].getStr() == "src/helper.nim"

    let cmpConflict = parseJson(httpReq(srv.baseUrl, "GET",
      "/api/v1/repos/alice/app/compare?source=" & encodeUrl("feat/conflict", usePlus = false) & "&target=main").body)
    check not cmpConflict["mergeable"].getBool()
    check cmpConflict["merge_strategy"].getStr() == "conflict"
    check cmpConflict["conflicts"].len == 1
    check cmpConflict["conflicts"][0].getStr() == "src/app.nim"

    # Invalid PR creation guards
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls",
      """{"title":"Same","body":"","source_branch":"main","target_branch":"main"}""",
      cookie = bobCookie, csrf = bobCsrf).code == Http400
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls",
      """{"title":"Missing","body":"","source_branch":"no-branch","target_branch":"main"}""",
      cookie = bobCookie, csrf = bobCsrf).code == Http404

    # Open PR #1 (clean 3-way) and PR #2 (conflicting)
    let pr1Resp = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls",
      """{"title":"Add helper <script>x</script>","body":"Clean PR","source_branch":"feat/clean","target_branch":"main"}""",
      cookie = bobCookie, csrf = bobCsrf)
    check pr1Resp.code == Http201
    check parseJson(pr1Resp.body)["number"].getInt() == 1

    let pr2Resp = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls",
      """{"title":"Conflicting app edit","body":"Will conflict","source_branch":"feat/conflict","target_branch":"main"}""",
      cookie = bobCookie, csrf = bobCsrf)
    check pr2Resp.code == Http201
    check parseJson(pr2Resp.body)["number"].getInt() == 2

    # PR comments (general + inline + invalid path)
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls/1/comments",
      """{"body":"Looks clean!"}""", cookie = aliceCookie, csrf = aliceCsrf).code == Http201
    let inlineC = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls/1/comments",
      """{"body":"Nice helper","file_path":"src/helper.nim","line_num":1}""",
      cookie = aliceCookie, csrf = aliceCsrf)
    check inlineC.code == Http201
    check parseJson(inlineC.body)["file_path"].getStr() == "src/helper.nim"
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls/1/comments",
      """{"body":"Bad path","file_path":"../etc/passwd","line_num":1}""",
      cookie = aliceCookie, csrf = aliceCsrf).code == Http400

    # Lock PR #2 -> comment refused with 423 thread.locked
    check httpReq(srv.baseUrl, "PATCH", "/api/v1/repos/alice/app/pulls/2",
      """{"is_locked":true}""", cookie = aliceCookie, csrf = aliceCsrf).code == Http200
    let lockedPrC = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls/2/comments",
      """{"body":"Blocked"}""", cookie = bobCookie, csrf = bobCsrf)
    check lockedPrC.code == Http423
    check parseJson(lockedPrC.body)["error"]["code"].getStr() == "thread.locked"

    # Non-writer (Bob) cannot merge PR #1 -> 403 auth.forbidden
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls/1/merge",
      """{"message":"Bob tries"}""", cookie = bobCookie, csrf = bobCsrf).code == Http403

    # Conflicting PR #2 merge -> 409 pull.conflict, target branch unchanged
    let conflictMerge = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls/2/merge",
      """{"message":"Try conflicting merge"}""", cookie = aliceCookie, csrf = aliceCsrf)
    check conflictMerge.code == Http409
    check parseJson(conflictMerge.body)["error"]["code"].getStr() == "pull.conflict"
    check return_branches_as_table(repoDisk)["main"] == c2

    # Clean 3-way PR #1 merge -> 200, creates 2-parent merge commit on main
    let merge1 = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls/1/merge",
      """{"message":"Merge PR #1 clean"}""", cookie = aliceCookie, csrf = aliceCsrf)
    check merge1.code == Http200
    let merge1J = parseJson(merge1.body)
    check merge1J["merged"].getBool()
    check merge1J["strategy"].getStr() == "merge-commit"
    let mergeOid = merge1J["merge_commit_oid"].getStr()
    check is_oid_hex(mergeOid)
    check return_branches_as_table(repoDisk)["main"] == mergeOid

    let mergeCommit = get_commit(mergeOid, repoDisk)
    check mergeCommit.parents == @[c2, cleanFeatOid]
    check mergeCommit.treeOid.len == 64
    check lookup_commit_entry(repoDisk, mergeCommit, "./src/helper.nim").found
    check lookup_commit_entry(repoDisk, mergeCommit, "./src/app.nim").found

    # Re-merging or closing an already merged PR -> 409 pull.conflict
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls/1/merge",
      """{}""", cookie = aliceCookie, csrf = aliceCsrf).code == Http409
    check httpReq(srv.baseUrl, "PATCH", "/api/v1/repos/alice/app/pulls/1",
      """{"state":"closed"}""", cookie = aliceCookie, csrf = aliceCsrf).code == Http409

    # Fast-forward PR #3 off the new main tip
    let ffOid = seedBareCommit(repoDisk, "feat/ff", "Bob", "bob@example.com", "Fast-forward doc update", [
      ("docs/guide.md", "Fast-forward guide\n")
    ], baseBranch = "main")
    let pr3Resp = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls",
      """{"title":"Add guide","body":"","source_branch":"feat/ff","target_branch":"main"}""",
      cookie = bobCookie, csrf = bobCsrf)
    check pr3Resp.code == Http201
    check parseJson(pr3Resp.body)["number"].getInt() == 3

    let merge3 = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls/3/merge",
      "", cookie = aliceCookie, csrf = aliceCsrf)
    check merge3.code == Http200
    let merge3J = parseJson(merge3.body)
    check merge3J["strategy"].getStr() == "fast-forward"
    check merge3J["merge_commit_oid"].getStr() == ffOid
    check return_branches_as_table(repoDisk)["main"] == ffOid

    # HTML pages render cleanly with tabs & XSS escaping
    check httpReq(srv.baseUrl, "GET", "/Alice/app/pulls?state=all").code == Http200
    check httpReq(srv.baseUrl, "GET", "/Alice/app/pulls/new", cookie = aliceCookie).code == Http200
    let pr1Conv = httpReq(srv.baseUrl, "GET", "/Alice/app/pulls/1?tab=conversation")
    check pr1Conv.code == Http200
    check "&lt;script&gt;x&lt;/script&gt;" in pr1Conv.body
    check "<script>x</script>" notin pr1Conv.body
    check "src/helper.nim:1" in pr1Conv.body
    let pr1Commits = httpReq(srv.baseUrl, "GET", "/Alice/app/pulls/1?tab=commits")
    check pr1Commits.code == Http200
    check "Add helper module" in pr1Commits.body
    let pr1Files = httpReq(srv.baseUrl, "GET", "/Alice/app/pulls/1?tab=files&diff=split")
    check pr1Files.code == Http200
    check "src/helper.nim" in pr1Files.body
    check "diff-split" in pr1Files.body

    # Archived repository guard -> 403 repo.archived on all mutations, reads stay 200
    let db = openDatabase(tmpDir / "forrest.db", cacheSize = 0)
    db.exec("UPDATE repositories SET is_archived = 1 WHERE name_norm = 'app'")
    db.close()

    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/app/pulls").code == Http200
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/app/issues").code == Http200
    let archIss = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/issues",
      """{"title":"Archived","body":""}""", cookie = aliceCookie, csrf = aliceCsrf)
    check archIss.code == Http403
    check parseJson(archIss.body)["error"]["code"].getStr() == "repo.archived"
    let archPr = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls",
      """{"title":"Archived","body":"","source_branch":"feat/conflict","target_branch":"main"}""",
      cookie = aliceCookie, csrf = aliceCsrf)
    check archPr.code == Http403
    check parseJson(archPr.body)["error"]["code"].getStr() == "repo.archived"
    let archMerge = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/app/pulls/2/merge",
      """{}""", cookie = aliceCookie, csrf = aliceCsrf)
    check archMerge.code == Http403
    check parseJson(archMerge.body)["error"]["code"].getStr() == "repo.archived"
