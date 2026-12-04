import std/[locks, options, strutils, tables, times, uri]

import mummy

import auth, config, errors, switches, vcs_types
import store/store_iface

export switches

type
  AuthContext* = object
    authenticated*: bool
    user*: Option[UserRecord]
    session*: Option[SessionRecord]
    viaToken*: bool
    tokenScopes*: seq[string]
    csrfToken*: string
    sessionExpired*: bool
    switches*: SwitchesSnapshot

  RateLimiter* {.acyclic.} = ref object
    lock: Lock
    rpm: int
    buckets: Table[string, seq[int64]]

  AppState* {.acyclic.} = ref object
    config*: ServerConfig
    store*: Store
    switches*: SwitchesEngine
    rateLimiter*: RateLimiter
    repoLocks*: RepoLockPool
    bootstrapLock*: Lock
    bootstrapUsed*: bool

proc newRateLimiter*(rpm: int): RateLimiter =
  result = RateLimiter(
    rpm: rpm,
    buckets: initTable[string, seq[int64]]()
  )
  initLock(result.lock)

proc allowRequest*(rl: RateLimiter, ip: string, nowSec: int64): bool {.gcsafe.} =
  if rl.isNil or rl.rpm <= 0:
    return true
  let cutoff = nowSec - 60
  withLock rl.lock:
    var stamps = rl.buckets.getOrDefault(ip, @[])
    var kept: seq[int64] = @[]
    for ts in stamps:
      if ts > cutoff:
        kept.add(ts)
    if kept.len >= rl.rpm:
      rl.buckets[ip] = kept
      return false
    kept.add(nowSec)
    rl.buckets[ip] = kept
  true

proc clientIp*(req: Request): string {.gcsafe.} =
  if req.remoteAddress.len > 0:
    return req.remoteAddress
  "127.0.0.1"

proc checkRateLimit*(state: AppState, req: Request) {.gcsafe.} =
  let nowSec = state.config.nowTime().toUnix()
  if not state.rateLimiter.allowRequest(clientIp(req), nowSec):
    raise errRateLimited()

proc checkBodyLimit*(state: AppState, req: Request) {.gcsafe.} =
  if req.body.len > state.config.maxBodyBytes:
    raise errTooLarge()

proc resolveAuth*(state: AppState, req: Request): AuthContext {.gcsafe.} =
  let sw = if state.switches != nil: state.switches.snapshot() else: defaultSwitchesSnapshot()
  let nowStr = state.config.nowIso()
  let authHeader = req.headers["Authorization"].strip()
  if authHeader.len > 0:
    if not authHeader.toLowerAscii.startsWith("bearer "):
      raise errUnauthorized("auth.invalid", "invalid authorization header")
    let rawToken = authHeader[7 .. ^1].strip()
    if not rawToken.startsWith(PatPrefix):
      raise errUnauthorized("auth.invalid", "invalid access token")
    let tokOpt = state.store.getApiTokenByHash(sha3Hex(rawToken))
    if tokOpt.isNone:
      raise errUnauthorized("auth.invalid", "invalid access token")
    let tok = tokOpt.get()
    if tok.expiresAt.len > 0 and tok.expiresAt <= nowStr:
      raise errUnauthorized("auth.session_expired", "access token expired")
    let userOpt = state.store.getUserById(tok.userId)
    if userOpt.isNone:
      raise errUnauthorized("auth.invalid", "token owner not found")
    let u = userOpt.get()
    if u.status != "active":
      raise errForbidden("user.suspended", "account is " & u.status)
    state.store.touchApiToken(tok.id, nowStr)
    var scopes: seq[string] = @[]
    for sc in tok.scopes.split(','):
      let t = sc.strip()
      if t.len > 0:
        scopes.add(t)
    return AuthContext(
      authenticated: true,
      user: some(u),
      session: none(SessionRecord),
      viaToken: true,
      tokenScopes: scopes,
      csrfToken: "",
      switches: sw
    )

  let rawCookie = extractCookie(req, SessionCookieName)
  if rawCookie.len == 0:
    return AuthContext(switches: sw)

  let tokenHash = sha3Hex(rawCookie)
  let sessOpt = state.store.getSession(tokenHash)
  if sessOpt.isNone:
    return AuthContext(switches: sw)

  let sess = sessOpt.get()
  if sess.expiresAt <= nowStr:
    state.store.deleteSession(tokenHash)
    return AuthContext(sessionExpired: true, switches: sw)

  let userOpt = state.store.getUserById(sess.userId)
  if userOpt.isNone:
    state.store.deleteSession(tokenHash)
    return AuthContext(switches: sw)

  let u = userOpt.get()
  if u.status != "active":
    raise errForbidden("user.suspended", "account is " & u.status)

  AuthContext(
    authenticated: true,
    user: some(u),
    session: some(sess),
    viaToken: false,
    tokenScopes: @[],
    csrfToken: sess.csrfSecret,
    switches: sw
  )

proc requireAuth*(ctx: AuthContext) {.gcsafe.} =
  if not ctx.authenticated or ctx.user.isNone:
    if ctx.sessionExpired:
      raise errUnauthorized("auth.session_expired", "session expired")
    raise errUnauthorized("auth.required", "authentication required")

proc requireCsrf*(req: Request, ctx: AuthContext,
    formCsrf: string = "") {.gcsafe.} =
  if ctx.viaToken:
    return
  requireAuth(ctx)
  let headerVal = req.headers["X-CSRF-Token"].strip()
  let supplied = if headerVal.len > 0: headerVal else: formCsrf.strip()
  if supplied.len == 0 or not constantTimeEqual(supplied, ctx.csrfToken):
    raise errForbidden("auth.csrf_invalid", "missing or invalid CSRF token")

proc requireTokenScope*(ctx: AuthContext, scope: string) {.gcsafe.} =
  if not ctx.viaToken:
    return
  if scope notin ctx.tokenScopes and "admin" notin ctx.tokenScopes:
    raise errForbidden("auth.forbidden", "token missing required scope: " & scope)

proc requireAdmin*(ctx: AuthContext) {.gcsafe.} =
  requireAuth(ctx)
  if ctx.user.get().role != "admin":
    raise errForbidden("auth.forbidden", "admin permission required")
  requireTokenScope(ctx, "admin")

proc requireModOrAdmin*(ctx: AuthContext) {.gcsafe.} =
  requireAuth(ctx)
  if ctx.user.get().role notin ["moderator", "admin"]:
    raise errForbidden("auth.forbidden", "moderator or admin permission required")
  requireTokenScope(ctx, "admin")

proc requireFeature*(enabled: bool, msg: string) {.gcsafe.} =
  if not enabled:
    raise errForbidden("feature.disabled", msg)

proc requireAnonymousReadAllowed*(ctx: AuthContext) {.gcsafe.} =
  if not ctx.authenticated and not ctx.switches.allowAnonymousRead:
    raise errForbidden("feature.disabled", "anonymous read access is disabled")

proc parseFormBody*(body: string): Table[string, string] {.gcsafe.} =
  result = initTable[string, string]()
  if body.len == 0:
    return
  for pair in body.split('&'):
    if pair.len == 0:
      continue
    let eq = pair.find('=')
    if eq >= 0:
      let k = decodeUrl(pair[0 ..< eq], decodePlus = true)
      let v = decodeUrl(pair[eq + 1 .. ^1], decodePlus = true)
      result[k] = v
    else:
      result[decodeUrl(pair, decodePlus = true)] = ""

proc wantsJson*(req: Request): bool {.gcsafe.} =
  req.path.startsWith("/api/") or "application/json" in req.headers["Accept"].toLowerAscii
