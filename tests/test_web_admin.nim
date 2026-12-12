import std/[atomics, httpclient, json, net, os, strutils, tables, tempfiles, unittest]

import mummy

import ../cli/[commitbase, data, stage]
import ../lib/[repopath, serializeinteractions]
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

proc registerAccount(baseUrl, username, email,
    password: string): tuple[id: int64, cookie, csrf: string] =
  let resp = httpReq(baseUrl, "POST", "/api/v1/auth/register", $(%*{
    "username": username, "email": email, "password": password
  }))
  doAssert resp.code == Http201, "register failed: " & resp.body
  let js = parseJson(resp.body)
  (js["user"]["id"].getBiggestInt(), extractSessionCookie(resp), js["csrf_token"].getStr())

proc seedBareCommit(repoDir, branch, author, email, message: string,
    files: openArray[(string, string)], baseBranch: string = ""): string =
  let tmp = createTempDir("forrest-admin-seed-", "")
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

suite "web admin and moderation integration":
  test "RBAC, user suspend/ban/reset, repo archive/quarantine/transfer/delete, reports, redaction, and audit":
    let tmpDir = createTempDir("forrest-web-admin-", "")
    defer: removeDir(tmpDir)

    var cfg = defaultConfig()
    cfg.dataDir = tmpDir
    cfg.storeKind = "sqlite"
    cfg.secretKey = "admin-test-secret-key-at-least-32-bytes-long!"
    cfg.rateLimitRpm = 0

    var srv = startTestServer(cfg)
    defer: stopTestServer(srv)

    # First user becomes admin; second becomes moderator; third & fourth stay users
    let admin = registerAccount(srv.baseUrl, "admin", "admin@example.com", "AdminPass123!")
    let modUser = registerAccount(srv.baseUrl, "moduser", "mod@example.com", "ModPass12345!")
    let bob = registerAccount(srv.baseUrl, "bob", "bob@example.com", "BobPass12345!")
    let carol = registerAccount(srv.baseUrl, "carol", "carol@example.com", "CarolPass123!")

    # Anonymous & regular user blocked from admin API and HTML
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/overview").code == Http401
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/overview", cookie = bob.cookie).code == Http403
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/users", cookie = bob.cookie).code == Http403
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/audit", cookie = bob.cookie).code == Http403
    check httpReq(srv.baseUrl, "GET", "/admin", cookie = bob.cookie).code == Http403

    # Admin promotes modUser to moderator; self-demotion rejected
    let selfDemote = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/users/" & $admin.id,
      $(%*{"role": "user"}), cookie = admin.cookie, csrf = admin.csrf)
    check selfDemote.code == Http400

    let promResp = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/users/" & $modUser.id,
      $(%*{"role": "moderator"}), cookie = admin.cookie, csrf = admin.csrf)
    check promResp.code == Http200
    check parseJson(promResp.body)["role"].getStr() == "moderator"

    # Moderator can read overview/users/repos/reports, but cannot patch users/repos or read audit
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/overview", cookie = modUser.cookie).code == Http200
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/users", cookie = modUser.cookie).code == Http200
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/repos", cookie = modUser.cookie).code == Http200
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/reports", cookie = modUser.cookie).code == Http200
    check httpReq(srv.baseUrl, "GET", "/admin", cookie = modUser.cookie).code == Http200
    check httpReq(srv.baseUrl, "GET", "/admin/reports", cookie = modUser.cookie).code == Http200
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/audit", cookie = modUser.cookie).code == Http403
    check httpReq(srv.baseUrl, "GET", "/admin/audit", cookie = modUser.cookie).code == Http403
    check httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/users/" & $bob.id,
      $(%*{"status": "suspended"}), cookie = modUser.cookie, csrf = modUser.csrf).code == Http403

    # PAT without admin scope cannot access admin endpoints even for admin user
    let nonAdminTokResp = httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
      $(%*{"name": "read-only", "scopes": ["repo:read"], "expires_days": 7}),
      cookie = admin.cookie, csrf = admin.csrf)
    check nonAdminTokResp.code == Http201
    let nonAdminPat = parseJson(nonAdminTokResp.body)["token"].getStr()
    check httpReq(srv.baseUrl, "GET", "/api/v1/admin/overview", bearer = nonAdminPat).code == Http403

    # Bob creates a PAT and a repository with two branches
    let bobTokResp = httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
      $(%*{"name": "cli-push", "scopes": ["repo:read", "repo:write"], "expires_days": 7}),
      cookie = bob.cookie, csrf = bob.csrf)
    check bobTokResp.code == Http201
    let bobPat = parseJson(bobTokResp.body)["token"].getStr()

    let repoResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      $(%*{"name": "demo", "description": "Bob repo", "is_private": false}),
      cookie = bob.cookie, csrf = bob.csrf)
    check repoResp.code == Http201
    let repoId = parseJson(repoResp.body)["id"].getBiggestInt()
    let repoDisk = tmpDir / "repos" / "bob" / "demo.Forrest"
    let baseOid = seedBareCommit(repoDisk, "main", "Bob", "bob@example.com", "init",
      [("README.md", "# Demo\n")])
    let featOid = seedBareCommit(repoDisk, "feat", "Bob", "bob@example.com", "feature",
      [("README.md", "# Demo\nUpdated\n")], baseBranch = "main")
    check baseOid.len == 64 and featOid.len == 64

    # Carol creates a private repo (bob cannot report it)
    let privResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      $(%*{"name": "secret", "description": "Private", "is_private": true}),
      cookie = carol.cookie, csrf = carol.csrf)
    check privResp.code == Http201
    let privRepoId = parseJson(privResp.body)["id"].getBiggestInt()
    check httpReq(srv.baseUrl, "POST", "/api/v1/reports",
      $(%*{"target_type": "repo", "target_id": $privRepoId, "reason": "probing"}),
      cookie = bob.cookie, csrf = bob.csrf).code == Http404

    # Overview counts & real disk usage
    let ovResp = httpReq(srv.baseUrl, "GET", "/api/v1/admin/overview", cookie = admin.cookie)
    check ovResp.code == Http200
    let ovJs = parseJson(ovResp.body)
    check ovJs["users_total"].getBiggestInt() == 4
    check ovJs["repos_total"].getBiggestInt() == 2
    check ovJs["disk_bytes"].getBiggestInt() > 0

    # Create issue, issue comment, PR, and PR comment on bob/demo
    let issResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos/bob/demo/issues",
      $(%*{"title": "Discussion", "body": "Initial post", "labels": ["bug"]}),
      cookie = bob.cookie, csrf = bob.csrf)
    check issResp.code == Http201
    let issId = parseJson(issResp.body)["id"].getBiggestInt()

    let icResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos/bob/demo/issues/1/comments",
      $(%*{"body": "Abusive comment content"}),
      cookie = bob.cookie, csrf = bob.csrf)
    check icResp.code == Http201
    let icId = parseJson(icResp.body)["id"].getBiggestInt()

    let prResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos/bob/demo/pulls",
      $(%*{"title": "Feat PR", "body": "Merge feat", "source_branch": "feat", "target_branch": "main"}),
      cookie = bob.cookie, csrf = bob.csrf)
    check prResp.code == Http201
    let prId = parseJson(prResp.body)["id"].getBiggestInt()

    let pcResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos/bob/demo/pulls/1/comments",
      $(%*{"body": "Bad PR review comment"}),
      cookie = bob.cookie, csrf = bob.csrf)
    check pcResp.code == Http201
    let pcId = parseJson(pcResp.body)["id"].getBiggestInt()

    # Issue and PR HTML pages render inline Report forms for authenticated users
    let issHtml = httpReq(srv.baseUrl, "GET", "/bob/demo/issues/1", cookie = carol.cookie)
    check issHtml.code == Http200
    check "data-report-form" in issHtml.body
    let prHtml = httpReq(srv.baseUrl, "GET", "/bob/demo/pulls/1", cookie = carol.cookie)
    check prHtml.code == Http200
    check "data-report-form" in prHtml.body

    # Carol submits abuse report with XSS payload against Bob's issue comment
    let repResp = httpReq(srv.baseUrl, "POST", "/api/v1/reports", $(%*{
      "target_type": "issue_comment",
      "target_id": $icId,
      "reason": "Harassment <script>alert(1)</script>"
    }), cookie = carol.cookie, csrf = carol.csrf)
    check repResp.code == Http201
    let repId = parseJson(repResp.body)["id"].getBiggestInt()

    # Reports HTML page escapes XSS payload
    let repHtml = httpReq(srv.baseUrl, "GET", "/admin/reports?status=open", cookie = modUser.cookie)
    check repHtml.code == Http200
    check "&lt;script&gt;alert(1)&lt;/script&gt;" in repHtml.body
    check "<script>alert(1)</script>" notin repHtml.body

    # Moderator cannot suspend_user via report resolution
    check httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/reports/" & $repId, $(%*{
      "status": "resolved", "action": "suspend_user", "resolution_note": "mod try"
    }), cookie = modUser.cookie, csrf = modUser.csrf).code == Http403

    # Moderator resolves report by redacting comment & locking parent issue
    let resRep = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/reports/" & $repId, $(%*{
      "status": "resolved",
      "action": "redact_and_lock",
      "resolution_note": "Redacted abusive comment and locked thread"
    }), cookie = modUser.cookie, csrf = modUser.csrf)
    check resRep.code == Http200
    check parseJson(resRep.body)["status"].getStr() == "resolved"

    # Confirm comment is redacted and issue is locked
    let issAfter = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/bob/demo/issues/1").body)
    check issAfter["is_locked"].getBool()
    check issAfter["comments"][0]["is_redacted"].getBool()
    check issAfter["comments"][0]["body"].getStr() == "[redacted]"
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos/bob/demo/issues/1/comments",
      $(%*{"body": "blocked"}), cookie = carol.cookie, csrf = carol.csrf).code == Http423

    # Direct moderator redaction of PR comment
    let delPc = httpReq(srv.baseUrl, "DELETE", "/api/v1/admin/comments/pr/" & $pcId,
      $(%*{"reason": "off-topic abuse"}), cookie = modUser.cookie, csrf = modUser.csrf)
    check delPc.code == Http204
    let prAfter = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/repos/bob/demo/pulls/1").body)
    check prAfter["comments"][0]["is_redacted"].getBool()
    check prAfter["comments"][0]["body"].getStr() == "[redacted]"

    # Archive repo blocks CLI HTTP push, PR merge, issue create, and repo PATCH
    let archResp = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/repos/" & $repoId,
      $(%*{"is_archived": true}), cookie = admin.cookie, csrf = admin.csrf)
    check archResp.code == Http200
    check parseJson(archResp.body)["is_archived"].getBool()

    let pushResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos/bob/demo/sync/push", $(%*{
      "branch": "main", "old_oid": baseOid, "new_oid": featOid, "commits": [], "blobs": []
    }), bearer = bobPat)
    check pushResp.code == Http403
    check parseJson(pushResp.body)["error"]["code"].getStr() == "repo.archived"

    let mergeBlocked = httpReq(srv.baseUrl, "POST", "/api/v1/repos/bob/demo/pulls/1/merge",
      $(%*{"message": "try merge"}), cookie = bob.cookie, csrf = bob.csrf)
    check mergeBlocked.code == Http403
    check parseJson(mergeBlocked.body)["error"]["code"].getStr() == "repo.archived"

    check httpReq(srv.baseUrl, "POST", "/api/v1/repos/bob/demo/issues",
      $(%*{"title": "Nope", "body": "", "labels": []}),
      cookie = bob.cookie, csrf = bob.csrf).code == Http403

    # Quarantine repo blocks non-admin reads (423 repo.quarantined), admin still reads
    let quarResp = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/repos/" & $repoId,
      $(%*{"is_archived": false, "is_quarantined": true}), cookie = admin.cookie, csrf = admin.csrf)
    check quarResp.code == Http200
    check parseJson(quarResp.body)["is_quarantined"].getBool()

    let bobTree = httpReq(srv.baseUrl, "GET", "/api/v1/repos/bob/demo/tree", cookie = bob.cookie)
    check bobTree.code == Http423
    check parseJson(bobTree.body)["error"]["code"].getStr() == "repo.quarantined"
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/bob/demo", cookie = bob.cookie).code == Http423
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/bob/demo/sync/refs", bearer = bobPat).code == Http423
    check httpReq(srv.baseUrl, "GET", "/bob/demo", cookie = carol.cookie).code == Http423
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/bob/demo/tree", cookie = admin.cookie).code == Http200

    # Unquarantine & transfer repo from bob to carol; disk dir moves & files remain readable
    let xferResp = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/repos/" & $repoId,
      $(%*{"is_quarantined": false, "owner_id": carol.id}), cookie = admin.cookie, csrf = admin.csrf)
    check xferResp.code == Http200
    check parseJson(xferResp.body)["owner"].getStr() == "carol"
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/bob/demo").code == Http404
    let newTree = httpReq(srv.baseUrl, "GET", "/api/v1/repos/carol/demo/tree")
    check newTree.code == Http200
    check "README.md" in newTree.body

    # Admin suspends Bob -> active cookie session is immediately invalidated & PAT gets 403 user.suspended
    let banResp = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/users/" & $bob.id, $(%*{
      "status": "banned", "ban_reason": "Repeated abuse <b>test</b>"
    }), cookie = admin.cookie, csrf = admin.csrf)
    check banResp.code == Http200
    check parseJson(banResp.body)["status"].getStr() == "banned"

    # Bob's open browser session is immediately rejected (revoked)
    check httpReq(srv.baseUrl, "GET", "/api/v1/auth/me", cookie = bob.cookie).code == Http401
    # Bob's PAT is immediately blocked with 403 user.suspended
    let patBlocked = httpReq(srv.baseUrl, "GET", "/api/v1/auth/me", bearer = bobPat)
    check patBlocked.code == Http403
    check parseJson(patBlocked.body)["error"]["code"].getStr() == "user.suspended"
    # Bob cannot log back in
    let loginBlocked = httpReq(srv.baseUrl, "POST", "/api/v1/auth/login",
      $(%*{"username_or_email": "bob", "password": "BobPass12345!"}))
    check loginBlocked.code == Http403
    check parseJson(loginBlocked.body)["error"]["code"].getStr() == "user.suspended"

    # Reactivate Bob, reset password -> old session/password fail, temporary password works
    check httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/users/" & $bob.id,
      $(%*{"status": "active"}), cookie = admin.cookie, csrf = admin.csrf).code == Http200
    let bobReLogin = httpReq(srv.baseUrl, "POST", "/api/v1/auth/login",
      $(%*{"username_or_email": "bob", "password": "BobPass12345!"}))
    check bobReLogin.code == Http200
    let bobSess2 = extractSessionCookie(bobReLogin)

    let resetResp = httpReq(srv.baseUrl, "POST", "/api/v1/admin/users/" & $bob.id & "/reset-password",
      "", cookie = admin.cookie, csrf = admin.csrf)
    check resetResp.code == Http200
    let tempPw = parseJson(resetResp.body)["temporary_password"].getStr()
    check tempPw.len >= 10
    check httpReq(srv.baseUrl, "GET", "/api/v1/auth/me", cookie = bobSess2).code == Http401
    check httpReq(srv.baseUrl, "POST", "/api/v1/auth/login",
      $(%*{"username_or_email": "bob", "password": "BobPass12345!"})).code == Http401
    let tempLogin = httpReq(srv.baseUrl, "POST", "/api/v1/auth/login",
      $(%*{"username_or_email": "bob", "password": tempPw}))
    check tempLogin.code == Http200
    let bobSess3 = extractSessionCookie(tempLogin)

    # Revoke sessions & tokens invalidates both cookie and PAT
    check httpReq(srv.baseUrl, "POST", "/api/v1/admin/users/" & $bob.id & "/revoke-sessions",
      "", cookie = admin.cookie, csrf = admin.csrf).code == Http204
    check httpReq(srv.baseUrl, "GET", "/api/v1/auth/me", cookie = bobSess3).code == Http401
    check httpReq(srv.baseUrl, "GET", "/api/v1/auth/me", bearer = bobPat).code == Http401

    # Admin resolves a report on PR with suspend_user (suspending bob)
    let rep2 = httpReq(srv.baseUrl, "POST", "/api/v1/reports", $(%*{
      "target_type": "pull_request", "target_id": $prId, "reason": "Malicious PR"
    }), cookie = carol.cookie, csrf = carol.csrf)
    check rep2.code == Http201
    let rep2Id = parseJson(rep2.body)["id"].getBiggestInt()
    let rep2Res = httpReq(srv.baseUrl, "PATCH", "/api/v1/admin/reports/" & $rep2Id, $(%*{
      "status": "resolved", "action": "suspend_user", "resolution_note": "Suspended author"
    }), cookie = admin.cookie, csrf = admin.csrf)
    check rep2Res.code == Http200
    let bobList = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/admin/users?q=bob",
      cookie = admin.cookie).body)
    check bobList["items"][0]["status"].getStr() == "suspended"

    # Admin deletes private repo
    check httpReq(srv.baseUrl, "DELETE", "/api/v1/admin/repos/" & $privRepoId,
      "", cookie = admin.cookie, csrf = admin.csrf).code == Http204
    check httpReq(srv.baseUrl, "GET", "/api/v1/repos/carol/secret", cookie = admin.cookie).code == Http404

    # Audit log contains every admin & moderator action and supports filtering
    let audAll = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/admin/audit?per_page=100",
      cookie = admin.cookie).body)
    var actions: seq[string] = @[]
    for item in audAll["items"]:
      actions.add(item["action"].getStr())
    check "admin.bootstrap" in actions
    check "admin.user.update" in actions
    check "admin.user.reset_password" in actions
    check "admin.user.revoke_sessions" in actions
    check "admin.repo.update" in actions
    check "admin.repo.delete" in actions
    check "admin.comment.redact" in actions
    check "admin.thread.lock" in actions
    check "admin.report.resolve" in actions

    let audMod = parseJson(httpReq(srv.baseUrl, "GET", "/api/v1/admin/audit?actor=moduser",
      cookie = admin.cookie).body)
    check audMod["total"].getBiggestInt() >= 3
    for item in audMod["items"]:
      check item["actor"].getStr() == "moduser"

    # HTML admin pages render cleanly
    check httpReq(srv.baseUrl, "GET", "/admin", cookie = admin.cookie).code == Http200
    check httpReq(srv.baseUrl, "GET", "/admin/users", cookie = admin.cookie).code == Http200
    check httpReq(srv.baseUrl, "GET", "/admin/repos", cookie = admin.cookie).code == Http200
    let audHtml = httpReq(srv.baseUrl, "GET", "/admin/audit", cookie = admin.cookie)
    check audHtml.code == Http200
    check "admin.report.resolve" in audHtml.body
    check issId > 0
