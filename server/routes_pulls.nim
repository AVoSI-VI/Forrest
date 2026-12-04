import std/[locks, options, strutils, tables]

import jsony, mummy

import ../lib/[repopath, serializeinteractions]
import auth, config, errors, middleware, routes_issues, routes_repos_meta, vcs_service, views_pulls, views_repo
import store/store_iface

type
  PullRequestDto* = object
    id*: int64
    number*: int64
    author*: string
    title*: string
    body*: string
    source_branch*: string
    target_branch*: string
    state*: string
    merge_commit_oid*: string
    is_locked*: bool
    comment_count*: int64
    created_at*: string
    updated_at*: string

  PrCommentDto* = object
    id*: int64
    author*: string
    file_path*: string
    line_num*: int
    body*: string
    is_redacted*: bool
    created_at*: string

  PullListDto = object
    items: seq[PullRequestDto]
    total: int64

  PullDetailDto = object
    id: int64
    number: int64
    author: string
    title: string
    body: string
    source_branch: string
    target_branch: string
    state: string
    merge_commit_oid: string
    is_locked: bool
    comment_count: int64
    created_at: string
    updated_at: string
    mergeable: bool
    merge_strategy: string
    conflicts: seq[string]
    source_oid: string
    target_oid: string
    base_oid: string
    commits: seq[CommitSummaryDto]
    files_changed: int
    additions: int
    deletions: int
    files: seq[CommitFileDiffDto]
    comments: seq[PrCommentDto]

  CreatePullBody = object
    title: string
    body: string
    source_branch: string
    target_branch: string

  PatchPullBody = object
    title: Option[string]
    body: Option[string]
    state: Option[string]
    is_locked: Option[bool]

  CreatePrCommentBody = object
    body: string
    file_path: string
    line_num: int

  MergePullBody = object
    message: string

  MergePullResp = object
    merged: bool
    strategy: string
    merge_commit_oid: string
    pull: PullRequestDto

proc toPullDto(r: PullRequestRecord): PullRequestDto {.gcsafe.} =
  PullRequestDto(
    id: r.id, number: r.number, author: r.authorName, title: r.title,
    body: r.body, source_branch: r.sourceBranch, target_branch: r.targetBranch,
    state: r.state, merge_commit_oid: r.mergeCommitOid, is_locked: r.isLocked,
    comment_count: r.commentCount, created_at: r.createdAt, updated_at: r.updatedAt
  )

proc toPrCommentDto(c: PrCommentRecord): PrCommentDto {.gcsafe.} =
  let bodyTxt = if c.isRedacted: "[redacted]" else: c.body
  PrCommentDto(
    id: c.id, author: c.authorName, file_path: c.filePath, line_num: c.lineNum,
    body: bodyTxt, is_redacted: c.isRedacted, created_at: c.createdAt
  )

proc buildPreviewForPr(repo: RepoRecord, pr: PullRequestRecord): PrPreview {.gcsafe.} =
  if pr.state == "merged" and pr.mergeCommitOid.len > 0:
    return preview_merged_pr(repo.diskPath, pr.sourceBranch, pr.targetBranch, pr.mergeCommitOid)
  preview_pr_merge(repo.diskPath, pr.sourceBranch, pr.targetBranch)

proc validateNewPullBranches(repo: RepoRecord, rawSource,
    rawTarget: string): tuple[source, target: string] {.gcsafe.} =
  let src = rawSource.strip()
  let tgt = if rawTarget.strip().len > 0: rawTarget.strip() else: repo.defaultBranch
  if not is_valid_ref_name(src) or not is_valid_ref_name(tgt):
    raise errBadRequest("input.invalid", "invalid source_branch or target_branch name")
  if src == tgt:
    raise errBadRequest("input.invalid", "source_branch and target_branch must differ")
  let branches = return_branches_as_table(repo.diskPath)
  if not branches.hasKey(src):
    raise errNotFound("ref.not_found", "source branch not found: " & src)
  if not branches.hasKey(tgt):
    raise errNotFound("ref.not_found", "target branch not found: " & tgt)
  if branches[src].len == 0:
    raise errBadRequest("input.invalid", "source branch has no commits")
  (src, tgt)

proc validatePrCommentLocation(rawPath: string, lineNum: int): tuple[path: string, line: int] {.gcsafe.} =
  let trimmed = rawPath.strip()
  if trimmed.len == 0:
    if lineNum != 0:
      raise errBadRequest("input.invalid", "line_num requires file_path")
    return ("", 0)
  let key = parseRepoPath(trimmed, allowEmpty = false)
  if lineNum < 0 or lineNum > 10_000_000:
    raise errBadRequest("input.invalid", "invalid line_num")
  (displayPath(key), lineNum)

proc mergePullCore(state: AppState, repo: RepoRecord, user: UserRecord,
    num: int64, message: string): tuple[res: PrMergeResult, updated: PullRequestRecord] {.gcsafe.} =
  if not canWriteRepo(state.store, repo, some(user)):
    raise errForbidden("auth.forbidden", "write permission required to merge pull requests")
  if message.len > 1000:
    raise errBadRequest("input.invalid", "merge message must be <= 1000 bytes")

  withRepoWriteLock(state.repoLocks, repo.diskPath):
    let prOpt = state.store.getPullRequestByNumber(repo.id, num)
    if prOpt.isNone:
      raise errNotFound("pull.not_found", "pull request not found")
    let pr = prOpt.get()
    if pr.state != "open":
      raise errConflict("pull.conflict", "pull request is not open")
    let nowStr = state.config.nowIso()
    let mergeRes = execute_pr_merge(
      repo.diskPath, pr.number, pr.sourceBranch, pr.targetBranch,
      message, user.username, user.email, nowStr
    )
    let updatedPr = state.store.updatePullRequest(
      repo.id, pr.number, pr.title, pr.body, "merged",
      mergeRes.merge_commit_oid, pr.isLocked, nowStr
    )
    discard state.store.updateRepo(repo.id, repo.description, repo.isPrivate,
      repo.defaultBranch, nowStr)
    return (mergeRes, updatedPr)

proc loadPullReadableRepo(state: AppState, req: Request,
    ctx: AuthContext): RepoRecord {.gcsafe.} =
  loadCollabReadableRepo(state, req, ctx, ctx.switches.pullsEnabled, "pull requests are disabled")

proc loadPullWritableRepo(state: AppState, req: Request, ctx: AuthContext,
    formCsrf: string = ""): RepoRecord {.gcsafe.} =
  loadCollabWritableRepo(state, req, ctx, formCsrf, ctx.switches.pullsEnabled, "pull requests are disabled")

# JSON API handlers
proc handleApiCompare*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadPullReadableRepo(state, req, ctx)
  let src = req.queryParams["source"].strip()
  let tgtRaw = req.queryParams["target"].strip()
  let tgt = if tgtRaw.len > 0: tgtRaw else: repo.defaultBranch
  if src.len == 0:
    raise errBadRequest("input.invalid", "source query parameter is required")
  let preview = preview_pr_merge(repo.diskPath, src, tgt)
  respondJson(req, 200, preview.toJson())

proc handleApiListPulls*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadPullReadableRepo(state, req, ctx)
  let st = req.queryParams["state"].strip().toLowerAscii
  if st.len > 0 and st notin ["open", "merged", "closed", "all"]:
    raise errBadRequest("input.invalid", "state must be open, merged, closed, or all")
  let page = parseCollabPage(req.queryParams["page"], 1, 1, 100_000)
  let perPage = parseCollabPage(req.queryParams["per_page"], 20, 1, 100)
  let res = state.store.listPullRequests(PullQuery(
    repoId: repo.id, state: st, page: page, perPage: perPage
  ))
  var items: seq[PullRequestDto] = @[]
  for r in res.items:
    items.add(toPullDto(r))
  respondJson(req, 200, PullListDto(items: items, total: res.total).toJson())

proc handleApiCreatePull*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  let repo = loadPullWritableRepo(state, req, ctx)
  var body: CreatePullBody
  try:
    body = req.body.fromJson(CreatePullBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")
  let title = validateTitle(body.title)
  let desc = validateBody(body.body)
  let br = validateNewPullBranches(repo, body.source_branch, body.target_branch)
  let created = state.store.createPullRequest(repo.id, ctx.user.get().id, title,
    desc, br.source, br.target, state.config.nowIso())
  respondJson(req, 201, toPullDto(created).toJson())

proc loadPrOrNotFound(state: AppState, repoId: int64,
    rawNum: string): PullRequestRecord {.gcsafe.} =
  let num = parseCollabNumber(rawNum, "pull.not_found")
  let prOpt = state.store.getPullRequestByNumber(repoId, num)
  if prOpt.isNone:
    raise errNotFound("pull.not_found", "pull request not found")
  prOpt.get()

proc buildComparePreview(diskPath, source,
    target: string): tuple[hasPreview: bool, preview: PrPreview] {.gcsafe.} =
  if source.len > 0 and target.len > 0 and source != target:
    return (true, preview_pr_merge(diskPath, source, target))
  (false, PrPreview())

proc respondPullDetailHtml(state: AppState, req: Request, ctx: AuthContext,
    repo: RepoRecord, pr: PullRequestRecord, tab, diffMode: string,
    status: int = 200, flashErr: string = "") {.gcsafe.} =
  let comments = state.store.listPrComments(pr.id)
  let preview = buildPreviewForPr(repo, pr)
  let refs = listRepoRefs(repo.diskPath)
  let cloneUrl = repoCloneUrl(state, req, repo)
  let canManage = canAdminRepo(state.store, repo, ctx.user)
  let canWrite = canWriteRepo(state.store, repo, ctx.user)
  let canMod = canModerateRepo(state.store, repo, ctx.user)
  let canEdit = canMod or (ctx.user.isSome and ctx.user.get().id == pr.authorId)
  respondHtml(req, status, renderPullDetailPage(ctx, repo, refs, pr, comments,
    preview, tab, diffMode, cloneUrl, canManage, canWrite, canEdit, canMod,
    flashErr = flashErr))

proc handleApiGetPull*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadPullReadableRepo(state, req, ctx)
  let pr = loadPrOrNotFound(state, repo.id, req.pathParams["num"])
  let preview = buildPreviewForPr(repo, pr)
  var cDtos: seq[PrCommentDto] = @[]
  for c in state.store.listPrComments(pr.id):
    cDtos.add(toPrCommentDto(c))
  let dto = PullDetailDto(
    id: pr.id, number: pr.number, author: pr.authorName, title: pr.title,
    body: pr.body, source_branch: pr.sourceBranch, target_branch: pr.targetBranch,
    state: pr.state, merge_commit_oid: pr.mergeCommitOid, is_locked: pr.isLocked,
    comment_count: cDtos.len.int64, created_at: pr.createdAt, updated_at: pr.updatedAt,
    mergeable: preview.mergeable, merge_strategy: preview.merge_strategy,
    conflicts: preview.conflicts, source_oid: preview.source_oid,
    target_oid: preview.target_oid, base_oid: preview.base_oid,
    commits: preview.commits, files_changed: preview.files_changed,
    additions: preview.additions, deletions: preview.deletions,
    files: preview.files, comments: cDtos
  )
  respondJson(req, 200, dto.toJson())

proc handleApiPatchPull*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  let repo = loadPullWritableRepo(state, req, ctx)
  let pr = loadPrOrNotFound(state, repo.id, req.pathParams["num"])
  let canMod = canModerateRepo(state.store, repo, ctx.user)
  let isAuthor = ctx.user.get().id == pr.authorId
  if not canMod and not isAuthor:
    raise errForbidden("auth.forbidden", "only the PR author, repo writer, or moderator can edit this pull request")

  var body: PatchPullBody
  try:
    body = req.body.fromJson(PatchPullBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")

  if body.is_locked.isSome and body.is_locked.get() != pr.isLocked and not canMod:
    raise errForbidden("auth.forbidden", "write or moderator permission required to lock or unlock pull requests")
  if pr.isLocked and not canMod:
    raise errLocked("thread.locked", "pull request conversation is locked")

  let nextTitle = if body.title.isSome: validateTitle(body.title.get()) else: pr.title
  let nextBody = if body.body.isSome: validateBody(body.body.get()) else: pr.body
  var nextState = pr.state
  if body.state.isSome:
    let st = body.state.get().strip().toLowerAscii
    if pr.state == "merged" and st != "merged":
      raise errConflict("pull.conflict", "cannot change state of a merged pull request")
    if st notin ["open", "closed"]:
      raise errBadRequest("input.invalid", "state must be open or closed")
    nextState = st
  let nextLocked = if body.is_locked.isSome: body.is_locked.get() else: pr.isLocked

  let updated = state.store.updatePullRequest(repo.id, pr.number, nextTitle, nextBody,
    nextState, pr.mergeCommitOid, nextLocked, state.config.nowIso())
  respondJson(req, 200, toPullDto(updated).toJson())

proc handleApiCreatePrComment*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  let repo = loadPullWritableRepo(state, req, ctx)
  let pr = loadPrOrNotFound(state, repo.id, req.pathParams["num"])
  if pr.isLocked:
    raise errLocked("thread.locked", "pull request conversation is locked")
  var body: CreatePrCommentBody
  try:
    body = req.body.fromJson(CreatePrCommentBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")
  let cleanBody = validateCommentBody(body.body)
  let loc = validatePrCommentLocation(body.file_path, body.line_num)
  let created = state.store.createPrComment(pr.id, ctx.user.get().id,
    loc.path, loc.line, cleanBody, state.config.nowIso())
  respondJson(req, 201, toPrCommentDto(created).toJson())

proc handleApiMergePull*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  let repo = loadPullWritableRepo(state, req, ctx)
  let num = parseCollabNumber(req.pathParams["num"], "pull.not_found")
  var msg = ""
  if req.body.strip().len > 0:
    try:
      msg = req.body.fromJson(MergePullBody).message
    except CatchableError:
      raise errBadRequest("input.invalid", "malformed JSON body")
  let merged = mergePullCore(state, repo, ctx.user.get(), num, msg)
  let resp = MergePullResp(
    merged: true,
    strategy: merged.res.strategy,
    merge_commit_oid: merged.res.merge_commit_oid,
    pull: toPullDto(merged.updated)
  )
  respondJson(req, 200, resp.toJson())

# HTML page handlers
proc handleGetPullsPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadPullReadableRepo(state, req, ctx)
  let refs = listRepoRefs(repo.diskPath)
  var st = req.queryParams["state"].strip().toLowerAscii
  if st notin ["open", "merged", "closed", "all"]:
    st = "open"
  let page = parseCollabPage(req.queryParams["page"], 1, 1, 100_000)
  let perPage = 20
  let res = state.store.listPullRequests(PullQuery(
    repoId: repo.id, state: st, page: page, perPage: perPage
  ))
  let cloneUrl = repoCloneUrl(state, req, repo)
  let canManage = canAdminRepo(state.store, repo, ctx.user)
  respondHtml(req, 200, renderPullsListPage(ctx, repo, refs, res, st, page,
    perPage, cloneUrl, canManage))

proc pickDefaultCompareBranches(refs: RepoRefs, defaultBranch,
    reqSource, reqTarget: string): tuple[source, target: string] {.gcsafe.} =
  let target = if reqTarget.len > 0: reqTarget else: defaultBranch
  var source = reqSource
  if source.len == 0:
    for b in refs.branches:
      if b.name != target and b.oid.len > 0:
        source = b.name
        break
    if source.len == 0 and refs.branches.len > 0:
      source = refs.branches[0].name
  (source, target)

proc handleGetNewPullPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let repo = loadPullReadableRepo(state, req, ctx)
  if repo.isArchived:
    raise errForbidden("repo.archived", "repository is archived")
  let refs = listRepoRefs(repo.diskPath)
  let picked = pickDefaultCompareBranches(refs, repo.defaultBranch,
    req.queryParams["source"].strip(), req.queryParams["target"].strip())
  let cmp = buildComparePreview(repo.diskPath, picked.source, picked.target)
  let cloneUrl = repoCloneUrl(state, req, repo)
  let canManage = canAdminRepo(state.store, repo, ctx.user)
  respondHtml(req, 200, renderNewPullPage(ctx, repo, refs, picked.source,
    picked.target, "", "", cmp.hasPreview, cmp.preview, cloneUrl, canManage))

template requireHtmlPost(state: AppState, req: Request, ctxSym, formSym, repoSym: untyped) =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctxSym = resolveAuth(state, req)
  if not ctxSym.authenticated:
    respondRedirect(req, "/login")
    return
  let formSym = parseFormBody(req.body)
  let repoSym = loadPullWritableRepo(state, req, ctxSym, formSym.getOrDefault("_csrf"))

proc handlePostNewPullPage*(state: AppState, req: Request) {.gcsafe.} =
  requireHtmlPost(state, req, ctx, form, repo)
  let srcRaw = form.getOrDefault("source_branch")
  let tgtRaw = form.getOrDefault("target_branch")
  let titleRaw = form.getOrDefault("title")
  let bodyRaw = form.getOrDefault("body")
  try:
    let br = validateNewPullBranches(repo, srcRaw, tgtRaw)
    let created = state.store.createPullRequest(repo.id, ctx.user.get().id,
      validateTitle(titleRaw), validateBody(bodyRaw), br.source, br.target,
      state.config.nowIso())
    respondRedirect(req, repoBasePath(repo) & "/pulls/" & $created.number)
  except AppError as e:
    let refs = listRepoRefs(repo.diskPath)
    let cloneUrl = repoCloneUrl(state, req, repo)
    let canManage = canAdminRepo(state.store, repo, ctx.user)
    let cmp = buildComparePreview(repo.diskPath, srcRaw, tgtRaw)
    respondHtml(req, e.status, renderNewPullPage(ctx, repo, refs, srcRaw, tgtRaw,
      titleRaw, bodyRaw, cmp.hasPreview, cmp.preview, cloneUrl, canManage, errorMsg = e.msg))

proc handleGetPullDetailPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadPullReadableRepo(state, req, ctx)
  let pr = loadPrOrNotFound(state, repo.id, req.pathParams["num"])
  var tab = req.queryParams["tab"].strip().toLowerAscii
  if tab notin ["conversation", "commits", "files"]:
    tab = "conversation"
  let diffParam = req.queryParams["diff"].strip().toLowerAscii
  let diffMode = if diffParam in ["unified", "split"]: diffParam else: ctx.switches.diffStyle
  respondPullDetailHtml(state, req, ctx, repo, pr, tab, diffMode)

proc handlePostPrCommentPage*(state: AppState, req: Request) {.gcsafe.} =
  requireHtmlPost(state, req, ctx, form, repo)
  let pr = loadPrOrNotFound(state, repo.id, req.pathParams["num"])
  if pr.isLocked:
    raise errLocked("thread.locked", "pull request conversation is locked")
  let cleanBody = validateCommentBody(form.getOrDefault("body"))
  var lineNum = 0
  let rawLine = form.getOrDefault("line_num").strip()
  if rawLine.len > 0:
    try:
      lineNum = parseInt(rawLine)
    except ValueError:
      raise errBadRequest("input.invalid", "invalid line_num")
  let loc = validatePrCommentLocation(form.getOrDefault("file_path"), lineNum)
  discard state.store.createPrComment(pr.id, ctx.user.get().id, loc.path,
    loc.line, cleanBody, state.config.nowIso())
  respondRedirect(req, repoBasePath(repo) & "/pulls/" & $pr.number)

proc handlePostPullStatePage*(state: AppState, req: Request) {.gcsafe.} =
  requireHtmlPost(state, req, ctx, form, repo)
  let pr = loadPrOrNotFound(state, repo.id, req.pathParams["num"])
  let canMod = canModerateRepo(state.store, repo, ctx.user)
  let isAuthor = ctx.user.get().id == pr.authorId
  if not canMod and not isAuthor:
    raise errForbidden("auth.forbidden", "permission denied")

  var nextState = pr.state
  var nextLocked = pr.isLocked
  let reqState = form.getOrDefault("state").strip().toLowerAscii
  if reqState.len > 0:
    if pr.isLocked and not canMod:
      raise errLocked("thread.locked", "pull request conversation is locked")
    if pr.state == "merged" and reqState != "merged":
      raise errConflict("pull.conflict", "cannot change state of a merged pull request")
    if reqState notin ["open", "closed"]:
      raise errBadRequest("input.invalid", "state must be open or closed")
    nextState = reqState

  let lockAction = form.getOrDefault("lock_action").strip().toLowerAscii
  if lockAction.len > 0:
    if not canMod:
      raise errForbidden("auth.forbidden", "moderator or write permission required")
    nextLocked = lockAction == "lock"

  discard state.store.updatePullRequest(repo.id, pr.number, pr.title, pr.body,
    nextState, pr.mergeCommitOid, nextLocked, state.config.nowIso())
  respondRedirect(req, repoBasePath(repo) & "/pulls/" & $pr.number)

proc handlePostPullMergePage*(state: AppState, req: Request) {.gcsafe.} =
  requireHtmlPost(state, req, ctx, form, repo)
  let num = parseCollabNumber(req.pathParams["num"], "pull.not_found")
  try:
    discard mergePullCore(state, repo, ctx.user.get(), num, form.getOrDefault("message"))
    respondRedirect(req, repoBasePath(repo) & "/pulls/" & $num)
  except AppError as e:
    let prOpt = state.store.getPullRequestByNumber(repo.id, num)
    if prOpt.isNone:
      raise e
    respondPullDetailHtml(state, req, ctx, repo, prOpt.get(), "conversation",
      "unified", status = e.status, flashErr = e.msg)
