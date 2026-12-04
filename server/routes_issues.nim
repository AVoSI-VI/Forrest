import std/[options, strutils, tables]

import jsony, mummy

import auth, config, errors, middleware, routes_repos_meta, vcs_service, views_collab, views_repo
import store/store_iface

type
  IssueDto* = object
    id*: int64
    number*: int64
    author*: string
    title*: string
    body*: string
    labels*: seq[string]
    state*: string
    is_locked*: bool
    comment_count*: int64
    created_at*: string
    updated_at*: string

  IssueCommentDto* = object
    id*: int64
    author*: string
    body*: string
    is_redacted*: bool
    created_at*: string
    updated_at*: string

  IssueListDto = object
    items: seq[IssueDto]
    total: int64

  IssueDetailDto = object
    id: int64
    number: int64
    author: string
    title: string
    body: string
    labels: seq[string]
    state: string
    is_locked: bool
    comment_count: int64
    created_at: string
    updated_at: string
    comments: seq[IssueCommentDto]

  CreateIssueBody = object
    title: string
    body: string
    labels: seq[string]

  PatchIssueBody = object
    title: Option[string]
    body: Option[string]
    labels: Option[seq[string]]
    state: Option[string]
    is_locked: Option[bool]

  CreateCommentBody = object
    body: string

proc isSiteModOrAdmin*(user: Option[UserRecord]): bool {.gcsafe.} =
  user.isSome and user.get().role in ["moderator", "admin"]

proc canModerateRepo*(store: Store, repo: RepoRecord,
    user: Option[UserRecord]): bool {.gcsafe.} =
  canWriteRepo(store, repo, user) or isSiteModOrAdmin(user)

proc loadCollabReadableRepo*(state: AppState, req: Request,
    ctx: AuthContext, featureEnabled: bool = true,
    featureMsg: string = ""): RepoRecord {.gcsafe.} =
  if featureMsg.len > 0:
    requireFeature(featureEnabled, featureMsg)
  let repo = loadReadableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  if repo.isQuarantined and not isSiteAdmin(ctx.user):
    raise errLocked("repo.quarantined", "repository is quarantined")
  if ctx.viaToken and repo.isPrivate:
    requireTokenScope(ctx, "repo:read")
  repo

proc loadCollabWritableRepo*(state: AppState, req: Request, ctx: AuthContext,
    formCsrf: string = "", featureEnabled: bool = true,
    featureMsg: string = ""): RepoRecord {.gcsafe.} =
  if featureMsg.len > 0:
    requireFeature(featureEnabled, featureMsg)
  requireAuth(ctx)
  requireCsrf(req, ctx, formCsrf)
  requireTokenScope(ctx, "repo:write")
  let repo = loadCollabReadableRepo(state, req, ctx)
  if repo.isArchived:
    raise errForbidden("repo.archived", "repository is archived")
  repo

proc loadIssueReadableRepo(state: AppState, req: Request,
    ctx: AuthContext): RepoRecord {.gcsafe.} =
  loadCollabReadableRepo(state, req, ctx, ctx.switches.issuesEnabled, "issues are disabled")

proc loadIssueWritableRepo(state: AppState, req: Request, ctx: AuthContext,
    formCsrf: string = ""): RepoRecord {.gcsafe.} =
  loadCollabWritableRepo(state, req, ctx, formCsrf, ctx.switches.issuesEnabled, "issues are disabled")

proc parseCollabNumber*(raw, notFoundCode: string): int64 {.gcsafe.} =
  try:
    let n = parseBiggestInt(raw.strip())
    if n < 1:
      raise errNotFound(notFoundCode, "not found")
    return n
  except ValueError:
    raise errNotFound(notFoundCode, "not found")

proc parseCollabPage*(raw: string, defaultVal, minVal, maxVal: int): int {.gcsafe.} =
  if raw.len == 0:
    return defaultVal
  try:
    let v = parseInt(raw.strip())
    max(minVal, min(v, maxVal))
  except ValueError:
    defaultVal

proc validateTitle*(raw: string): string {.gcsafe.} =
  let trimmed = raw.strip()
  if trimmed.len < 1 or trimmed.len > 200:
    raise errBadRequest("input.invalid", "title must be 1..200 characters")
  for ch in trimmed:
    if ord(ch) < 32 or ord(ch) == 127:
      raise errBadRequest("input.invalid", "title cannot contain control characters")
  trimmed

proc validateBody*(raw: string): string {.gcsafe.} =
  if raw.len > 32_768:
    raise errBadRequest("input.invalid", "body must be <= 32768 bytes")
  raw

proc validateCommentBody*(raw: string): string {.gcsafe.} =
  let trimmed = raw.strip()
  if trimmed.len < 1 or raw.len > 16_384:
    raise errBadRequest("input.invalid", "comment body must be 1..16384 bytes")
  raw

proc validateLabels*(rawLabels: seq[string]): seq[string] {.gcsafe.} =
  var seen: seq[string] = @[]
  for item in rawLabels:
    let t = item.strip()
    if t.len == 0:
      continue
    if t.len > 50:
      raise errBadRequest("input.invalid", "label must be <= 50 characters")
    for ch in t:
      if ord(ch) < 32 or ord(ch) == 127:
        raise errBadRequest("input.invalid", "label cannot contain control characters")
    let low = t.toLowerAscii
    if low notin seen:
      if result.len >= 20:
        raise errBadRequest("input.invalid", "at most 20 labels are allowed")
      seen.add(low)
      result.add(t)

proc parseLabelsCsv*(raw: string): seq[string] {.gcsafe.} =
  if raw.strip().len == 0:
    return @[]
  var parts: seq[string] = @[]
  for seg in raw.split(','):
    let t = seg.strip()
    if t.len > 0:
      parts.add(t)
  validateLabels(parts)

proc toIssueDto(r: IssueRecord): IssueDto {.gcsafe.} =
  IssueDto(
    id: r.id, number: r.number, author: r.authorName, title: r.title,
    body: r.body, labels: r.labels, state: r.state, is_locked: r.isLocked,
    comment_count: r.commentCount, created_at: r.createdAt, updated_at: r.updatedAt
  )

proc toIssueCommentDto(c: IssueCommentRecord): IssueCommentDto {.gcsafe.} =
  let bodyTxt = if c.isRedacted: "[redacted]" else: c.body
  IssueCommentDto(
    id: c.id, author: c.authorName, body: bodyTxt, is_redacted: c.isRedacted,
    created_at: c.createdAt, updated_at: c.updatedAt
  )

# JSON API handlers
proc handleApiListIssues*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadIssueReadableRepo(state, req, ctx)
  let st = req.queryParams["state"].strip().toLowerAscii
  if st.len > 0 and st notin ["open", "closed", "all"]:
    raise errBadRequest("input.invalid", "state must be open, closed, or all")
  let page = parseCollabPage(req.queryParams["page"], 1, 1, 100_000)
  let perPage = parseCollabPage(req.queryParams["per_page"], 20, 1, 100)
  let res = state.store.listIssues(IssueQuery(
    repoId: repo.id, state: st, label: req.queryParams["label"].strip(),
    q: req.queryParams["q"].strip(), page: page, perPage: perPage
  ))
  var items: seq[IssueDto] = @[]
  for r in res.items:
    items.add(toIssueDto(r))
  respondJson(req, 200, IssueListDto(items: items, total: res.total).toJson())

proc handleApiCreateIssue*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  let repo = loadIssueWritableRepo(state, req, ctx)
  var body: CreateIssueBody
  try:
    body = req.body.fromJson(CreateIssueBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")
  let title = validateTitle(body.title)
  let desc = validateBody(body.body)
  let labels = validateLabels(body.labels)
  let created = state.store.createIssue(repo.id, ctx.user.get().id, title, desc,
    labels, state.config.nowIso())
  respondJson(req, 201, toIssueDto(created).toJson())

proc handleApiGetIssue*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadIssueReadableRepo(state, req, ctx)
  let num = parseCollabNumber(req.pathParams["num"], "issue.not_found")
  let issOpt = state.store.getIssueByNumber(repo.id, num)
  if issOpt.isNone:
    raise errNotFound("issue.not_found", "issue not found")
  let iss = issOpt.get()
  var cDtos: seq[IssueCommentDto] = @[]
  for c in state.store.listIssueComments(iss.id):
    cDtos.add(toIssueCommentDto(c))
  let dto = IssueDetailDto(
    id: iss.id, number: iss.number, author: iss.authorName, title: iss.title,
    body: iss.body, labels: iss.labels, state: iss.state, is_locked: iss.isLocked,
    comment_count: cDtos.len.int64, created_at: iss.createdAt, updated_at: iss.updatedAt,
    comments: cDtos
  )
  respondJson(req, 200, dto.toJson())

proc handleApiPatchIssue*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  let repo = loadIssueWritableRepo(state, req, ctx)
  let num = parseCollabNumber(req.pathParams["num"], "issue.not_found")
  let issOpt = state.store.getIssueByNumber(repo.id, num)
  if issOpt.isNone:
    raise errNotFound("issue.not_found", "issue not found")
  let iss = issOpt.get()
  let user = ctx.user.get()
  let canMod = canModerateRepo(state.store, repo, ctx.user)
  let isAuthor = user.id == iss.authorId
  if not canMod and not isAuthor:
    raise errForbidden("auth.forbidden", "only the issue author, repo writer, or moderator can edit this issue")

  var body: PatchIssueBody
  try:
    body = req.body.fromJson(PatchIssueBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")

  if body.is_locked.isSome and body.is_locked.get() != iss.isLocked and not canMod:
    raise errForbidden("auth.forbidden", "write or moderator permission required to lock or unlock issues")
  if iss.isLocked and not canMod:
    raise errLocked("thread.locked", "issue conversation is locked")

  let nextTitle = if body.title.isSome: validateTitle(body.title.get()) else: iss.title
  let nextBody = if body.body.isSome: validateBody(body.body.get()) else: iss.body
  let nextLabels = if body.labels.isSome: validateLabels(body.labels.get()) else: iss.labels
  let nextState = if body.state.isSome: body.state.get().strip().toLowerAscii else: iss.state
  if nextState notin ["open", "closed"]:
    raise errBadRequest("input.invalid", "state must be open or closed")
  let nextLocked = if body.is_locked.isSome: body.is_locked.get() else: iss.isLocked

  let updated = state.store.updateIssue(repo.id, num, nextTitle, nextBody,
    nextLabels, nextState, nextLocked, state.config.nowIso())
  respondJson(req, 200, toIssueDto(updated).toJson())

proc handleApiCreateIssueComment*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  let repo = loadIssueWritableRepo(state, req, ctx)
  let num = parseCollabNumber(req.pathParams["num"], "issue.not_found")
  let issOpt = state.store.getIssueByNumber(repo.id, num)
  if issOpt.isNone:
    raise errNotFound("issue.not_found", "issue not found")
  let iss = issOpt.get()
  if iss.isLocked:
    raise errLocked("thread.locked", "issue conversation is locked")
  var body: CreateCommentBody
  try:
    body = req.body.fromJson(CreateCommentBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")
  let cleanBody = validateCommentBody(body.body)
  let created = state.store.createIssueComment(iss.id, ctx.user.get().id,
    cleanBody, state.config.nowIso())
  respondJson(req, 201, toIssueCommentDto(created).toJson())

# HTML page handlers
proc handleGetIssuesPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadIssueReadableRepo(state, req, ctx)
  let refs = listRepoRefs(repo.diskPath)
  var st = req.queryParams["state"].strip().toLowerAscii
  if st notin ["open", "closed", "all"]:
    st = "open"
  let label = req.queryParams["label"].strip()
  let q = req.queryParams["q"].strip()
  let page = parseCollabPage(req.queryParams["page"], 1, 1, 100_000)
  let perPage = 20
  let res = state.store.listIssues(IssueQuery(
    repoId: repo.id, state: st, label: label, q: q, page: page, perPage: perPage
  ))
  let cloneUrl = repoCloneUrl(state, req, repo)
  let canManage = canAdminRepo(state.store, repo, ctx.user)
  respondHtml(req, 200, renderIssuesListPage(ctx, repo, refs, res, st, label, q,
    page, perPage, cloneUrl, canManage))

proc handleGetNewIssuePage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let repo = loadIssueReadableRepo(state, req, ctx)
  if repo.isArchived:
    raise errForbidden("repo.archived", "repository is archived")
  let refs = listRepoRefs(repo.diskPath)
  let cloneUrl = repoCloneUrl(state, req, repo)
  let canManage = canAdminRepo(state.store, repo, ctx.user)
  respondHtml(req, 200, renderNewIssuePage(ctx, repo, refs, "", "", "", cloneUrl, canManage))

proc handlePostNewIssuePage*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let form = parseFormBody(req.body)
  let repo = loadIssueWritableRepo(state, req, ctx, form.getOrDefault("_csrf"))
  let titleRaw = form.getOrDefault("title")
  let bodyRaw = form.getOrDefault("body")
  let labelsRaw = form.getOrDefault("labels")
  try:
    let created = state.store.createIssue(repo.id, ctx.user.get().id,
      validateTitle(titleRaw), validateBody(bodyRaw), parseLabelsCsv(labelsRaw),
      state.config.nowIso())
    respondRedirect(req, repoBasePath(repo) & "/issues/" & $created.number)
  except AppError as e:
    let refs = listRepoRefs(repo.diskPath)
    let cloneUrl = repoCloneUrl(state, req, repo)
    let canManage = canAdminRepo(state.store, repo, ctx.user)
    respondHtml(req, e.status, renderNewIssuePage(ctx, repo, refs, titleRaw,
      bodyRaw, labelsRaw, cloneUrl, canManage, errorMsg = e.msg))

proc handleGetIssueDetailPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadIssueReadableRepo(state, req, ctx)
  let num = parseCollabNumber(req.pathParams["num"], "issue.not_found")
  let issOpt = state.store.getIssueByNumber(repo.id, num)
  if issOpt.isNone:
    raise errNotFound("issue.not_found", "issue not found")
  let iss = issOpt.get()
  let comments = state.store.listIssueComments(iss.id)
  let refs = listRepoRefs(repo.diskPath)
  let cloneUrl = repoCloneUrl(state, req, repo)
  let canManage = canAdminRepo(state.store, repo, ctx.user)
  let canMod = canModerateRepo(state.store, repo, ctx.user)
  let canEdit = canMod or (ctx.user.isSome and ctx.user.get().id == iss.authorId)
  respondHtml(req, 200, renderIssueDetailPage(ctx, repo, refs, iss, comments,
    cloneUrl, canManage, canEdit, canMod))

proc handlePostIssueCommentPage*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let form = parseFormBody(req.body)
  let repo = loadIssueWritableRepo(state, req, ctx, form.getOrDefault("_csrf"))
  let num = parseCollabNumber(req.pathParams["num"], "issue.not_found")
  let issOpt = state.store.getIssueByNumber(repo.id, num)
  if issOpt.isNone:
    raise errNotFound("issue.not_found", "issue not found")
  let iss = issOpt.get()
  if iss.isLocked:
    raise errLocked("thread.locked", "issue conversation is locked")
  let cleanBody = validateCommentBody(form.getOrDefault("body"))
  discard state.store.createIssueComment(iss.id, ctx.user.get().id, cleanBody, state.config.nowIso())
  respondRedirect(req, repoBasePath(repo) & "/issues/" & $num)

proc handlePostIssueStatePage*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let form = parseFormBody(req.body)
  let repo = loadIssueWritableRepo(state, req, ctx, form.getOrDefault("_csrf"))
  let num = parseCollabNumber(req.pathParams["num"], "issue.not_found")
  let issOpt = state.store.getIssueByNumber(repo.id, num)
  if issOpt.isNone:
    raise errNotFound("issue.not_found", "issue not found")
  let iss = issOpt.get()
  let canMod = canModerateRepo(state.store, repo, ctx.user)
  let isAuthor = ctx.user.get().id == iss.authorId
  if not canMod and not isAuthor:
    raise errForbidden("auth.forbidden", "permission denied")

  var nextState = iss.state
  var nextLocked = iss.isLocked
  var nextLabels = iss.labels

  let reqState = form.getOrDefault("state").strip().toLowerAscii
  if reqState.len > 0:
    if iss.isLocked and not canMod:
      raise errLocked("thread.locked", "issue conversation is locked")
    if reqState notin ["open", "closed"]:
      raise errBadRequest("input.invalid", "state must be open or closed")
    nextState = reqState

  let lockAction = form.getOrDefault("lock_action").strip().toLowerAscii
  if lockAction.len > 0:
    if not canMod:
      raise errForbidden("auth.forbidden", "moderator or write permission required")
    nextLocked = lockAction == "lock"

  if form.getOrDefault("update_labels") == "1":
    if not canMod:
      raise errForbidden("auth.forbidden", "moderator or write permission required")
    nextLabels = parseLabelsCsv(form.getOrDefault("labels"))

  discard state.store.updateIssue(repo.id, num, iss.title, iss.body, nextLabels,
    nextState, nextLocked, state.config.nowIso())
  respondRedirect(req, repoBasePath(repo) & "/issues/" & $num)
