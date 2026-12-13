import std/[options, os, strutils, tables]

import jsony, mummy

import ../cli/data
import ../lib/[lmdbstore, repopath, serializeinteractions]
import auth, config, errors, middleware, vcs_service, views_layout
import store/store_iface

type
  RepoDto* = object
    id*: int64
    owner*: string
    name*: string
    description*: string
    default_branch*: string
    is_private*: bool
    is_archived*: bool
    is_quarantined*: bool
    created_at*: string
    updated_at*: string

  RepoListDto = object
    items: seq[RepoDto]
    total: int64

  RepoDetailDto = object
    id: int64
    owner: string
    name: string
    description: string
    default_branch: string
    is_private: bool
    is_archived: bool
    is_quarantined: bool
    head_oid: string
    branches: seq[string]
    tags: seq[string]
    created_at: string
    updated_at: string

  CreateRepoBody = object
    name: string
    description: string
    is_private: bool

  PatchRepoBody = object
    description: Option[string]
    is_private: Option[bool]
    default_branch: Option[string]

  CollabDto = object
    username: string
    permission: string
    added_at: string

  CollabListDto = object
    items: seq[CollabDto]

  PutCollabBody = object
    permission: string

proc toRepoDto*(r: RepoRecord): RepoDto {.gcsafe.} =
  RepoDto(
    id: r.id, owner: r.ownerName, name: r.name, description: r.description,
    default_branch: r.defaultBranch, is_private: r.isPrivate,
    is_archived: r.isArchived, is_quarantined: r.isQuarantined,
    created_at: r.createdAt, updated_at: r.updatedAt
  )

proc repoDiskPath*(cfg: ServerConfig, ownerName, repoName: string): string {.gcsafe.} =
  if not isValidIdentifier(ownerName) or not isValidIdentifier(repoName):
    raise errBadRequest("path.invalid", "invalid owner or repository name")
  let baseRoot = canonical_path(absolutePath(cfg.dataDir) / "repos")
  let candidate = canonical_path(baseRoot / ownerName.toLowerAscii / (repoName.toLowerAscii & ".Forrest"))
  if not isRelativeTo(candidate, baseRoot):
    raise errBadRequest("path.invalid", "repository path escapes data directory")
  candidate

proc repoCloneUrl*(state: AppState, req: Request, repo: RepoRecord): string {.gcsafe.} =
  let hostHdr = req.headers["Host"]
  let host = if hostHdr.len > 0: hostHdr else: state.config.listenAddr & ":" & $state.config.listenPort
  let scheme = if state.config.tlsExternal: "https" else: "http"
  scheme & "://" & host & "/api/v1/repos/" & repo.ownerName & "/" & repo.name

proc readBareRepoStats*(diskPath: string): tuple[branches, tags: seq[string], headOid: string] {.gcsafe.} =
  let refs = listRepoRefs(diskPath)
  for b in refs.branches:
    result.branches.add(b.name)
  for t in refs.tags:
    result.tags.add(t.name)
  result.headOid = refs.head_oid

proc createRepoCore*(state: AppState, owner: UserRecord, name, description: string,
    isPrivate: bool): RepoRecord {.gcsafe.} =
  let sw = state.switches.snapshot()
  if not sw.allowUserRepoCreation and owner.role != "admin":
    raise errForbidden("feature.disabled", "repository creation is disabled for non-admin users")
  if isPrivate and not sw.allowPrivateRepos:
    raise errForbidden("feature.disabled", "private repositories are disabled")
  let cleanName = name.strip()
  let cleanDesc = description.strip()
  if not isValidIdentifier(cleanName):
    raise errBadRequest("input.invalid",
      "repo.name must be 1..39 ASCII [a-zA-Z0-9._-] and not start with . or -")
  if cleanDesc.len > 500:
    raise errBadRequest("input.invalid", "description must be <= 500 bytes")

  let diskPath = repoDiskPath(state.config, owner.username, cleanName)
  let nowStr = state.config.nowIso()
  try:
    result = state.store.createRepo(owner.id, cleanName, cleanDesc, "main",
      isPrivate, diskPath, nowStr)
  except StoreError as e:
    if e.kind == seConflict:
      raise errConflict("repo.exists", e.msg)
    raise errUnavailable(e.msg)

  try:
    data.initialize_repo(diskPath, bare = true, defaultBranch = "main")
  except CatchableError as e:
    discard state.store.deleteRepo(result.id)
    raise errUnavailable("failed to initialize repository storage: " & e.msg)

proc loadReadableRepo*(state: AppState, ctx: AuthContext,
    owner, name: string): RepoRecord {.gcsafe.} =
  requireAnonymousReadAllowed(ctx)
  let repoOpt = state.store.getRepoByOwnerName(owner, name)
  if repoOpt.isNone:
    raise errNotFound("repo.not_found", "repository not found")
  let repo = repoOpt.get()
  if not canReadRepo(state.store, repo, ctx.user):
    raise errNotFound("repo.not_found", "repository not found")
  if repo.isQuarantined and not isSiteAdmin(ctx.user):
    raise errLocked("repo.quarantined", "repository is quarantined")
  repo

proc loadManageableRepo*(state: AppState, ctx: AuthContext,
    owner, name: string): RepoRecord {.gcsafe.} =
  requireAuth(ctx)
  let repoOpt = state.store.getRepoByOwnerName(owner, name)
  if repoOpt.isNone:
    raise errNotFound("repo.not_found", "repository not found")
  let repo = repoOpt.get()
  if not canAdminRepo(state.store, repo, ctx.user):
    if not canReadRepo(state.store, repo, ctx.user):
      raise errNotFound("repo.not_found", "repository not found")
    raise errForbidden("auth.forbidden", "owner or admin permission required")
  if repo.isQuarantined and not isSiteAdmin(ctx.user):
    raise errLocked("repo.quarantined", "repository is quarantined")
  repo

proc updateRepoCore*(state: AppState, repo: RepoRecord,
    description: string, isPrivate: bool, defaultBranch: string): RepoRecord {.gcsafe.} =
  if isPrivate and not repo.isPrivate and not state.switches.snapshot().allowPrivateRepos:
    raise errForbidden("feature.disabled", "private repositories are disabled")
  let desc = description.strip()
  let br = defaultBranch.strip()
  if desc.len > 500:
    raise errBadRequest("input.invalid", "description must be <= 500 bytes")
  if not is_valid_ref_name(br):
    raise errBadRequest("input.invalid", "invalid default_branch name")
  let nowStr = state.config.nowIso()
  result = state.store.updateRepo(repo.id, desc, isPrivate, br, nowStr)
  if br != repo.defaultBranch and dirExists(repo.diskPath):
    var bTbl = return_branches_as_table(repo.diskPath)
    if br notin bTbl:
      bTbl[br] = current_commit_oid(repo.diskPath)
      serialize_and_write_branch(bTbl, repo.diskPath)
    write_head(br, repo.diskPath)

proc hostedReposRoot(state: AppState): string {.gcsafe.} =
  canonical_path(absolutePath(state.config.dataDir) / "repos")

proc hostedCanon(state: AppState, path: string): string {.gcsafe.} =
  let root = hostedReposRoot(state)
  let canon = canonical_path(path)
  if canon.len == 0 or not isRelativeTo(canon, root):
    return ""
  canon

proc removeHostedRepo*(state: AppState, diskPath: string): string {.gcsafe.} =
  if diskPath.len == 0 or not dirExists(diskPath):
    return ""
  let canon = hostedCanon(state, diskPath)
  if canon.len == 0:
    return "repository path escapes data directory"
  close_lmdb(canon)
  try:
    removeDir(canon)
  except CatchableError as e:
    return e.msg
  if dirExists(canon):
    return "repository directory is still present"
  ""

proc moveHostedRepo*(state: AppState, src, dst: string): string {.gcsafe.} =
  let srcCanon = hostedCanon(state, src)
  let dstCanon = hostedCanon(state, dst)
  if srcCanon.len == 0 or dstCanon.len == 0:
    return "repository path escapes data directory"
  close_lmdb(srcCanon)
  if dirExists(dst):
    close_lmdb(dstCanon)
  createDir(parentDir(dstCanon))
  if dirExists(dstCanon):
    try:
      removeDir(dstCanon)
    except CatchableError as e:
      return e.msg
  try:
    moveDir(srcCanon, dstCanon)
  except CatchableError as e:
    return e.msg
  ""

proc deleteRepoCore*(state: AppState, repo: RepoRecord) {.gcsafe.} =
  if repo.diskPath.len > 0 and dirExists(repo.diskPath):
    let err = removeHostedRepo(state, repo.diskPath)
    if err.len > 0:
      raise errUnavailable("failed to remove repository storage: " & err)
  discard state.store.deleteRepo(repo.id)

proc parsePosInt(raw: string, defaultVal: int): int {.gcsafe.} =
  if raw.len == 0:
    return defaultVal
  try:
    let v = parseInt(raw)
    if v < 1: defaultVal else: v
  except ValueError:
    defaultVal

# API Handlers
proc handleApiListRepos*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireAnonymousReadAllowed(ctx)
  let q = req.queryParams["q"]
  let owner = req.queryParams["owner"]
  let page = parsePosInt(req.queryParams["page"], 1)
  let defaultPerPage = ctx.switches.repoPageSize
  let perPage = min(parsePosInt(req.queryParams["per_page"], defaultPerPage), 100)
  let viewerId = if ctx.user.isSome: some(ctx.user.get().id) else: none(int64)
  let res = state.store.listRepos(RepoQuery(
    q: q, ownerName: owner, viewerUserId: viewerId,
    viewerIsAdmin: isSiteAdmin(ctx.user), page: page, perPage: perPage
  ))
  var items: seq[RepoDto] = @[]
  for r in res.items:
    items.add(toRepoDto(r))
  respondJson(req, 200, RepoListDto(items: items, total: res.total).toJson())

proc handleApiCreateRepo*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireAuth(ctx)
  requireCsrf(req, ctx)
  requireTokenScope(ctx, "repo:write")
  var body: CreateRepoBody
  try:
    body = req.body.fromJson(CreateRepoBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")
  let repo = createRepoCore(state, ctx.user.get(), body.name, body.description, body.is_private)
  respondJson(req, 201, toRepoDto(repo).toJson())

proc handleApiGetRepo*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadReadableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  let stats = readBareRepoStats(repo.diskPath)
  let dto = RepoDetailDto(
    id: repo.id, owner: repo.ownerName, name: repo.name,
    description: repo.description, default_branch: repo.defaultBranch,
    is_private: repo.isPrivate, is_archived: repo.isArchived,
    is_quarantined: repo.isQuarantined, head_oid: stats.headOid,
    branches: stats.branches, tags: stats.tags,
    created_at: repo.createdAt, updated_at: repo.updatedAt
  )
  respondJson(req, 200, dto.toJson())

proc handleApiPatchRepo*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  let repo = loadManageableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  requireCsrf(req, ctx)
  requireTokenScope(ctx, "repo:write")
  if repo.isArchived and not isSiteAdmin(ctx.user):
    raise errForbidden("repo.archived", "repository is archived")
  var body: PatchRepoBody
  try:
    body = req.body.fromJson(PatchRepoBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")
  let desc = if body.description.isSome: body.description.get() else: repo.description
  let priv = if body.is_private.isSome: body.is_private.get() else: repo.isPrivate
  let br = if body.default_branch.isSome: body.default_branch.get() else: repo.defaultBranch
  let updated = updateRepoCore(state, repo, desc, priv, br)
  respondJson(req, 200, toRepoDto(updated).toJson())

proc handleApiDeleteRepo*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  let ctx = resolveAuth(state, req)
  let repo = loadManageableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  requireCsrf(req, ctx)
  requireTokenScope(ctx, "repo:write")
  deleteRepoCore(state, repo)
  respondNoContent(req)

proc handleApiListCollaborators*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadManageableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  let rows = state.store.listCollaborators(repo.id)
  var items: seq[CollabDto] = @[]
  for c in rows:
    items.add(CollabDto(username: c.username, permission: c.permission, added_at: c.addedAt))
  respondJson(req, 200, CollabListDto(items: items).toJson())

proc handleApiPutCollaborator*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  let repo = loadManageableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  requireCsrf(req, ctx)
  requireTokenScope(ctx, "repo:write")
  if repo.isArchived and not isSiteAdmin(ctx.user):
    raise errForbidden("repo.archived", "repository is archived")
  var body: PutCollabBody
  try:
    body = req.body.fromJson(PutCollabBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")
  let perm = body.permission.strip().toLowerAscii
  if perm notin ["read", "write", "admin"]:
    raise errBadRequest("input.invalid", "permission must be read, write, or admin")
  let targetOpt = state.store.getUserByUsername(req.pathParams["username"])
  if targetOpt.isNone:
    raise errNotFound("user.not_found", "user not found")
  let target = targetOpt.get()
  if target.id == repo.ownerId:
    raise errBadRequest("input.invalid", "repository owner already has full permissions")
  let nowStr = state.config.nowIso()
  state.store.upsertCollaborator(repo.id, target.id, perm, nowStr)
  respondJson(req, 200, CollabDto(username: target.username, permission: perm, added_at: nowStr).toJson())

proc handleApiDeleteCollaborator*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  let ctx = resolveAuth(state, req)
  let repo = loadManageableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  requireCsrf(req, ctx)
  requireTokenScope(ctx, "repo:write")
  let targetOpt = state.store.getUserByUsername(req.pathParams["username"])
  if targetOpt.isNone:
    raise errNotFound("user.not_found", "user not found")
  if not state.store.removeCollaborator(repo.id, targetOpt.get().id):
    raise errNotFound("user.not_found", "collaborator not found")
  respondNoContent(req)

# HTML Pages
proc handleGetExplore*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if not ctx.switches.exploreEnabled:
    if req.path == "/explore":
      raise errForbidden("feature.disabled", "repository explore is disabled")
    respondHtml(req, 200, renderHomeLandingPage(ctx))
    return
  requireAnonymousReadAllowed(ctx)
  let q = req.queryParams["q"]
  let page = parsePosInt(req.queryParams["page"], 1)
  let perPage = ctx.switches.repoPageSize
  let viewerId = if ctx.user.isSome: some(ctx.user.get().id) else: none(int64)
  let res = state.store.listRepos(RepoQuery(
    q: q, viewerUserId: viewerId, viewerIsAdmin: isSiteAdmin(ctx.user),
    page: page, perPage: perPage
  ))
  respondHtml(req, 200, renderExplorePage(ctx, res.items, res.total, q, page, perPage))

proc handleGetNewRepo*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  if not ctx.switches.allowUserRepoCreation and not isSiteAdmin(ctx.user):
    raise errForbidden("feature.disabled", "repository creation is disabled for non-admin users")
  respondHtml(req, 200, renderNewRepoPage(ctx))

proc handlePostNewRepo*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let form = parseFormBody(req.body)
  requireCsrf(req, ctx, form.getOrDefault("_csrf"))
  let name = form.getOrDefault("name")
  let desc = form.getOrDefault("description")
  let isPriv = form.getOrDefault("is_private") in ["1", "true", "on"]
  try:
    let repo = createRepoCore(state, ctx.user.get(), name, desc, isPriv)
    respondRedirect(req, "/" & repo.ownerName & "/" & repo.name)
  except AppError as e:
    respondHtml(req, e.status, renderNewRepoPage(ctx, name, desc, isPriv, e.msg))

proc handleGetRepoSettings*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let repo = loadManageableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  let collabs = state.store.listCollaborators(repo.id)
  respondHtml(req, 200, renderRepoSettingsPage(ctx, repo, collabs))

proc handlePostRepoSettings*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let repo = loadManageableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  let form = parseFormBody(req.body)
  requireCsrf(req, ctx, form.getOrDefault("_csrf"))
  let desc = form.getOrDefault("description")
  let br = form.getOrDefault("default_branch")
  let isPriv = form.getOrDefault("is_private") in ["1", "true", "on"]
  try:
    let updated = updateRepoCore(state, repo, desc, isPriv, br)
    let collabs = state.store.listCollaborators(updated.id)
    respondHtml(req, 200, renderRepoSettingsPage(ctx, updated, collabs, flashMsg = "Repository settings saved."))
  except AppError as e:
    let collabs = state.store.listCollaborators(repo.id)
    respondHtml(req, e.status, renderRepoSettingsPage(ctx, repo, collabs, flashErr = e.msg))

proc handlePostAddCollaborator*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let repo = loadManageableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  let form = parseFormBody(req.body)
  requireCsrf(req, ctx, form.getOrDefault("_csrf"))
  let uname = form.getOrDefault("username").strip()
  let perm = form.getOrDefault("permission").strip().toLowerAscii
  let targetOpt = state.store.getUserByUsername(uname)
  if targetOpt.isNone or perm notin ["read", "write", "admin"] or targetOpt.get().id == repo.ownerId:
    let collabs = state.store.listCollaborators(repo.id)
    respondHtml(req, 400, renderRepoSettingsPage(ctx, repo, collabs, flashErr = "Invalid collaborator or permission."))
    return
  state.store.upsertCollaborator(repo.id, targetOpt.get().id, perm, state.config.nowIso())
  respondRedirect(req, "/" & repo.ownerName & "/" & repo.name & "/settings")

proc handlePostRemoveCollaborator*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let repo = loadManageableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  let form = parseFormBody(req.body)
  requireCsrf(req, ctx, form.getOrDefault("_csrf"))
  let targetOpt = state.store.getUserByUsername(req.pathParams["username"])
  if targetOpt.isSome:
    discard state.store.removeCollaborator(repo.id, targetOpt.get().id)
  respondRedirect(req, "/" & repo.ownerName & "/" & repo.name & "/settings")

proc handlePostDeleteRepo*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let repo = loadManageableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  let form = parseFormBody(req.body)
  requireCsrf(req, ctx, form.getOrDefault("_csrf"))
  deleteRepoCore(state, repo)
  respondRedirect(req, "/explore")
