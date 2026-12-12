import std/strutils

import jsony, mummy

import auth, errors, middleware, routes_repos_meta, vcs_service, views_repo
import store/store_iface

type
  ApiTreeDto = object
    `ref`: string
    commit_oid: string
    path: string
    empty: bool
    entries: seq[TreeEntryDto]
    readme_name: string

  ApiBlobDto = object
    `ref`: string
    commit_oid: string
    oid: string
    path: string
    kind: string
    mode: string
    symlink_target: string
    size: int
    is_binary: bool
    truncated: bool
    content: string
    history: seq[OidRevisionDto]

  ApiCommitsDto = object
    `ref`: string
    commit_oid: string
    path: string
    items: seq[CommitSummaryDto]
    has_more: bool

  ApiBlameDto = object
    `ref`: string
    commit_oid: string
    path: string
    is_binary: bool
    lines: seq[BlameLineDto]

  ApiGrepDto = object
    `ref`: string
    commit_oid: string
    query: string
    matches: seq[GrepMatchDto]
    binary_paths: seq[string]
    truncated: bool

proc parseIntParam(raw: string, defaultVal, minVal, maxVal: int): int {.gcsafe.} =
  if raw.len == 0:
    return defaultVal
  try:
    let v = parseInt(raw.strip())
    max(minVal, min(v, maxVal))
  except ValueError:
    raise errBadRequest("input.invalid", "invalid numeric query parameter")

proc parseBoolParam(raw: string): bool {.gcsafe.} =
  raw.strip().toLowerAscii in ["1", "true", "yes", "on"]

proc sanitizeFilenameHeader(name: string): string {.gcsafe.} =
  result = newStringOfCap(name.len)
  for ch in name:
    if ch in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '.', '_', '-'}:
      result.add(ch)
    else:
      result.add('_')
  if result.len == 0:
    result = "blob"

proc respondRawBlob(req: Request, raw: RawBlobResult) {.gcsafe.} =
  var headers: HttpHeaders
  headers["Content-Type"] = if raw.is_binary: "application/octet-stream" else: "text/plain; charset=utf-8"
  headers["Content-Disposition"] = "inline; filename=\"" & sanitizeFilenameHeader(raw.filename) & "\""
  headers["Content-Security-Policy"] = "default-src 'none'; sandbox"
  securityHeaders(headers)
  req.respond(200, headers, raw.bytes)

proc loadReadableCodeRepo(state: AppState, req: Request,
    ctx: AuthContext): tuple[repo: RepoRecord] {.gcsafe.} =
  let repo = loadReadableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  if ctx.viaToken and repo.isPrivate:
    requireTokenScope(ctx, "repo:read")
  (repo,)

# JSON API handlers
proc handleApiTree*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  let tree = getRepoTree(repo.diskPath, req.queryParams["ref"], req.queryParams["path"], repo.defaultBranch)
  let dto = ApiTreeDto(
    `ref`: tree.ref_name,
    commit_oid: tree.commit_oid,
    path: tree.path,
    empty: tree.empty,
    entries: tree.entries,
    readme_name: tree.readme_name
  )
  respondJson(req, 200, dto.toJson())

proc handleApiBlob*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  let blob = getRepoBlob(repo.diskPath, req.queryParams["ref"], req.queryParams["path"],
    req.queryParams["oid"], repo.defaultBranch)
  let historyItems = if ctx.switches.showOidTimeline: blob.history else: @[]
  let dto = ApiBlobDto(
    `ref`: blob.ref_name,
    commit_oid: blob.commit_oid,
    oid: blob.oid,
    path: blob.path,
    kind: blob.kind,
    mode: blob.mode,
    symlink_target: blob.symlink_target,
    size: blob.size,
    is_binary: blob.is_binary,
    truncated: blob.truncated,
    content: blob.content,
    history: historyItems
  )
  respondJson(req, 200, dto.toJson())

proc handleApiRaw*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireFeature(ctx.switches.allowRawDownload, "raw file downloads are disabled")
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  let raw = getRepoRawBlob(repo.diskPath, req.queryParams["ref"], req.queryParams["path"],
    req.queryParams["oid"], repo.defaultBranch)
  respondRawBlob(req, raw)

proc handleApiCommits*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  let limit = parseIntParam(req.queryParams["limit"], ctx.switches.commitPageSize, 1, 100)
  let offset = parseIntParam(req.queryParams["offset"], 0, 0, 100_000)
  var res = getRepoCommits(repo.diskPath, req.queryParams["ref"], req.queryParams["path"],
    repo.defaultBranch, limit, offset)
  if not ctx.switches.showCommitEmails:
    for i in 0 ..< res.items.len:
      res.items[i].author_email = ""
  let dto = ApiCommitsDto(
    `ref`: res.ref_name,
    commit_oid: res.commit_oid,
    path: res.path,
    items: res.items,
    has_more: res.has_more
  )
  respondJson(req, 200, dto.toJson())

proc handleApiCommitDetail*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  var detail = getRepoCommitDetail(repo.diskPath, req.pathParams["oid"])
  if not ctx.switches.showCommitEmails:
    detail.author_email = ""
  respondJson(req, 200, detail.toJson())

proc handleApiBlame*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  var blamed = getRepoBlame(repo.diskPath, req.queryParams["ref"], req.queryParams["path"],
    repo.defaultBranch)
  if not ctx.switches.showCommitEmails:
    for i in 0 ..< blamed.lines.len:
      blamed.lines[i].author_email = ""
  let dto = ApiBlameDto(
    `ref`: blamed.ref_name,
    commit_oid: blamed.commit_oid,
    path: blamed.path,
    is_binary: blamed.is_binary,
    lines: blamed.lines
  )
  respondJson(req, 200, dto.toJson())

proc handleApiGrep*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireFeature(ctx.switches.enableCodeSearch, "code search is disabled")
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  let res = getRepoGrep(
    repo.diskPath,
    req.queryParams["ref"],
    req.queryParams["q"],
    req.queryParams["path"],
    repo.defaultBranch,
    ignoreCase = parseBoolParam(req.queryParams["ignore_case"]),
    literal = parseBoolParam(req.queryParams["literal"])
  )
  let dto = ApiGrepDto(
    `ref`: res.ref_name,
    commit_oid: res.commit_oid,
    query: res.query,
    matches: res.matches,
    binary_paths: res.binary_paths,
    truncated: res.truncated
  )
  respondJson(req, 200, dto.toJson())

# HTML Page handlers
proc handleGetRepoTreePage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  let refs = listRepoRefs(repo.diskPath)
  let tree = getRepoTree(repo.diskPath, req.queryParams["ref"], req.queryParams["path"], repo.defaultBranch)
  let cloneUrl = repoCloneUrl(state, req, repo)
  let canManage = canAdminRepo(state.store, repo, ctx.user)
  respondHtml(req, 200, renderRepoTreePage(ctx, repo, refs, tree, cloneUrl, canManage))

proc handleGetRepoBlobPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  let refs = listRepoRefs(repo.diskPath)
  let rawRef = req.queryParams["ref"]
  let rawPath = req.queryParams["path"]
  let reqOid = req.queryParams["oid"]
  var tab = req.queryParams["tab"].strip().toLowerAscii
  if tab notin ["code", "blame", "history"]:
    tab = "code"
  if tab == "history" and not ctx.switches.showOidTimeline:
    tab = "code"
  let blob = getRepoBlob(repo.diskPath, rawRef, rawPath, reqOid, repo.defaultBranch)
  var blame = BlameView()
  if tab == "blame":
    blame = getRepoBlame(repo.diskPath, rawRef, rawPath, repo.defaultBranch)
  let cloneUrl = repoCloneUrl(state, req, repo)
  let canManage = canAdminRepo(state.store, repo, ctx.user)
  respondHtml(req, 200, renderRepoBlobPage(ctx, repo, refs, blob, tab, blame, reqOid, cloneUrl, canManage))

proc handleGetRepoBlamePage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  let refs = listRepoRefs(repo.diskPath)
  let rawRef = req.queryParams["ref"]
  let rawPath = req.queryParams["path"]
  let blob = getRepoBlob(repo.diskPath, rawRef, rawPath, "", repo.defaultBranch)
  let blame = getRepoBlame(repo.diskPath, rawRef, rawPath, repo.defaultBranch)
  let cloneUrl = repoCloneUrl(state, req, repo)
  let canManage = canAdminRepo(state.store, repo, ctx.user)
  respondHtml(req, 200, renderRepoBlobPage(ctx, repo, refs, blob, "blame", blame, "", cloneUrl, canManage))

proc handleGetRepoRawPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireFeature(ctx.switches.allowRawDownload, "raw file downloads are disabled")
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  let raw = getRepoRawBlob(repo.diskPath, req.queryParams["ref"], req.queryParams["path"],
    req.queryParams["oid"], repo.defaultBranch)
  respondRawBlob(req, raw)

proc handleGetRepoCommitsPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  let refs = listRepoRefs(repo.diskPath)
  let limit = parseIntParam(req.queryParams["limit"], ctx.switches.commitPageSize, 1, 100)
  let offset = parseIntParam(req.queryParams["offset"], 0, 0, 100_000)
  let commits = getRepoCommits(repo.diskPath, req.queryParams["ref"], req.queryParams["path"],
    repo.defaultBranch, limit, offset)
  let cloneUrl = repoCloneUrl(state, req, repo)
  let canManage = canAdminRepo(state.store, repo, ctx.user)
  respondHtml(req, 200, renderRepoCommitsPage(ctx, repo, refs, commits, limit, offset, cloneUrl, canManage))

proc handleGetRepoCommitDetailPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  let refs = listRepoRefs(repo.diskPath)
  let detail = getRepoCommitDetail(repo.diskPath, req.pathParams["oid"])
  let diffParam = req.queryParams["diff"].strip().toLowerAscii
  let diffMode =
    if diffParam in ["unified", "split"]: diffParam
    else: ctx.switches.diffStyle
  let cloneUrl = repoCloneUrl(state, req, repo)
  let canManage = canAdminRepo(state.store, repo, ctx.user)
  respondHtml(req, 200, renderRepoCommitDetailPage(ctx, repo, refs, detail, diffMode, cloneUrl, canManage))

proc handleGetRepoRefsPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  let refs = listRepoRefs(repo.diskPath)
  let cloneUrl = repoCloneUrl(state, req, repo)
  let canManage = canAdminRepo(state.store, repo, ctx.user)
  respondHtml(req, 200, renderRepoRefsPage(ctx, repo, refs, cloneUrl, canManage))

proc handleGetRepoSearchPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireFeature(ctx.switches.enableCodeSearch, "code search is disabled")
  let repo = loadReadableCodeRepo(state, req, ctx).repo
  let refs = listRepoRefs(repo.diskPath)
  let rawRef = req.queryParams["ref"].strip()
  let activeRef = if rawRef.len > 0: rawRef else: repo.defaultBranch
  let q = req.queryParams["q"]
  let pathFilter = req.queryParams["path"]
  let ignoreCase = parseBoolParam(req.queryParams["ignore_case"])
  let literal = parseBoolParam(req.queryParams["literal"])
  let cloneUrl = repoCloneUrl(state, req, repo)
  let canManage = canAdminRepo(state.store, repo, ctx.user)

  var hasResults = false
  var results = GrepView()
  var errMsg = ""
  if q.len > 0:
    try:
      results = getRepoGrep(repo.diskPath, activeRef, q, pathFilter, repo.defaultBranch,
        ignoreCase = ignoreCase, literal = literal)
      hasResults = true
    except AppError as e:
      errMsg = e.msg
  respondHtml(req, 200, renderRepoSearchPage(ctx, repo, refs, activeRef, q, pathFilter,
    ignoreCase, literal, hasResults, results, errMsg, cloneUrl, canManage))
