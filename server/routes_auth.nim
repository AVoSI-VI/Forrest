import std/[locks, options, strutils, tables]

import jsony, mummy

import auth, config, errors, middleware, views_layout
import store/store_iface

type
  PublicUserDto* = object
    id*: int64
    username*: string
    email*: string
    role*: string
    status*: string
    created_at*: string

  AuthResponseDto* = object
    user*: PublicUserDto
    csrf_token*: string

  RegisterBody = object
    username: string
    email: string
    password: string
    bootstrap_token: string

  LoginBody = object
    username_or_email: string
    password: string

  CreateTokenBody = object
    name: string
    scopes: seq[string]
    expires_days: int

  TokenCreatedDto = object
    id: int64
    name: string
    token: string
    scopes: seq[string]
    expires_at: string
    created_at: string

  TokenItemDto = object
    id: int64
    name: string
    scopes: seq[string]
    expires_at: string
    last_used_at: string
    created_at: string

  TokenListDto = object
    items: seq[TokenItemDto]

proc toPublicUser*(u: UserRecord): PublicUserDto {.gcsafe.} =
  PublicUserDto(
    id: u.id, username: u.username, email: u.email,
    role: u.role, status: u.status, created_at: u.createdAt
  )

proc splitScopes(raw: string): seq[string] {.gcsafe.} =
  for part in raw.split(','):
    let s = part.strip()
    if s.len > 0:
      result.add(s)

proc issueSession*(state: AppState, req: Request,
    userId: int64): tuple[cookieHeader, csrfToken: string] {.gcsafe.} =
  let rawToken = generateSessionToken()
  let csrf = generateCsrfToken()
  let nowStr = state.config.nowIso()
  let expStr = state.config.futureIso(state.config.sessionTtlHours.int64 * 3600)
  discard state.store.sweepExpiredSessions(nowStr)
  state.store.createSession(SessionRecord(
    tokenHash: sha3Hex(rawToken),
    userId: userId,
    csrfSecret: csrf,
    ipAddr: clientIp(req),
    userAgent: req.headers["User-Agent"],
    expiresAt: expStr,
    createdAt: nowStr
  ))
  (buildSessionCookie(rawToken, state.config), csrf)

proc registerUserCore*(state: AppState, req: Request,
    username, email, password, bootstrapToken: string): tuple[user: UserRecord, cookieHeader, csrfToken: string] {.gcsafe.} =
  requireFeature(state.switches.snapshot().allowRegistration,
    "user registration is currently disabled")
  let u = username.strip()
  let em = email.strip()
  if not isValidIdentifier(u):
    raise errBadRequest("input.invalid",
      "username must be 1..39 ASCII [a-zA-Z0-9._-] and not start with . or -")
  if not isValidEmail(em):
    raise errBadRequest("input.invalid", "invalid email address")
  if not isValidPassword(password):
    raise errBadRequest("input.invalid", "password must be 10..256 bytes")

  let pwHash = hashPassword(password, state.config.pbkdf2Iterations)
  let nowStr = state.config.nowIso()

  var assignedRole = "user"
  var usedBootstrap = false
  withLock state.bootstrapLock:
    if state.store.countUsers() == 0:
      assignedRole = "admin"
    elif state.config.adminBootstrapToken.len > 0 and not state.bootstrapUsed and
        bootstrapToken.len > 0 and constantTimeEqual(bootstrapToken, state.config.adminBootstrapToken):
      assignedRole = "admin"
      state.bootstrapUsed = true
      usedBootstrap = true
    try:
      result.user = state.store.createUser(u, em, pwHash, assignedRole, nowStr)
    except StoreError as e:
      if usedBootstrap:
        state.bootstrapUsed = false
      if e.kind == seConflict:
        raise errConflict("user.exists", e.msg)
      raise errUnavailable(e.msg)

  if assignedRole == "admin":
    discard state.store.appendAuditLog(
      some(result.user.id), "admin.bootstrap", "user", $result.user.id,
      """{"method":"register"}""", clientIp(req), nowStr
    )

  let sess = issueSession(state, req, result.user.id)
  result.cookieHeader = sess.cookieHeader
  result.csrfToken = sess.csrfToken

proc loginUserCore*(state: AppState, req: Request,
    ident, password: string): tuple[user: UserRecord, cookieHeader, csrfToken: string] {.gcsafe.} =
  let key = ident.strip()
  if key.len == 0 or password.len == 0:
    raise errUnauthorized("auth.invalid", "invalid credentials")
  var userOpt = state.store.getUserByUsername(key)
  if userOpt.isNone and '@' in key:
    userOpt = state.store.getUserByEmail(key)
  if userOpt.isNone:
    raise errUnauthorized("auth.invalid", "invalid credentials")
  let u = userOpt.get()
  if not verifyPassword(password, u.passwordHash):
    raise errUnauthorized("auth.invalid", "invalid credentials")
  if u.status != "active":
    raise errForbidden("user.suspended", "account is " & u.status)
  let sess = issueSession(state, req, u.id)
  (u, sess.cookieHeader, sess.csrfToken)

proc createTokenCore*(state: AppState, userId: int64, name: string,
    scopes: seq[string], expiresDays: int): tuple[rec: ApiTokenRecord, rawToken: string] {.gcsafe.} =
  let trimmed = name.strip()
  if trimmed.len < 1 or trimmed.len > 80:
    raise errBadRequest("input.invalid", "token name must be 1..80 characters")
  if expiresDays < 0 or expiresDays > 3650:
    raise errBadRequest("input.invalid", "expires_days must be 0..3650")
  let scopesOpt = sanitizeScopes(scopes)
  if scopesOpt.isNone:
    raise errBadRequest("input.invalid", "invalid token scope")
  let raw = generatePatToken()
  let nowStr = state.config.nowIso()
  let expStr = if expiresDays > 0: state.config.futureIso(expiresDays.int64 * 86400) else: ""
  let rec = state.store.createApiToken(ApiTokenRecord(
    userId: userId,
    name: trimmed,
    tokenHash: sha3Hex(raw),
    scopes: scopesOpt.get().join(","),
    expiresAt: expStr,
    lastUsedAt: "",
    createdAt: nowStr
  ))
  (rec, raw)

proc handleApiRegister*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  var body: RegisterBody
  try:
    body = req.body.fromJson(RegisterBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")
  let hdrBoot = req.headers["X-Admin-Bootstrap-Token"].strip()
  let bootTok = if body.bootstrap_token.len > 0: body.bootstrap_token else: hdrBoot
  let res = registerUserCore(state, req, body.username, body.email, body.password, bootTok)
  let dto = AuthResponseDto(user: toPublicUser(res.user), csrf_token: res.csrfToken)
  respondJson(req, 201, dto.toJson(), @[("Set-Cookie", res.cookieHeader)])

proc handleApiLogin*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  var body: LoginBody
  try:
    body = req.body.fromJson(LoginBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")
  let res = loginUserCore(state, req, body.username_or_email, body.password)
  let dto = AuthResponseDto(user: toPublicUser(res.user), csrf_token: res.csrfToken)
  respondJson(req, 200, dto.toJson(), @[("Set-Cookie", res.cookieHeader)])

proc handleApiLogout*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireAuth(ctx)
  requireCsrf(req, ctx)
  if ctx.session.isSome:
    state.store.deleteSession(ctx.session.get().tokenHash)
  respondNoContent(req, @[("Set-Cookie", clearSessionCookie(state.config))])

proc handleApiMe*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireAuth(ctx)
  let dto = AuthResponseDto(user: toPublicUser(ctx.user.get()), csrf_token: ctx.csrfToken)
  respondJson(req, 200, dto.toJson())

proc handleApiListTokens*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireAuth(ctx)
  let rows = state.store.listApiTokens(ctx.user.get().id)
  var items: seq[TokenItemDto] = @[]
  for r in rows:
    items.add(TokenItemDto(
      id: r.id, name: r.name, scopes: splitScopes(r.scopes),
      expires_at: r.expiresAt, last_used_at: r.lastUsedAt, created_at: r.createdAt
    ))
  respondJson(req, 200, TokenListDto(items: items).toJson())

proc handleApiCreateToken*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireAuth(ctx)
  requireCsrf(req, ctx)
  var body: CreateTokenBody
  try:
    body = req.body.fromJson(CreateTokenBody)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")
  let res = createTokenCore(state, ctx.user.get().id, body.name, body.scopes, body.expires_days)
  let dto = TokenCreatedDto(
    id: res.rec.id, name: res.rec.name, token: res.rawToken,
    scopes: splitScopes(res.rec.scopes), expires_at: res.rec.expiresAt,
    created_at: res.rec.createdAt
  )
  respondJson(req, 201, dto.toJson())

proc handleApiDeleteToken*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireAuth(ctx)
  requireCsrf(req, ctx)
  var tokId: int64
  try:
    tokId = parseBiggestInt(req.pathParams["id"])
  except ValueError:
    raise errBadRequest("input.invalid", "invalid token id")
  if not state.store.deleteApiToken(ctx.user.get().id, tokId):
    raise errNotFound("route.not_found", "token not found")
  respondNoContent(req)

# HTML routes
proc handleGetLogin*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if ctx.authenticated:
    respondRedirect(req, "/explore")
    return
  respondHtml(req, 200, renderLoginPage(ctx))

proc handlePostLogin*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  let form = parseFormBody(req.body)
  let ident = form.getOrDefault("username_or_email")
  let pw = form.getOrDefault("password")
  try:
    let res = loginUserCore(state, req, ident, pw)
    respondRedirect(req, "/explore", @[("Set-Cookie", res.cookieHeader)])
  except AppError as e:
    respondHtml(req, e.status, renderLoginPage(ctx, ident, e.msg))

proc handleGetRegister*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if ctx.authenticated:
    respondRedirect(req, "/explore")
    return
  requireFeature(ctx.switches.allowRegistration, "user registration is currently disabled")
  respondHtml(req, 200, renderRegisterPage(ctx))

proc handlePostRegister*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  let form = parseFormBody(req.body)
  let u = form.getOrDefault("username")
  let em = form.getOrDefault("email")
  let pw = form.getOrDefault("password")
  let boot = form.getOrDefault("bootstrap_token")
  try:
    let res = registerUserCore(state, req, u, em, pw, boot)
    respondRedirect(req, "/explore", @[("Set-Cookie", res.cookieHeader)])
  except AppError as e:
    respondHtml(req, e.status, renderRegisterPage(ctx, u, em, e.msg))

proc handlePostLogout*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let form = parseFormBody(req.body)
  if ctx.authenticated:
    requireCsrf(req, ctx, form.getOrDefault("_csrf"))
    if ctx.session.isSome:
      state.store.deleteSession(ctx.session.get().tokenHash)
  respondRedirect(req, "/", @[("Set-Cookie", clearSessionCookie(state.config))])

proc handleGetTokensPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let tokens = state.store.listApiTokens(ctx.user.get().id)
  respondHtml(req, 200, renderTokensPage(ctx, tokens))

proc handlePostTokensPage*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let form = parseFormBody(req.body)
  requireCsrf(req, ctx, form.getOrDefault("_csrf"))
  let name = form.getOrDefault("name")
  let rawScopes = form.getOrDefault("scopes")
  var scopes: seq[string] = @[]
  for part in rawScopes.split(','):
    let s = part.strip()
    if s.len > 0:
      scopes.add(s)
  var expDays = 0
  try:
    let d = form.getOrDefault("expires_days").strip()
    if d.len > 0:
      expDays = parseInt(d)
  except ValueError:
    expDays = -1
  try:
    let created = createTokenCore(state, ctx.user.get().id, name, scopes, expDays)
    let tokens = state.store.listApiTokens(ctx.user.get().id)
    respondHtml(req, 201, renderTokensPage(ctx, tokens, created.rawToken, "Token created."))
  except AppError as e:
    let tokens = state.store.listApiTokens(ctx.user.get().id)
    respondHtml(req, e.status, renderTokensPage(ctx, tokens, flashErr = e.msg))

proc handlePostDeleteTokenPage*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  let form = parseFormBody(req.body)
  requireCsrf(req, ctx, form.getOrDefault("_csrf"))
  try:
    let tokId = parseBiggestInt(req.pathParams["id"])
    discard state.store.deleteApiToken(ctx.user.get().id, tokId)
  except ValueError:
    discard
  respondRedirect(req, "/settings/tokens")
