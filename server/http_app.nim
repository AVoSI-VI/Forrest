import std/[locks, os, strutils]

import jsony, mummy, mummy/routers

import ../lib/repopath
import config, errors, middleware, routes_admin, routes_auth, routes_issues, routes_pulls, routes_repos_code, routes_repos_meta, routes_switches, routes_sync, switches, vcs_service, views_layout
import store/[mem_store, sqlite_store, store_iface]

type
  HealthDto = object
    ok: bool
    version: string

proc openStoreForConfig*(cfg: ServerConfig): Store =
  case cfg.storeKind
  of "mem":
    Store(newMemStore())
  of "sqlite":
    let dbPath = absolutePath(cfg.dataDir) / "forrest.db"
    Store(newSqliteStore(dbPath))
  else:
    raise newException(ValueError, "unsupported FORREST_STORE: " & cfg.storeKind)

proc newAppState*(cfg: ServerConfig, store: Store = nil): AppState =
  validateConfig(cfg)
  let activeStore = if store != nil: store else: openStoreForConfig(cfg)
  discard activeStore.sweepExpiredSessions(cfg.nowIso())
  result = AppState(
    config: cfg,
    store: activeStore,
    switches: newSwitchesEngine(activeStore),
    rateLimiter: newRateLimiter(cfg.rateLimitRpm),
    repoLocks: newRepoLockPool(),
    bootstrapUsed: false
  )
  initLock(result.bootstrapLock)

proc assetContentType(path: string): string {.gcsafe.} =
  if path.endsWith(".css"): "text/css; charset=utf-8"
  elif path.endsWith(".js"): "application/javascript; charset=utf-8"
  elif path.endsWith(".svg"): "image/svg+xml"
  else: "application/octet-stream"

proc handleStaticAsset(state: AppState, req: Request, subdir: string) {.gcsafe.} =
  let name = req.pathParams["file"]
  if name.len == 0 or '\0' in name or '/' in name or '\\' in name or ".." in name:
    raise errBadRequest("path.invalid", "invalid asset path")
  let webRoot = canonical_path(absolutePath(state.config.webDir))
  let target = canonical_path(webRoot / subdir / name)
  if not isRelativeTo(target, webRoot) or not fileExists(target):
    raise errNotFound("route.not_found", "asset not found")
  var headers: HttpHeaders
  headers["Content-Type"] = assetContentType(target)
  headers["Cache-Control"] = "public, max-age=300"
  securityHeaders(headers)
  req.respond(200, headers, readFile(target))

proc handleError(state: AppState, req: Request, e: ref Exception) {.gcsafe.} =
  if e of AppError:
    let ae = cast[ref AppError](e)
    if wantsJson(req):
      respondError(req, ae.status, ae.code, ae.msg)
    else:
      var ctx = AuthContext(switches: state.switches.snapshot())
      try:
        ctx = resolveAuth(state, req)
      except CatchableError:
        discard
      let actionLink =
        if not ctx.authenticated and ae.status in [401, 403]:
          "<a href=\"/login\" class=\"btn btn-primary\">Sign in</a>"
        elif ctx.switches.exploreEnabled:
          "<a href=\"/explore\" class=\"btn\">Back to Explore</a>"
        else:
          "<a href=\"/\" class=\"btn\">Home</a>"
      let body = "<section class=\"card\"><h1>" & $ae.status & " &mdash; " &
        escapeHtml(ae.code) & "</h1><p>" & escapeHtml(ae.msg) & "</p>" &
        "<p>" & actionLink & "</p></section>"
      respondHtml(req, ae.status, renderLayout("Error", ctx, body))
    return
  if e of StoreError:
    let se = cast[ref StoreError](e)
    if se.kind == seConflict:
      respondError(req, 409, "input.invalid", se.msg)
      return
    respondError(req, 503, "store.unavailable", "database error")
    return
  respondError(req, 500, "server.error", "internal server error")

proc buildRouter*(state: AppState): Router =
  var router: Router
  template wrap(fn: untyped): RequestHandler =
    proc(req: Request) {.gcsafe.} =
      fn(state, req)

  # Health
  router.get("/healthz", proc(req: Request) {.gcsafe.} =
    respondJson(req, 200, HealthDto(ok: true, version: ForrestVersion).toJson())
  )

  # Static assets & dynamic switches stylesheet
  router.get("/assets/switches.css", wrap(handleGetSwitchesCss))
  router.get("/assets/css/@file", proc(req: Request) {.gcsafe.} =
    handleStaticAsset(state, req, "css")
  )
  router.get("/assets/js/@file", proc(req: Request) {.gcsafe.} =
    handleStaticAsset(state, req, "js")
  )

  # Public switches API
  router.get("/api/v1/switches", wrap(handleApiPublicSwitches))

  # Auth & token API
  router.post("/api/v1/auth/register", wrap(handleApiRegister))
  router.post("/api/v1/auth/login", wrap(handleApiLogin))
  router.post("/api/v1/auth/logout", wrap(handleApiLogout))
  router.get("/api/v1/auth/me", wrap(handleApiMe))
  router.get("/api/v1/auth/tokens", wrap(handleApiListTokens))
  router.post("/api/v1/auth/tokens", wrap(handleApiCreateToken))
  router.delete("/api/v1/auth/tokens/@id", wrap(handleApiDeleteToken))

  # Repository & collaborator API
  router.get("/api/v1/repos", wrap(handleApiListRepos))
  router.post("/api/v1/repos", wrap(handleApiCreateRepo))
  router.get("/api/v1/repos/@owner/@repo", wrap(handleApiGetRepo))
  router.patch("/api/v1/repos/@owner/@repo", wrap(handleApiPatchRepo))
  router.delete("/api/v1/repos/@owner/@repo", wrap(handleApiDeleteRepo))
  router.get("/api/v1/repos/@owner/@repo/collaborators", wrap(handleApiListCollaborators))
  router.put("/api/v1/repos/@owner/@repo/collaborators/@username", wrap(handleApiPutCollaborator))
  router.delete("/api/v1/repos/@owner/@repo/collaborators/@username", wrap(handleApiDeleteCollaborator))

  # Repository code browsing API
  router.get("/api/v1/repos/@owner/@repo/tree", wrap(handleApiTree))
  router.get("/api/v1/repos/@owner/@repo/blob", wrap(handleApiBlob))
  router.get("/api/v1/repos/@owner/@repo/raw", wrap(handleApiRaw))
  router.get("/api/v1/repos/@owner/@repo/commits", wrap(handleApiCommits))
  router.get("/api/v1/repos/@owner/@repo/commits/@oid", wrap(handleApiCommitDetail))
  router.get("/api/v1/repos/@owner/@repo/blame", wrap(handleApiBlame))
  router.get("/api/v1/repos/@owner/@repo/grep", wrap(handleApiGrep))

  # Repository HTTP sync API
  router.get("/api/v1/repos/@owner/@repo/sync/refs", wrap(handleApiSyncRefs))
  router.post("/api/v1/repos/@owner/@repo/sync/missing", wrap(handleApiSyncMissing))
  router.post("/api/v1/repos/@owner/@repo/sync/push", wrap(handleApiSyncPush))

  # Repository Issues & Pull Requests API
  router.get("/api/v1/repos/@owner/@repo/issues", wrap(handleApiListIssues))
  router.post("/api/v1/repos/@owner/@repo/issues", wrap(handleApiCreateIssue))
  router.get("/api/v1/repos/@owner/@repo/issues/@num", wrap(handleApiGetIssue))
  router.patch("/api/v1/repos/@owner/@repo/issues/@num", wrap(handleApiPatchIssue))
  router.post("/api/v1/repos/@owner/@repo/issues/@num/comments", wrap(handleApiCreateIssueComment))
  router.get("/api/v1/repos/@owner/@repo/compare", wrap(handleApiCompare))
  router.get("/api/v1/repos/@owner/@repo/pulls", wrap(handleApiListPulls))
  router.post("/api/v1/repos/@owner/@repo/pulls", wrap(handleApiCreatePull))
  router.get("/api/v1/repos/@owner/@repo/pulls/@num", wrap(handleApiGetPull))
  router.patch("/api/v1/repos/@owner/@repo/pulls/@num", wrap(handleApiPatchPull))
  router.post("/api/v1/repos/@owner/@repo/pulls/@num/comments", wrap(handleApiCreatePrComment))
  router.post("/api/v1/repos/@owner/@repo/pulls/@num/merge", wrap(handleApiMergePull))

  # Abuse reporting & Admin API
  router.post("/api/v1/reports", wrap(handleApiCreateReport))
  router.get("/api/v1/admin/overview", wrap(handleApiAdminOverview))
  router.get("/api/v1/admin/users", wrap(handleApiAdminListUsers))
  router.patch("/api/v1/admin/users/@id", wrap(handleApiAdminPatchUser))
  router.post("/api/v1/admin/users/@id/reset-password", wrap(handleApiAdminResetPassword))
  router.post("/api/v1/admin/users/@id/revoke-sessions", wrap(handleApiAdminRevokeSessions))
  router.get("/api/v1/admin/repos", wrap(handleApiAdminListRepos))
  router.patch("/api/v1/admin/repos/@id", wrap(handleApiAdminPatchRepo))
  router.delete("/api/v1/admin/repos/@id", wrap(handleApiAdminDeleteRepo))
  router.get("/api/v1/admin/reports", wrap(handleApiAdminListReports))
  router.patch("/api/v1/admin/reports/@id", wrap(handleApiAdminResolveReport))
  router.delete("/api/v1/admin/comments/@kind/@id", wrap(handleApiAdminRedactComment))
  router.get("/api/v1/admin/audit", wrap(handleApiAdminAudit))
  router.get("/api/v1/admin/switches", wrap(handleApiAdminGetSwitches))
  router.patch("/api/v1/admin/switches", wrap(handleApiAdminPatchSwitches))
  router.post("/api/v1/admin/switches/reset", wrap(handleApiAdminResetSwitches))
  router.get("/api/v1/admin/switches/export", wrap(handleApiAdminExportSwitches))
  router.post("/api/v1/admin/switches/import", wrap(handleApiAdminImportSwitches))

  # HTML pages
  router.get("/", wrap(handleGetExplore))
  router.get("/explore", wrap(handleGetExplore))
  router.get("/login", wrap(handleGetLogin))
  router.post("/login", wrap(handlePostLogin))
  router.get("/register", wrap(handleGetRegister))
  router.post("/register", wrap(handlePostRegister))
  router.post("/logout", wrap(handlePostLogout))
  router.get("/settings/tokens", wrap(handleGetTokensPage))
  router.post("/settings/tokens", wrap(handlePostTokensPage))
  router.post("/settings/tokens/@id/delete", wrap(handlePostDeleteTokenPage))
  router.post("/reports", wrap(handlePostReportForm))
  router.get("/admin", wrap(handleGetAdminOverviewPage))
  router.get("/admin/users", wrap(handleGetAdminUsersPage))
  router.get("/admin/repos", wrap(handleGetAdminReposPage))
  router.get("/admin/reports", wrap(handleGetAdminReportsPage))
  router.get("/admin/audit", wrap(handleGetAdminAuditPage))
  router.get("/admin/switches", wrap(handleGetAdminSwitchesPage))
  router.get("/new", wrap(handleGetNewRepo))
  router.post("/new", wrap(handlePostNewRepo))
  router.get("/@owner/@repo", wrap(handleGetRepoTreePage))
  router.get("/@owner/@repo/tree", wrap(handleGetRepoTreePage))
  router.get("/@owner/@repo/blob", wrap(handleGetRepoBlobPage))
  router.get("/@owner/@repo/raw", wrap(handleGetRepoRawPage))
  router.get("/@owner/@repo/blame", wrap(handleGetRepoBlamePage))
  router.get("/@owner/@repo/commits", wrap(handleGetRepoCommitsPage))
  router.get("/@owner/@repo/commits/@oid", wrap(handleGetRepoCommitDetailPage))
  router.get("/@owner/@repo/branches", wrap(handleGetRepoRefsPage))
  router.get("/@owner/@repo/issues", wrap(handleGetIssuesPage))
  router.get("/@owner/@repo/issues/new", wrap(handleGetNewIssuePage))
  router.post("/@owner/@repo/issues/new", wrap(handlePostNewIssuePage))
  router.get("/@owner/@repo/issues/@num", wrap(handleGetIssueDetailPage))
  router.post("/@owner/@repo/issues/@num/comments", wrap(handlePostIssueCommentPage))
  router.post("/@owner/@repo/issues/@num/state", wrap(handlePostIssueStatePage))
  router.get("/@owner/@repo/pulls", wrap(handleGetPullsPage))
  router.get("/@owner/@repo/pulls/new", wrap(handleGetNewPullPage))
  router.post("/@owner/@repo/pulls/new", wrap(handlePostNewPullPage))
  router.get("/@owner/@repo/pulls/@num", wrap(handleGetPullDetailPage))
  router.post("/@owner/@repo/pulls/@num/comments", wrap(handlePostPrCommentPage))
  router.post("/@owner/@repo/pulls/@num/state", wrap(handlePostPullStatePage))
  router.post("/@owner/@repo/pulls/@num/merge", wrap(handlePostPullMergePage))
  router.get("/@owner/@repo/search", wrap(handleGetRepoSearchPage))
  router.get("/@owner/@repo/settings", wrap(handleGetRepoSettings))
  router.post("/@owner/@repo/settings", wrap(handlePostRepoSettings))
  router.post("/@owner/@repo/settings/collaborators", wrap(handlePostAddCollaborator))
  router.post("/@owner/@repo/settings/collaborators/@username/delete", wrap(handlePostRemoveCollaborator))
  router.post("/@owner/@repo/settings/delete", wrap(handlePostDeleteRepo))

  router.notFoundHandler = proc(req: Request) {.gcsafe.} =
    if wantsJson(req):
      respondError(req, 404, "route.not_found", "route not found")
    else:
      var ctx = AuthContext(switches: state.switches.snapshot())
      try:
        ctx = resolveAuth(state, req)
      except CatchableError:
        discard
      let homeHref = if ctx.switches.exploreEnabled: "/explore" else: "/"
      let homeLabel = if ctx.switches.exploreEnabled: "Explore repositories" else: "Home"
      let body = "<section class=\"card\"><h1>404 &mdash; Not Found</h1>" &
        "<p class=\"muted\">The requested page could not be found.</p>" &
        "<p><a href=\"" & homeHref & "\" class=\"btn\">" & homeLabel & "</a></p></section>"
      respondHtml(req, 404, renderLayout("Not Found", ctx, body))

  router.methodNotAllowedHandler = proc(req: Request) {.gcsafe.} =
    respondError(req, 405, "route.not_found", "method not allowed")

  router.errorHandler = proc(req: Request, e: ref Exception) {.gcsafe.} =
    handleError(state, req, e)

  router

proc createHttpServer*(state: AppState, workerThreads: int = 4): Server =
  let router = buildRouter(state)
  let handler = router.toHandler()
  # Allow slightly larger body into mummy so checkBodyLimit returns JSON 413 payload.too_large.
  let mummyCap = state.config.maxBodyBytes + 65_536
  newServer(handler, workerThreads = workerThreads, maxBodyLen = mummyCap)

proc serve*(listenAddr: string = "", port: int = 0) =
  ## start the multi-repository Forrest web server
  var cfg: ServerConfig
  try:
    cfg = loadConfigFromEnv()
    if listenAddr.len > 0:
      cfg.listenAddr = listenAddr
    if port > 0:
      cfg.listenPort = port
    validateConfig(cfg)
  except CatchableError as e:
    stderr.writeLine("configuration error: " & e.msg)
    quit(QuitFailure)

  let state = newAppState(cfg)
  defer: state.store.closeStore()
  let server = createHttpServer(state)
  echo "Forrest serve listening on http://" & cfg.listenAddr & ":" & $cfg.listenPort &
    " (store=" & cfg.storeKind & ", data=" & absolutePath(cfg.dataDir) & ")"
  server.serve(Port(cfg.listenPort), cfg.listenAddr)
