import std/[json, locks, options, os, strutils]

import jsony, mummy

import ../lib/repopath
import auth, config, errors, middleware, routes_admin_mod, routes_repos_meta, vcs_service, views_admin
import store/store_iface

export routes_admin_mod

type
  AdminOverviewDto* = object
    users_total*: int64
    users_active*: int64
    users_suspended*: int64
    users_banned*: int64
    repos_total*: int64
    repos_private*: int64
    repos_archived*: int64
    repos_quarantined*: int64
    issues_total*: int64
    issues_open*: int64
    pulls_total*: int64
    pulls_open*: int64
    open_reports*: int64
    disk_bytes*: int64

  AdminUserDto* = object
    id*: int64
    username*: string
    email*: string
    role*: string
    status*: string
    ban_reason*: string
    created_at*: string

  AdminUserListDto = object
    items: seq[AdminUserDto]
    total: int64

  PatchAdminUserBody = object
    role: Option[string]
    status: Option[string]
    ban_reason: Option[string]

  ResetPasswordResp = object
    temporary_password: string

  AdminRepoDto* = object
    id*: int64
    owner_id*: int64
    owner*: string
    name*: string
    description*: string
    default_branch*: string
    is_private*: bool
    is_archived*: bool
    is_quarantined*: bool
    disk_bytes*: int64
    created_at*: string
    updated_at*: string

  AdminRepoListDto = object
    items: seq[AdminRepoDto]
    total: int64

  PatchAdminRepoBody = object
    is_archived: Option[bool]
    is_quarantined: Option[bool]
    owner_id: Option[int64]
    owner_username: Option[string]

  AuditEntryDto* = object
    id*: int64
    actor_id*: int64
    actor*: string
    action*: string
    target_type*: string
    target_id*: string
    detail_json*: string
    ip_addr*: string
    created_at*: string

  AuditListDto = object
    items: seq[AuditEntryDto]
    total: int64

proc calcDirBytes*(dirPath: string): int64 {.gcsafe.} =
  if dirPath.len == 0 or not dirExists(dirPath):
    return 0
  try:
    for entry in walkDirRec(dirPath, yieldFilter = {pcFile}):
      try:
        result += getFileSize(entry)
      except OSError:
        discard
  except OSError:
    discard

proc totalReposDiskBytes(cfg: ServerConfig): int64 {.gcsafe.} =
  calcDirBytes(absolutePath(cfg.dataDir) / "repos")

proc toAdminUserDto(u: UserRecord): AdminUserDto {.gcsafe.} =
  AdminUserDto(
    id: u.id, username: u.username, email: u.email, role: u.role,
    status: u.status, ban_reason: u.banReason, created_at: u.createdAt
  )

proc toAdminRepoDto(r: RepoRecord): AdminRepoDto {.gcsafe.} =
  AdminRepoDto(
    id: r.id, owner_id: r.ownerId, owner: r.ownerName, name: r.name,
    description: r.description, default_branch: r.defaultBranch,
    is_private: r.isPrivate, is_archived: r.isArchived,
    is_quarantined: r.isQuarantined, disk_bytes: calcDirBytes(r.diskPath),
    created_at: r.createdAt, updated_at: r.updatedAt
  )

proc toAuditDto(a: AuditLogRecord): AuditEntryDto {.gcsafe.} =
  AuditEntryDto(
    id: a.id,
    actor_id: if a.actorId.isSome: a.actorId.get() else: 0'i64,
    actor: a.actorName,
    action: a.action,
    target_type: a.targetType,
    target_id: a.targetId,
    detail_json: a.detailJson,
    ip_addr: a.ipAddr,
    created_at: a.createdAt
  )

# JSON API handlers
proc handleApiAdminOverview*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireModOrAdmin(ctx)
  let c = state.store.getSiteCounts()
  let dto = AdminOverviewDto(
    users_total: c.users, users_active: c.activeUsers,
    users_suspended: c.suspendedUsers, users_banned: c.bannedUsers,
    repos_total: c.repos, repos_private: c.privateRepos,
    repos_archived: c.archivedRepos, repos_quarantined: c.quarantinedRepos,
    issues_total: c.issues, issues_open: c.openIssues,
    pulls_total: c.pullRequests, pulls_open: c.openPullRequests,
    open_reports: c.openReports, disk_bytes: totalReposDiskBytes(state.config)
  )
  respondJson(req, 200, dto.toJson())

proc handleApiAdminListUsers*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireModOrAdmin(ctx)
  let q = req.queryParams["q"].strip()
  let role = req.queryParams["role"].strip().toLowerAscii
  let status = req.queryParams["status"].strip().toLowerAscii
  if role.len > 0 and role notin ["user", "moderator", "admin", "all"]:
    raise errBadRequest("input.invalid", "invalid role filter")
  if status.len > 0 and status notin ["active", "suspended", "banned", "all"]:
    raise errBadRequest("input.invalid", "invalid status filter")
  let page = parseAdminPage(req.queryParams["page"], 1, 1, 100_000)
  let perPage = parseAdminPage(req.queryParams["per_page"], 20, 1, 100)
  let res = state.store.listUsers(UserQuery(
    q: q, role: role, status: status, page: page, perPage: perPage
  ))
  var items: seq[AdminUserDto] = @[]
  for u in res.items:
    items.add(toAdminUserDto(u))
  respondJson(req, 200, AdminUserListDto(items: items, total: res.total).toJson())

proc handleApiAdminPatchUser*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireAdmin(ctx)
  requireCsrf(req, ctx)
  let userId = parseAdminId(req.pathParams["id"], "user.not_found")
  let targetOpt = state.store.getUserById(userId)
  if targetOpt.isNone:
    raise errNotFound("user.not_found", "user not found")
  let target = targetOpt.get()

  var body: PatchAdminUserBody
  try:
    body = req.body.fromJson(PatchAdminUserBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")

  let nextRole = if body.role.isSome: body.role.get().strip().toLowerAscii else: target.role
  let nextStatus = if body.status.isSome: body.status.get().strip().toLowerAscii else: target.status
  var nextReason = if body.ban_reason.isSome: body.ban_reason.get().strip() else: target.banReason
  if nextStatus == "active" and body.ban_reason.isNone:
    nextReason = ""
  if nextRole notin ["user", "moderator", "admin"]:
    raise errBadRequest("input.invalid", "role must be user, moderator, or admin")
  if nextStatus notin ["active", "suspended", "banned"]:
    raise errBadRequest("input.invalid", "status must be active, suspended, or banned")
  if nextReason.len > 500:
    raise errBadRequest("input.invalid", "ban_reason must be <= 500 characters")

  let actor = ctx.user.get()
  if target.id == actor.id and (nextRole != "admin" or nextStatus != "active"):
    raise errBadRequest("input.invalid", "cannot demote, suspend, or ban your own admin account")

  let updated = state.store.updateUserRoleStatus(target.id, nextRole, nextStatus, nextReason)
  if nextStatus != "active":
    state.store.deleteSessionsForUser(target.id)

  appendAdminAudit(state, req, actor.id, "admin.user.update", "user", $target.id, %*{
    "username": target.username,
    "old_role": target.role, "new_role": nextRole,
    "old_status": target.status, "new_status": nextStatus,
    "ban_reason": nextReason
  })
  respondJson(req, 200, toAdminUserDto(updated).toJson())

proc handleApiAdminResetPassword*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireAdmin(ctx)
  requireCsrf(req, ctx)
  let userId = parseAdminId(req.pathParams["id"], "user.not_found")
  let targetOpt = state.store.getUserById(userId)
  if targetOpt.isNone:
    raise errNotFound("user.not_found", "user not found")
  let target = targetOpt.get()

  let tempPw = "tmp-" & randomHex(10)
  let pwHash = hashPassword(tempPw, state.config.pbkdf2Iterations)
  state.store.updateUserPassword(target.id, pwHash)
  state.store.deleteSessionsForUser(target.id)

  appendAdminAudit(state, req, ctx.user.get().id, "admin.user.reset_password",
    "user", $target.id, %*{"username": target.username})
  respondJson(req, 200, ResetPasswordResp(temporary_password: tempPw).toJson())

proc handleApiAdminRevokeSessions*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireAdmin(ctx)
  requireCsrf(req, ctx)
  let userId = parseAdminId(req.pathParams["id"], "user.not_found")
  let targetOpt = state.store.getUserById(userId)
  if targetOpt.isNone:
    raise errNotFound("user.not_found", "user not found")
  let target = targetOpt.get()

  state.store.deleteSessionsForUser(target.id)
  state.store.deleteApiTokensForUser(target.id)
  appendAdminAudit(state, req, ctx.user.get().id, "admin.user.revoke_sessions",
    "user", $target.id, %*{"username": target.username})
  respondNoContent(req)

proc handleApiAdminListRepos*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireModOrAdmin(ctx)
  let q = req.queryParams["q"].strip()
  let status = req.queryParams["status"].strip().toLowerAscii
  if status.len > 0 and status notin ["all", "active", "archived", "quarantined", "private", "public"]:
    raise errBadRequest("input.invalid", "invalid repo status filter")
  let page = parseAdminPage(req.queryParams["page"], 1, 1, 100_000)
  let perPage = parseAdminPage(req.queryParams["per_page"], 20, 1, 100)
  let res = state.store.listReposAdmin(AdminRepoQuery(
    q: q, status: status, page: page, perPage: perPage
  ))
  var items: seq[AdminRepoDto] = @[]
  for r in res.items:
    items.add(toAdminRepoDto(r))
  respondJson(req, 200, AdminRepoListDto(items: items, total: res.total).toJson())

proc handleApiAdminPatchRepo*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireAdmin(ctx)
  requireCsrf(req, ctx)
  let repoId = parseAdminId(req.pathParams["id"], "repo.not_found")
  let repoOpt = state.store.getRepoById(repoId)
  if repoOpt.isNone:
    raise errNotFound("repo.not_found", "repository not found")
  let repo = repoOpt.get()

  var body: PatchAdminRepoBody
  try:
    body = req.body.fromJson(PatchAdminRepoBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")

  let nextArch = if body.is_archived.isSome: body.is_archived.get() else: repo.isArchived
  let nextQuar = if body.is_quarantined.isSome: body.is_quarantined.get() else: repo.isQuarantined
  var nextOwnerId = repo.ownerId
  var nextDiskPath = repo.diskPath
  var nextOwnerName = repo.ownerName

  if body.owner_id.isSome and body.owner_id.get() > 0:
    let ownerOpt = state.store.getUserById(body.owner_id.get())
    if ownerOpt.isNone:
      raise errNotFound("user.not_found", "target owner not found")
    nextOwnerId = ownerOpt.get().id
    nextOwnerName = ownerOpt.get().username
  elif body.owner_username.isSome and body.owner_username.get().strip().len > 0:
    let ownerOpt = state.store.getUserByUsername(body.owner_username.get().strip())
    if ownerOpt.isNone:
      raise errNotFound("user.not_found", "target owner not found")
    nextOwnerId = ownerOpt.get().id
    nextOwnerName = ownerOpt.get().username

  if nextOwnerId != repo.ownerId:
    nextDiskPath = repoDiskPath(state.config, nextOwnerName, repo.name)

  let nowStr = state.config.nowIso()
  var updated: RepoRecord
  withRepoWriteLock(state.repoLocks, repo.diskPath):
    try:
      updated = state.store.updateRepoModeration(repo.id, nextArch, nextQuar,
        nextOwnerId, nextDiskPath, nowStr)
    except StoreError as e:
      if e.kind == seConflict:
        raise errConflict("repo.exists", e.msg)
      if e.kind == seNotFound:
        raise errNotFound("repo.not_found", e.msg)
      raise errUnavailable(e.msg)
    if nextOwnerId != repo.ownerId and repo.diskPath != nextDiskPath and dirExists(repo.diskPath):
      let baseRoot = canonical_path(absolutePath(state.config.dataDir) / "repos")
      let srcCanon = canonical_path(repo.diskPath)
      let dstCanon = canonical_path(nextDiskPath)
      if isRelativeTo(srcCanon, baseRoot) and isRelativeTo(dstCanon, baseRoot):
        createDir(parentDir(dstCanon))
        if dirExists(dstCanon):
          removeDir(dstCanon)
        moveDir(srcCanon, dstCanon)

  appendAdminAudit(state, req, ctx.user.get().id, "admin.repo.update", "repo", $repo.id, %*{
    "repo": updated.ownerName & "/" & updated.name,
    "is_archived": updated.isArchived,
    "is_quarantined": updated.isQuarantined,
    "old_owner_id": repo.ownerId,
    "new_owner_id": updated.ownerId
  })
  respondJson(req, 200, toAdminRepoDto(updated).toJson())

proc handleApiAdminDeleteRepo*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireAdmin(ctx)
  requireCsrf(req, ctx)
  let repoId = parseAdminId(req.pathParams["id"], "repo.not_found")
  let repoOpt = state.store.getRepoById(repoId)
  if repoOpt.isNone:
    raise errNotFound("repo.not_found", "repository not found")
  let repo = repoOpt.get()
  deleteRepoCore(state, repo)
  appendAdminAudit(state, req, ctx.user.get().id, "admin.repo.delete", "repo", $repo.id, %*{
    "owner": repo.ownerName, "name": repo.name
  })
  respondNoContent(req)

proc handleApiAdminAudit*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireAdmin(ctx)
  let actor = req.queryParams["actor"].strip()
  let action = req.queryParams["action"].strip()
  let page = parseAdminPage(req.queryParams["page"], 1, 1, 100_000)
  let perPage = parseAdminPage(req.queryParams["per_page"], 30, 1, 100)
  let res = state.store.queryAuditLogs(AuditQuery(
    actorName: actor, action: action, page: page, perPage: perPage
  ))
  var items: seq[AuditEntryDto] = @[]
  for a in res.items:
    items.add(toAuditDto(a))
  respondJson(req, 200, AuditListDto(items: items, total: res.total).toJson())

# HTML pages
proc handleGetAdminOverviewPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  requireModOrAdmin(ctx)
  let counts = state.store.getSiteCounts()
  let diskBytes = totalReposDiskBytes(state.config)
  let openPage = state.store.listModerationReports(ReportQuery(status: "open", page: 1, perPage: 5))
  var recent: seq[AdminReportViewItem] = @[]
  for r in openPage.items:
    let desc = describeReportTarget(state.store, r.targetType, r.targetId)
    recent.add(AdminReportViewItem(report: r, targetSummary: desc.summary, targetUrl: desc.url))
  respondHtml(req, 200, renderAdminOverviewPage(ctx, counts, diskBytes, recent))

proc handleGetAdminUsersPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  requireModOrAdmin(ctx)
  let q = req.queryParams["q"].strip()
  let role = req.queryParams["role"].strip().toLowerAscii
  let status = req.queryParams["status"].strip().toLowerAscii
  let page = parseAdminPage(req.queryParams["page"], 1, 1, 100_000)
  let perPage = 20
  let res = state.store.listUsers(UserQuery(
    q: q, role: role, status: status, page: page, perPage: perPage
  ))
  respondHtml(req, 200, renderAdminUsersPage(ctx, res, q, role, status, page, perPage))

proc handleGetAdminReposPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  requireModOrAdmin(ctx)
  let q = req.queryParams["q"].strip()
  let status = req.queryParams["status"].strip().toLowerAscii
  let page = parseAdminPage(req.queryParams["page"], 1, 1, 100_000)
  let perPage = 20
  let res = state.store.listReposAdmin(AdminRepoQuery(
    q: q, status: status, page: page, perPage: perPage
  ))
  var items: seq[AdminRepoViewItem] = @[]
  for r in res.items:
    items.add(AdminRepoViewItem(repo: r, diskBytes: calcDirBytes(r.diskPath)))
  respondHtml(req, 200, renderAdminReposPage(ctx, items, res.total, q, status, page, perPage))

proc handleGetAdminAuditPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  requireAdmin(ctx)
  let actor = req.queryParams["actor"].strip()
  let action = req.queryParams["action"].strip()
  let page = parseAdminPage(req.queryParams["page"], 1, 1, 100_000)
  let perPage = 30
  let res = state.store.queryAuditLogs(AuditQuery(
    actorName: actor, action: action, page: page, perPage: perPage
  ))
  respondHtml(req, 200, renderAdminAuditPage(ctx, res, actor, action, page, perPage))
