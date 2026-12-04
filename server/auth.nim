import std/[options, strutils, sysrand]

import checksums/sha3
import mummy
import nimcrypto/[pbkdf2, sha2]

import config
import store/store_iface

const
  SessionCookieName* = "forrest_session"
  PatPrefix* = "fpat_"
  ValidScopes* = ["repo:read", "repo:write", "admin"]

proc bytesToHex*(data: openArray[byte]): string {.gcsafe.} =
  const digits = "0123456789abcdef"
  result = newString(data.len * 2)
  for i, b in data:
    result[i * 2] = digits[int(b shr 4)]
    result[i * 2 + 1] = digits[int(b and 0x0f)]

proc hexToBytes*(hexStr: string): Option[seq[byte]] {.gcsafe.} =
  if hexStr.len == 0 or (hexStr.len mod 2) != 0:
    return none(seq[byte])
  var res = newSeq[byte](hexStr.len div 2)
  for i in 0 ..< res.len:
    try:
      res[i] = byte(parseHexInt(hexStr[i * 2 .. i * 2 + 1]))
    except ValueError:
      return none(seq[byte])
  some(res)

proc randomBytes*(n: int): seq[byte] {.gcsafe.} =
  result = newSeq[byte](n)
  if not urandom(result):
    raise newException(OSError, "failed to obtain cryptographic randomness")

proc randomHex*(numBytes: int): string {.gcsafe.} =
  bytesToHex(randomBytes(numBytes))

proc constantTimeEqual*(a, b: string): bool {.gcsafe.} =
  if a.len != b.len:
    return false
  var diff: uint8 = 0
  for i in 0 ..< a.len:
    diff = diff or (uint8(a[i]) xor uint8(b[i]))
  diff == 0

proc sha3Hex*(data: string): string {.gcsafe.} =
  var ctx = initSha3_256()
  ctx.update(data)
  let digest = ctx.digest()
  var bytes = newSeq[byte](digest.len)
  for i in 0 ..< digest.len:
    bytes[i] = byte(digest[i])
  bytesToHex(bytes)

proc hashPassword*(password: string,
    iterations: int = DefaultPbkdf2Iterations): string {.gcsafe.} =
  let salt = randomBytes(16)
  let dk = pbkdf2(sha256, password, salt, iterations, 32)
  "pbkdf2_sha256$" & $iterations & "$" & bytesToHex(salt) & "$" & bytesToHex(dk)

proc verifyPassword*(password, stored: string): bool {.gcsafe.} =
  let parts = stored.split('$')
  if parts.len != 4 or parts[0] != "pbkdf2_sha256":
    return false
  var iters = 0
  try:
    iters = parseInt(parts[1])
  except ValueError:
    return false
  if iters < 1 or iters > 5_000_000:
    return false
  let saltOpt = hexToBytes(parts[2])
  if saltOpt.isNone:
    return false
  let dk = pbkdf2(sha256, password, saltOpt.get(), iters, 32)
  constantTimeEqual(bytesToHex(dk), parts[3].toLowerAscii)

proc generateSessionToken*(): string {.gcsafe.} =
  randomHex(32)

proc generateCsrfToken*(): string {.gcsafe.} =
  randomHex(24)

proc generatePatToken*(): string {.gcsafe.} =
  PatPrefix & randomHex(24)

proc isValidIdentifier*(s: string): bool {.gcsafe.} =
  ## `username` and `repo.name`: 1..39 ASCII [a-zA-Z0-9._-], cannot start with `.` or `-`.
  if s.len < 1 or s.len > 39:
    return false
  if s[0] in {'.', '-'}:
    return false
  for ch in s:
    if ch notin {'a'..'z', 'A'..'Z', '0'..'9', '.', '_', '-'}:
      return false
  true

proc isValidEmail*(s: string): bool {.gcsafe.} =
  if s.len < 3 or s.len > 254:
    return false
  var atIdx = -1
  for i, ch in s:
    if ord(ch) <= 32 or ord(ch) >= 127:
      return false
    if ch == '@':
      if atIdx != -1:
        return false
      atIdx = i
  if atIdx <= 0 or atIdx >= s.len - 1:
    return false
  let domain = s[atIdx + 1 .. ^1]
  if '.' notin domain or domain.startsWith(".") or domain.endsWith("."):
    return false
  true

proc isValidPassword*(s: string): bool {.gcsafe.} =
  s.len >= 10 and s.len <= 256

proc sanitizeScopes*(scopes: seq[string]): Option[seq[string]] {.gcsafe.} =
  if scopes.len == 0:
    return some(@["repo:read", "repo:write"])
  var cleaned: seq[string] = @[]
  for sc in scopes:
    let trimmed = sc.strip()
    if trimmed notin ValidScopes:
      return none(seq[string])
    if trimmed notin cleaned:
      cleaned.add(trimmed)
  some(cleaned)

proc buildSessionCookie*(token: string, cfg: ServerConfig): string {.gcsafe.} =
  let maxAge = cfg.sessionTtlHours * 3600
  result = SessionCookieName & "=" & token &
    "; Path=/; HttpOnly; SameSite=Lax; Max-Age=" & $maxAge
  if cfg.tlsExternal:
    result.add("; Secure")

proc clearSessionCookie*(cfg: ServerConfig): string {.gcsafe.} =
  result = SessionCookieName & "=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0"
  if cfg.tlsExternal:
    result.add("; Secure")

proc extractCookie*(req: Request, name: string): string {.gcsafe.} =
  let raw = req.headers["Cookie"]
  if raw.len == 0:
    return ""
  for part in raw.split(';'):
    let trimmed = part.strip()
    let eq = trimmed.find('=')
    if eq > 0:
      let k = trimmed[0 ..< eq].strip()
      if k == name:
        return trimmed[eq + 1 .. ^1].strip()
  ""

proc isSiteAdmin*(user: Option[UserRecord]): bool {.gcsafe.} =
  user.isSome and user.get().role == "admin"

proc canReadRepo*(store: Store, repo: RepoRecord,
    user: Option[UserRecord]): bool {.gcsafe.} =
  if not repo.isPrivate:
    return true
  if user.isNone:
    return false
  let u = user.get()
  if u.role == "admin" or repo.ownerId == u.id:
    return true
  store.getCollaboratorPermission(repo.id, u.id).isSome

proc canWriteRepo*(store: Store, repo: RepoRecord,
    user: Option[UserRecord]): bool {.gcsafe.} =
  if user.isNone:
    return false
  let u = user.get()
  if u.role == "admin" or repo.ownerId == u.id:
    return true
  let perm = store.getCollaboratorPermission(repo.id, u.id)
  perm.isSome and perm.get() in ["write", "admin"]

proc canAdminRepo*(store: Store, repo: RepoRecord,
    user: Option[UserRecord]): bool {.gcsafe.} =
  if user.isNone:
    return false
  let u = user.get()
  if u.role == "admin" or repo.ownerId == u.id:
    return true
  let perm = store.getCollaboratorPermission(repo.id, u.id)
  perm.isSome and perm.get() == "admin"
