import std/[json, options, strutils, tables]

import jsony, mummy

import auth, config, errors, middleware, views_admin
import store/store_iface

const ValidReportTargets* = [
  "user", "repo", "issue", "pull_request", "issue_comment", "pr_comment"
]

type
  ModerationReportDto* = object
    id*: int64
    reporter_id*: int64
    reporter*: string
    target_type*: string
    target_id*: string
    target_summary*: string
    target_url*: string
    reason*: string
    status*: string
    resolved_by*: string
    resolution_note*: string
    created_at*: string
    resolved_at*: string

  ReportListDto* = object
    items*: seq[ModerationReportDto]
    total*: int64

  CreateReportBody = object
    target_type: string
    target_id: string
    reason: string

  ResolveReportBody = object
    status: Option[string]
    resolution_note: Option[string]
    action: Option[string]

  RedactCommentBody = object
    reason: string

proc parseAdminId*(raw, notFoundCode: string): int64 {.gcsafe.} =
  try:
    let v = parseBiggestInt(raw.strip())
    if v < 1:
      raise errNotFound(notFoundCode, "not found")
    v
  except ValueError:
    raise errNotFound(notFoundCode, "not found")

proc parseAdminPage*(raw: string, defaultVal, minVal, maxVal: int): int {.gcsafe.} =
  if raw.len == 0:
    return defaultVal
  try:
    let v = parseInt(raw.strip())
    max(minVal, min(v, maxVal))
  except ValueError:
    defaultVal

proc appendAdminAudit*(state: AppState, req: Request, actorId: int64, action,
    targetType, targetId: string, detail: JsonNode) {.gcsafe.} =
  discard state.store.appendAuditLog(
    some(actorId), action, targetType, targetId, $detail,
    clientIp(req), state.config.nowIso()
  )

proc describeReportTarget*(store: Store, targetType,
    targetId: string): tuple[summary, url: string] {.gcsafe.} =
  var id: int64 = 0
  try:
    id = parseBiggestInt(targetId)
  except ValueError:
    return ("", "")

  case targetType
  of "user":
    let u = store.getUserById(id)
    if u.isSome: return ("@" & u.get().username, "/admin/users?q=" & u.get().username)
  of "repo":
    let r = store.getRepoById(id)
    if r.isSome:
      let p = r.get().ownerName & "/" & r.get().name
      return (p, "/" & p)
  of "issue":
    let iss = store.getIssueById(id)
    if iss.isSome:
      let r = store.getRepoById(iss.get().repoId)
      if r.isSome:
        let p = r.get().ownerName & "/" & r.get().name
        return (p & " #" & $iss.get().number & " (" & iss.get().title & ")",
          "/" & p & "/issues/" & $iss.get().number)
  of "pull_request":
    let pr = store.getPullRequestById(id)
    if pr.isSome:
      let r = store.getRepoById(pr.get().repoId)
      if r.isSome:
        let p = r.get().ownerName & "/" & r.get().name
        return (p & " PR #" & $pr.get().number & " (" & pr.get().title & ")",
          "/" & p & "/pulls/" & $pr.get().number)
  of "issue_comment":
    let c = store.getIssueCommentById(id)
    if c.isSome:
      let iss = store.getIssueById(c.get().issueId)
      if iss.isSome:
        let r = store.getRepoById(iss.get().repoId)
        if r.isSome:
          let p = r.get().ownerName & "/" & r.get().name
          return ("Comment by @" & c.get().authorName & " on " & p & " #" & $iss.get().number,
            "/" & p & "/issues/" & $iss.get().number & "#comment-" & $c.get().id)
  of "pr_comment":
    let c = store.getPrCommentById(id)
    if c.isSome:
      let pr = store.getPullRequestById(c.get().prId)
      if pr.isSome:
        let r = store.getRepoById(pr.get().repoId)
        if r.isSome:
          let p = r.get().ownerName & "/" & r.get().name
          return ("PR comment by @" & c.get().authorName & " on " & p & " PR #" & $pr.get().number,
            "/" & p & "/pulls/" & $pr.get().number & "#pr-comment-" & $c.get().id)
  else:
    discard
  ("", "")

proc toReportDto*(store: Store, r: ModerationReportRecord): ModerationReportDto {.gcsafe.} =
  let desc = describeReportTarget(store, r.targetType, r.targetId)
  ModerationReportDto(
    id: r.id, reporter_id: r.reporterId, reporter: r.reporterName,
    target_type: r.targetType, target_id: r.targetId,
    target_summary: desc.summary, target_url: desc.url,
    reason: r.reason, status: r.status, resolved_by: r.resolvedByName,
    resolution_note: r.resolutionNote, created_at: r.createdAt, resolved_at: r.resolvedAt
  )

proc validateReportTarget(state: AppState, ctx: AuthContext, targetType,
    targetId: string) {.gcsafe.} =
  if targetType notin ValidReportTargets:
    raise errBadRequest("input.invalid", "unsupported target_type")
  var id: int64
  try:
    id = parseBiggestInt(targetId)
    if id < 1:
      raise errBadRequest("input.invalid", "invalid target_id")
  except ValueError:
    raise errBadRequest("input.invalid", "invalid target_id")

  proc checkRepoVisible(repoId: int64) =
    let rOpt = state.store.getRepoById(repoId)
    if rOpt.isNone or not canReadRepo(state.store, rOpt.get(), ctx.user):
      raise errNotFound("repo.not_found", "target repository not found")

  case targetType
  of "user":
    if state.store.getUserById(id).isNone:
      raise errNotFound("user.not_found", "target user not found")
  of "repo":
    checkRepoVisible(id)
  of "issue":
    let iss = state.store.getIssueById(id)
    if iss.isNone:
      raise errNotFound("issue.not_found", "target issue not found")
    checkRepoVisible(iss.get().repoId)
  of "pull_request":
    let pr = state.store.getPullRequestById(id)
    if pr.isNone:
      raise errNotFound("pull.not_found", "target pull request not found")
    checkRepoVisible(pr.get().repoId)
  of "issue_comment":
    let c = state.store.getIssueCommentById(id)
    if c.isNone:
      raise errNotFound("route.not_found", "target comment not found")
    let iss = state.store.getIssueById(c.get().issueId)
    if iss.isNone:
      raise errNotFound("issue.not_found", "target issue not found")
    checkRepoVisible(iss.get().repoId)
  of "pr_comment":
    let c = state.store.getPrCommentById(id)
    if c.isNone:
      raise errNotFound("route.not_found", "target comment not found")
    let pr = state.store.getPullRequestById(c.get().prId)
    if pr.isNone:
      raise errNotFound("pull.not_found", "target pull request not found")
    checkRepoVisible(pr.get().repoId)
  else:
    raise errBadRequest("input.invalid", "unsupported target_type")

proc createReportCore(state: AppState, ctx: AuthContext, rawType, rawId,
    rawReason: string): ModerationReportRecord {.gcsafe.} =
  let tType = rawType.strip().toLowerAscii
  let tId = rawId.strip()
  let reason = rawReason.strip()
  if reason.len < 1 or reason.len > 2000:
    raise errBadRequest("input.invalid", "reason must be 1..2000 characters")
  validateReportTarget(state, ctx, tType, tId)
  state.store.createModerationReport(ctx.user.get().id, tType, tId, reason,
    state.config.nowIso())

proc lockReportTargetThread(state: AppState, req: Request, actorId: int64,
    rep: ModerationReportRecord, nowStr: string) {.gcsafe.} =
  let tid = parseAdminId(rep.targetId, "route.not_found")
  case rep.targetType
  of "issue":
    let issOpt = state.store.getIssueById(tid)
    if issOpt.isNone: raise errNotFound("issue.not_found", "issue not found")
    let iss = issOpt.get()
    discard state.store.updateIssue(iss.repoId, iss.number, iss.title, iss.body,
      iss.labels, iss.state, true, nowStr)
    appendAdminAudit(state, req, actorId, "admin.thread.lock", "issue", $iss.id,
      %*{"report_id": rep.id, "repo_id": iss.repoId, "number": iss.number})
  of "pull_request":
    let prOpt = state.store.getPullRequestById(tid)
    if prOpt.isNone: raise errNotFound("pull.not_found", "pull request not found")
    let pr = prOpt.get()
    discard state.store.updatePullRequest(pr.repoId, pr.number, pr.title, pr.body,
      pr.state, pr.mergeCommitOid, true, nowStr)
    appendAdminAudit(state, req, actorId, "admin.thread.lock", "pull_request", $pr.id,
      %*{"report_id": rep.id, "repo_id": pr.repoId, "number": pr.number})
  of "issue_comment":
    let cOpt = state.store.getIssueCommentById(tid)
    if cOpt.isNone: raise errNotFound("route.not_found", "comment not found")
    let issOpt = state.store.getIssueById(cOpt.get().issueId)
    if issOpt.isNone: raise errNotFound("issue.not_found", "issue not found")
    let iss = issOpt.get()
    discard state.store.updateIssue(iss.repoId, iss.number, iss.title, iss.body,
      iss.labels, iss.state, true, nowStr)
    appendAdminAudit(state, req, actorId, "admin.thread.lock", "issue", $iss.id,
      %*{"report_id": rep.id, "repo_id": iss.repoId, "number": iss.number})
  of "pr_comment":
    let cOpt = state.store.getPrCommentById(tid)
    if cOpt.isNone: raise errNotFound("route.not_found", "comment not found")
    let prOpt = state.store.getPullRequestById(cOpt.get().prId)
    if prOpt.isNone: raise errNotFound("pull.not_found", "pull request not found")
    let pr = prOpt.get()
    discard state.store.updatePullRequest(pr.repoId, pr.number, pr.title, pr.body,
      pr.state, pr.mergeCommitOid, true, nowStr)
    appendAdminAudit(state, req, actorId, "admin.thread.lock", "pull_request", $pr.id,
      %*{"report_id": rep.id, "repo_id": pr.repoId, "number": pr.number})
  else:
    raise errBadRequest("input.invalid", "lock_thread requires an issue, pull_request, or comment target")

proc redactReportTargetComment(state: AppState, req: Request, actorId: int64,
    rep: ModerationReportRecord, note, nowStr: string) {.gcsafe.} =
  let tid = parseAdminId(rep.targetId, "route.not_found")
  case rep.targetType
  of "issue_comment":
    if not state.store.redactIssueComment(tid, nowStr):
      raise errNotFound("route.not_found", "issue comment not found")
    appendAdminAudit(state, req, actorId, "admin.comment.redact", "issue_comment", $tid,
      %*{"report_id": rep.id, "reason": note})
  of "pr_comment":
    if not state.store.redactPrComment(tid):
      raise errNotFound("route.not_found", "pull request comment not found")
    appendAdminAudit(state, req, actorId, "admin.comment.redact", "pr_comment", $tid,
      %*{"report_id": rep.id, "reason": note})
  else:
    raise errBadRequest("input.invalid", "redact_comment requires a comment target")

proc resolveTargetAuthorId(store: Store, rep: ModerationReportRecord): Option[int64] {.gcsafe.} =
  let tid = parseAdminId(rep.targetId, "route.not_found")
  case rep.targetType
  of "user":
    if store.getUserById(tid).isSome: return some(tid)
  of "repo":
    let r = store.getRepoById(tid)
    if r.isSome: return some(r.get().ownerId)
  of "issue":
    let iss = store.getIssueById(tid)
    if iss.isSome: return some(iss.get().authorId)
  of "pull_request":
    let pr = store.getPullRequestById(tid)
    if pr.isSome: return some(pr.get().authorId)
  of "issue_comment":
    let c = store.getIssueCommentById(tid)
    if c.isSome: return some(c.get().authorId)
  of "pr_comment":
    let c = store.getPrCommentById(tid)
    if c.isSome: return some(c.get().authorId)
  else: discard
  none(int64)

proc handleApiCreateReport*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireAuth(ctx)
  requireCsrf(req, ctx)
  var body: CreateReportBody
  try:
    body = req.body.fromJson(CreateReportBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")
  let rep = createReportCore(state, ctx, body.target_type, body.target_id, body.reason)
  respondJson(req, 201, toReportDto(state.store, rep).toJson())

proc handlePostReportForm*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let form = parseFormBody(req.body)
  requireCsrf(req, ctx, form.getOrDefault("_csrf"))
  discard createReportCore(state, ctx, form.getOrDefault("target_type"),
    form.getOrDefault("target_id"), form.getOrDefault("reason"))
  let ret = form.getOrDefault("return_to").strip()
  let safeRet = if ret.startsWith("/") and not ret.startsWith("//"): ret else: "/explore"
  respondRedirect(req, safeRet)

proc handleApiAdminListReports*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireModOrAdmin(ctx)
  let st = req.queryParams["status"].strip().toLowerAscii
  if st.len > 0 and st notin ["open", "resolved", "dismissed", "all"]:
    raise errBadRequest("input.invalid", "status must be open, resolved, dismissed, or all")
  let page = parseAdminPage(req.queryParams["page"], 1, 1, 100_000)
  let perPage = parseAdminPage(req.queryParams["per_page"], 20, 1, 100)
  let res = state.store.listModerationReports(ReportQuery(
    status: st, page: page, perPage: perPage
  ))
  var items: seq[ModerationReportDto] = @[]
  for r in res.items:
    items.add(toReportDto(state.store, r))
  respondJson(req, 200, ReportListDto(items: items, total: res.total).toJson())

proc handleApiAdminResolveReport*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireModOrAdmin(ctx)
  requireCsrf(req, ctx)
  let repId = parseAdminId(req.pathParams["id"], "route.not_found")
  let repOpt = state.store.getModerationReportById(repId)
  if repOpt.isNone:
    raise errNotFound("route.not_found", "report not found")
  let rep = repOpt.get()

  var body: ResolveReportBody
  try:
    body = req.body.fromJson(ResolveReportBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")

  let action = if body.action.isSome: body.action.get().strip().toLowerAscii else: ""
  if action notin ["", "none", "lock_thread", "redact_comment", "redact_and_lock", "suspend_user"]:
    raise errBadRequest("input.invalid", "invalid moderation action")

  let nextStatus =
    if body.status.isSome: body.status.get().strip().toLowerAscii
    elif action.len > 0 and action != "none": "resolved"
    else: rep.status
  if nextStatus notin ["open", "resolved", "dismissed"]:
    raise errBadRequest("input.invalid", "status must be open, resolved, or dismissed")

  let note = if body.resolution_note.isSome: body.resolution_note.get().strip() else: rep.resolutionNote
  if note.len > 2000:
    raise errBadRequest("input.invalid", "resolution_note must be <= 2000 characters")

  let actor = ctx.user.get()
  let nowStr = state.config.nowIso()

  case action
  of "lock_thread":
    lockReportTargetThread(state, req, actor.id, rep, nowStr)
  of "redact_comment":
    redactReportTargetComment(state, req, actor.id, rep, note, nowStr)
  of "redact_and_lock":
    redactReportTargetComment(state, req, actor.id, rep, note, nowStr)
    lockReportTargetThread(state, req, actor.id, rep, nowStr)
  of "suspend_user":
    if actor.role != "admin":
      raise errForbidden("auth.forbidden", "admin permission required to suspend users")
    let targetUidOpt = resolveTargetAuthorId(state.store, rep)
    if targetUidOpt.isNone:
      raise errNotFound("user.not_found", "target user not found")
    let targetUid = targetUidOpt.get()
    if targetUid == actor.id:
      raise errBadRequest("input.invalid", "cannot suspend your own account")
    let targetUserOpt = state.store.getUserById(targetUid)
    if targetUserOpt.isNone:
      raise errNotFound("user.not_found", "target user not found")
    let targetUser = targetUserOpt.get()
    let reason = if note.len > 0: note else: "Suspended via moderation report #" & $rep.id
    discard state.store.updateUserRoleStatus(targetUser.id, targetUser.role, "suspended", reason)
    state.store.deleteSessionsForUser(targetUser.id)
    appendAdminAudit(state, req, actor.id, "admin.user.update", "user", $targetUser.id,
      %*{"status": "suspended", "ban_reason": reason, "report_id": rep.id})
  else:
    discard

  let updated = state.store.resolveModerationReport(rep.id, nextStatus, actor.id, note, nowStr)
  appendAdminAudit(state, req, actor.id, "admin.report.resolve", "report", $rep.id,
    %*{"status": nextStatus, "action": action, "resolution_note": note})
  respondJson(req, 200, toReportDto(state.store, updated).toJson())

proc handleApiAdminRedactComment*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireModOrAdmin(ctx)
  requireCsrf(req, ctx)
  let kindRaw = req.pathParams["kind"].strip().toLowerAscii
  let commentId = parseAdminId(req.pathParams["id"], "route.not_found")
  var reason = ""
  if req.body.strip().len > 0:
    try:
      reason = req.body.fromJson(RedactCommentBody).reason.strip()
    except CatchableError:
      raise errBadRequest("input.invalid", "malformed JSON body")
  if reason.len > 500:
    raise errBadRequest("input.invalid", "reason must be <= 500 characters")

  let nowStr = state.config.nowIso()
  var targetType = ""
  case kindRaw
  of "issue", "issue_comment":
    if not state.store.redactIssueComment(commentId, nowStr):
      raise errNotFound("route.not_found", "issue comment not found")
    targetType = "issue_comment"
  of "pr", "pull_request", "pr_comment":
    if not state.store.redactPrComment(commentId):
      raise errNotFound("route.not_found", "pull request comment not found")
    targetType = "pr_comment"
  else:
    raise errBadRequest("input.invalid", "comment kind must be issue or pr")

  appendAdminAudit(state, req, ctx.user.get().id, "admin.comment.redact",
    targetType, $commentId, %*{"reason": reason})
  respondNoContent(req)

proc handleGetAdminReportsPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  requireModOrAdmin(ctx)
  var st = req.queryParams["status"].strip().toLowerAscii
  if st notin ["open", "resolved", "dismissed", "all"]:
    st = "open"
  let page = parseAdminPage(req.queryParams["page"], 1, 1, 100_000)
  let perPage = 20
  let res = state.store.listModerationReports(ReportQuery(
    status: st, page: page, perPage: perPage
  ))
  var items: seq[AdminReportViewItem] = @[]
  for r in res.items:
    let desc = describeReportTarget(state.store, r.targetType, r.targetId)
    items.add(AdminReportViewItem(report: r, targetSummary: desc.summary, targetUrl: desc.url))
  respondHtml(req, 200, renderAdminReportsPage(ctx, items, res.total, st, page, perPage))
