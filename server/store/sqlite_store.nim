import std/[locks, options, os, strutils]

import jsony, tiny_sqlite

import schema, store_iface

type
  SqliteStore* = ref object of Store
    lock: Lock
    db: DbConn

proc mapSqliteErr(e: ref CatchableError): ref StoreError =
  let msg = e.msg
  if "UNIQUE constraint failed" in msg or "PRIMARY KEY constraint failed" in msg:
    return newStoreError(seConflict, msg)
  if "FOREIGN KEY constraint failed" in msg:
    return newStoreError(seNotFound, msg)
  newStoreError(seUnavailable, msg)

proc newSqliteStore*(dbPath: string): SqliteStore =
  if dbPath != ":memory:":
    let parent = parentDir(dbPath)
    if parent.len > 0:
      createDir(parent)
  let db = openDatabase(dbPath, cacheSize = 0)
  if dbPath != ":memory:":
    discard db.value("PRAGMA journal_mode = WAL")
  db.exec("PRAGMA busy_timeout = 5000")
  db.exec("PRAGMA foreign_keys = ON")
  db.execScript(SchemaSql)
  result = SqliteStore(db: db)
  initLock(result.lock)

proc toUser(row: ResultRow): UserRecord =
  UserRecord(
    id: row[0].fromDbValue(int64),
    username: row[1].fromDbValue(string),
    email: row[2].fromDbValue(string),
    passwordHash: row[3].fromDbValue(string),
    role: row[4].fromDbValue(string),
    status: row[5].fromDbValue(string),
    banReason: row[6].fromDbValue(string),
    createdAt: row[7].fromDbValue(string)
  )

proc toSession(row: ResultRow): SessionRecord =
  SessionRecord(
    tokenHash: row[0].fromDbValue(string),
    userId: row[1].fromDbValue(int64),
    csrfSecret: row[2].fromDbValue(string),
    ipAddr: row[3].fromDbValue(string),
    userAgent: row[4].fromDbValue(string),
    expiresAt: row[5].fromDbValue(string),
    createdAt: row[6].fromDbValue(string)
  )

proc toToken(row: ResultRow): ApiTokenRecord =
  ApiTokenRecord(
    id: row[0].fromDbValue(int64),
    userId: row[1].fromDbValue(int64),
    name: row[2].fromDbValue(string),
    tokenHash: row[3].fromDbValue(string),
    scopes: row[4].fromDbValue(string),
    expiresAt: row[5].fromDbValue(string),
    lastUsedAt: row[6].fromDbValue(string),
    createdAt: row[7].fromDbValue(string)
  )

proc toRepo(row: ResultRow): RepoRecord =
  RepoRecord(
    id: row[0].fromDbValue(int64),
    ownerId: row[1].fromDbValue(int64),
    ownerName: row[2].fromDbValue(string),
    name: row[3].fromDbValue(string),
    description: row[4].fromDbValue(string),
    defaultBranch: row[5].fromDbValue(string),
    isPrivate: row[6].fromDbValue(int64) != 0,
    isArchived: row[7].fromDbValue(int64) != 0,
    isQuarantined: row[8].fromDbValue(int64) != 0,
    diskPath: row[9].fromDbValue(string),
    createdAt: row[10].fromDbValue(string),
    updatedAt: row[11].fromDbValue(string)
  )

proc toAudit(row: ResultRow): AuditLogRecord =
  let actorVal =
    if row[1].kind == sqliteNull: none(int64)
    else: some(row[1].fromDbValue(int64))
  let actorName =
    if row[2].kind == sqliteNull: ""
    else: row[2].fromDbValue(string)
  AuditLogRecord(
    id: row[0].fromDbValue(int64),
    actorId: actorVal,
    actorName: actorName,
    action: row[3].fromDbValue(string),
    targetType: row[4].fromDbValue(string),
    targetId: row[5].fromDbValue(string),
    detailJson: row[6].fromDbValue(string),
    ipAddr: row[7].fromDbValue(string),
    createdAt: row[8].fromDbValue(string)
  )

const UserCols = "id, username, email, password_hash, role, status, ban_reason, created_at"
const RepoCols = """r.id, r.owner_id, u.username, r.name, r.description, r.default_branch,
  r.is_private, r.is_archived, r.is_quarantined, r.disk_path, r.created_at, r.updated_at"""

method closeStore*(s: SqliteStore) {.gcsafe.} =
  withLock s.lock:
    if s.db.isOpen:
      s.db.close()

method createUser*(s: SqliteStore, username, email, passwordHash, role,
    createdAt: string): UserRecord {.gcsafe.} =
  let uNorm = username.toLowerAscii
  let eNorm = email.toLowerAscii
  withLock s.lock:
    try:
      s.db.exec("""
        INSERT INTO users(username, username_norm, email, email_norm, password_hash, role, status, ban_reason, created_at)
        VALUES(?, ?, ?, ?, ?, ?, 'active', '', ?)
      """, username, uNorm, email, eNorm, passwordHash, role, createdAt)
      let id = s.db.lastInsertRowId()
      result = UserRecord(
        id: id, username: username, email: email, passwordHash: passwordHash,
        role: role, status: "active", banReason: "", createdAt: createdAt
      )
    except SqliteError as e:
      raise mapSqliteErr(e)

method getUserById*(s: SqliteStore, id: int64): Option[UserRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("SELECT " & UserCols & " FROM users WHERE id = ?", id)
    if row.isSome:
      return some(toUser(row.get()))
  none(UserRecord)

method getUserByUsername*(s: SqliteStore, username: string): Option[UserRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("SELECT " & UserCols & " FROM users WHERE username_norm = ?", username.toLowerAscii)
    if row.isSome:
      return some(toUser(row.get()))
  none(UserRecord)

method getUserByEmail*(s: SqliteStore, email: string): Option[UserRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("SELECT " & UserCols & " FROM users WHERE email_norm = ?", email.toLowerAscii)
    if row.isSome:
      return some(toUser(row.get()))
  none(UserRecord)

method countUsers*(s: SqliteStore): int64 {.gcsafe.} =
  withLock s.lock:
    let v = s.db.value("SELECT COUNT(*) FROM users")
    if v.isSome:
      return v.get().fromDbValue(int64)
  0

method updateUserRoleStatus*(s: SqliteStore, id: int64, role, status,
    banReason: string): UserRecord {.gcsafe.} =
  withLock s.lock:
    s.db.exec("UPDATE users SET role = ?, status = ?, ban_reason = ? WHERE id = ?",
      role, status, banReason, id)
    if s.db.changes() == 0:
      raise newStoreError(seNotFound, "user not found")
    let row = s.db.one("SELECT " & UserCols & " FROM users WHERE id = ?", id)
    if row.isNone:
      raise newStoreError(seNotFound, "user not found")
    result = toUser(row.get())

method updateUserPassword*(s: SqliteStore, id: int64,
    passwordHash: string) {.gcsafe.} =
  withLock s.lock:
    s.db.exec("UPDATE users SET password_hash = ? WHERE id = ?", passwordHash, id)
    if s.db.changes() == 0:
      raise newStoreError(seNotFound, "user not found")

method createSession*(s: SqliteStore, sess: SessionRecord) {.gcsafe.} =
  withLock s.lock:
    try:
      s.db.exec("""
        INSERT OR REPLACE INTO sessions(token_hash, user_id, csrf_secret, ip_addr, user_agent, expires_at, created_at)
        VALUES(?, ?, ?, ?, ?, ?, ?)
      """, sess.tokenHash, sess.userId, sess.csrfSecret, sess.ipAddr, sess.userAgent, sess.expiresAt, sess.createdAt)
    except SqliteError as e:
      raise mapSqliteErr(e)

method getSession*(s: SqliteStore, tokenHash: string): Option[SessionRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("""
      SELECT token_hash, user_id, csrf_secret, ip_addr, user_agent, expires_at, created_at
      FROM sessions WHERE token_hash = ?
    """, tokenHash)
    if row.isSome:
      return some(toSession(row.get()))
  none(SessionRecord)

method deleteSession*(s: SqliteStore, tokenHash: string) {.gcsafe.} =
  withLock s.lock:
    s.db.exec("DELETE FROM sessions WHERE token_hash = ?", tokenHash)

method deleteSessionsForUser*(s: SqliteStore, userId: int64) {.gcsafe.} =
  withLock s.lock:
    s.db.exec("DELETE FROM sessions WHERE user_id = ?", userId)

method sweepExpiredSessions*(s: SqliteStore, nowIso: string): int64 {.gcsafe.} =
  withLock s.lock:
    s.db.exec("DELETE FROM sessions WHERE expires_at <= ?", nowIso)
    result = s.db.changes().int64

method createApiToken*(s: SqliteStore, tok: ApiTokenRecord): ApiTokenRecord {.gcsafe.} =
  withLock s.lock:
    try:
      s.db.exec("""
        INSERT INTO api_tokens(user_id, name, token_hash, scopes, expires_at, last_used_at, created_at)
        VALUES(?, ?, ?, ?, ?, ?, ?)
      """, tok.userId, tok.name, tok.tokenHash, tok.scopes, tok.expiresAt, tok.lastUsedAt, tok.createdAt)
      result = tok
      result.id = s.db.lastInsertRowId()
    except SqliteError as e:
      raise mapSqliteErr(e)

method getApiTokenByHash*(s: SqliteStore, tokenHash: string): Option[ApiTokenRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("""
      SELECT id, user_id, name, token_hash, scopes, expires_at, last_used_at, created_at
      FROM api_tokens WHERE token_hash = ?
    """, tokenHash)
    if row.isSome:
      return some(toToken(row.get()))
  none(ApiTokenRecord)

method listApiTokens*(s: SqliteStore, userId: int64): seq[ApiTokenRecord] {.gcsafe.} =
  withLock s.lock:
    for row in s.db.all("""
      SELECT id, user_id, name, token_hash, scopes, expires_at, last_used_at, created_at
      FROM api_tokens WHERE user_id = ? ORDER BY id DESC
    """, userId):
      result.add(toToken(row))

method touchApiToken*(s: SqliteStore, id: int64, nowIso: string) {.gcsafe.} =
  withLock s.lock:
    s.db.exec("UPDATE api_tokens SET last_used_at = ? WHERE id = ?", nowIso, id)

method deleteApiToken*(s: SqliteStore, userId, tokenId: int64): bool {.gcsafe.} =
  withLock s.lock:
    s.db.exec("DELETE FROM api_tokens WHERE id = ? AND user_id = ?", tokenId, userId)
    result = s.db.changes() > 0

method deleteApiTokensForUser*(s: SqliteStore, userId: int64) {.gcsafe.} =
  withLock s.lock:
    s.db.exec("DELETE FROM api_tokens WHERE user_id = ?", userId)

method createRepo*(s: SqliteStore, ownerId: int64, name, description,
    defaultBranch: string, isPrivate: bool, diskPath,
    nowIso: string): RepoRecord {.gcsafe.} =
  let nNorm = name.toLowerAscii
  let privInt = if isPrivate: 1'i64 else: 0'i64
  withLock s.lock:
    try:
      s.db.exec("""
        INSERT INTO repositories(owner_id, name, name_norm, description, default_branch,
          is_private, is_archived, is_quarantined, disk_path, created_at, updated_at)
        VALUES(?, ?, ?, ?, ?, ?, 0, 0, ?, ?, ?)
      """, ownerId, name, nNorm, description, defaultBranch, privInt, diskPath, nowIso, nowIso)
      let id = s.db.lastInsertRowId()
      let row = s.db.one("SELECT " & RepoCols &
        " FROM repositories r JOIN users u ON u.id = r.owner_id WHERE r.id = ?", id)
      if row.isNone:
        raise newStoreError(seUnavailable, "inserted repo not found")
      result = toRepo(row.get())
    except SqliteError as e:
      raise mapSqliteErr(e)

method getRepoById*(s: SqliteStore, id: int64): Option[RepoRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("SELECT " & RepoCols &
      " FROM repositories r JOIN users u ON u.id = r.owner_id WHERE r.id = ?", id)
    if row.isSome:
      return some(toRepo(row.get()))
  none(RepoRecord)

method getRepoByOwnerName*(s: SqliteStore, ownerName,
    repoName: string): Option[RepoRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("SELECT " & RepoCols &
      """ FROM repositories r JOIN users u ON u.id = r.owner_id
          WHERE u.username_norm = ? AND r.name_norm = ?""",
      ownerName.toLowerAscii, repoName.toLowerAscii)
    if row.isSome:
      return some(toRepo(row.get()))
  none(RepoRecord)

method listRepos*(s: SqliteStore, query: RepoQuery): RepoPage {.gcsafe.} =
  let qNorm = query.q.strip().toLowerAscii
  let ownerNorm = query.ownerName.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 20 elif query.perPage > 100: 100 else: query.perPage
  let offset = (page - 1) * perPage

  var clauses: seq[string] = @[]
  var params: seq[DbValue] = @[]

  if ownerNorm.len > 0:
    clauses.add("u.username_norm = ?")
    params.add(toDbValue(ownerNorm))

  if qNorm.len > 0:
    let pat = "%" & qNorm & "%"
    clauses.add("(LOWER(r.name) LIKE ? OR LOWER(r.description) LIKE ? OR u.username_norm LIKE ?)")
    params.add(toDbValue(pat))
    params.add(toDbValue(pat))
    params.add(toDbValue(pat))

  if not query.viewerIsAdmin:
    if query.viewerUserId.isSome:
      let vid = query.viewerUserId.get()
      clauses.add("""(r.is_private = 0 OR r.owner_id = ? OR
        EXISTS(SELECT 1 FROM repo_collaborators c WHERE c.repo_id = r.id AND c.user_id = ?))""")
      params.add(toDbValue(vid))
      params.add(toDbValue(vid))
    else:
      clauses.add("r.is_private = 0")

  let whereSql = if clauses.len > 0: " WHERE " & clauses.join(" AND ") else: ""
  let fromSql = " FROM repositories r JOIN users u ON u.id = r.owner_id" & whereSql

  withLock s.lock:
    let cntVal = s.db.value("SELECT COUNT(*)" & fromSql, params)
    if cntVal.isSome:
      result.total = cntVal.get().fromDbValue(int64)
    var pageParams = params
    pageParams.add(toDbValue(perPage.int64))
    pageParams.add(toDbValue(offset.int64))
    for row in s.db.all("SELECT " & RepoCols & fromSql &
        " ORDER BY r.updated_at DESC, r.id DESC LIMIT ? OFFSET ?", pageParams):
      result.items.add(toRepo(row))

method updateRepo*(s: SqliteStore, id: int64, description: string, isPrivate: bool,
    defaultBranch, nowIso: string): RepoRecord {.gcsafe.} =
  let privInt = if isPrivate: 1'i64 else: 0'i64
  withLock s.lock:
    s.db.exec("""
      UPDATE repositories
      SET description = ?, is_private = ?, default_branch = ?, updated_at = ?
      WHERE id = ?
    """, description, privInt, defaultBranch, nowIso, id)
    if s.db.changes() == 0:
      raise newStoreError(seNotFound, "repository not found")
    let row = s.db.one("SELECT " & RepoCols &
      " FROM repositories r JOIN users u ON u.id = r.owner_id WHERE r.id = ?", id)
    if row.isNone:
      raise newStoreError(seNotFound, "repository not found")
    result = toRepo(row.get())

method deleteRepo*(s: SqliteStore, id: int64): bool {.gcsafe.} =
  withLock s.lock:
    s.db.exec("DELETE FROM repositories WHERE id = ?", id)
    result = s.db.changes() > 0

method upsertCollaborator*(s: SqliteStore, repoId, userId: int64,
    permission, nowIso: string) {.gcsafe.} =
  withLock s.lock:
    try:
      s.db.exec("""
        INSERT INTO repo_collaborators(repo_id, user_id, permission, added_at)
        VALUES(?, ?, ?, ?)
        ON CONFLICT(repo_id, user_id) DO UPDATE SET permission = excluded.permission, added_at = excluded.added_at
      """, repoId, userId, permission, nowIso)
    except SqliteError as e:
      raise mapSqliteErr(e)

method getCollaboratorPermission*(s: SqliteStore, repoId,
    userId: int64): Option[string] {.gcsafe.} =
  withLock s.lock:
    let v = s.db.value("SELECT permission FROM repo_collaborators WHERE repo_id = ? AND user_id = ?",
      repoId, userId)
    if v.isSome:
      return some(v.get().fromDbValue(string))
  none(string)

method listCollaborators*(s: SqliteStore,
    repoId: int64): seq[CollaboratorRecord] {.gcsafe.} =
  withLock s.lock:
    for row in s.db.all("""
      SELECT c.repo_id, c.user_id, u.username, c.permission, c.added_at
      FROM repo_collaborators c JOIN users u ON u.id = c.user_id
      WHERE c.repo_id = ? ORDER BY u.username_norm ASC
    """, repoId):
      result.add(CollaboratorRecord(
        repoId: row[0].fromDbValue(int64),
        userId: row[1].fromDbValue(int64),
        username: row[2].fromDbValue(string),
        permission: row[3].fromDbValue(string),
        addedAt: row[4].fromDbValue(string)
      ))

method removeCollaborator*(s: SqliteStore, repoId, userId: int64): bool {.gcsafe.} =
  withLock s.lock:
    s.db.exec("DELETE FROM repo_collaborators WHERE repo_id = ? AND user_id = ?", repoId, userId)
    result = s.db.changes() > 0

method appendAuditLog*(s: SqliteStore, actorId: Option[int64], action, targetType,
    targetId, detailJson, ipAddr, createdAt: string): AuditLogRecord {.gcsafe.} =
  let actorParam = if actorId.isSome: toDbValue(actorId.get()) else: DbValue(kind: sqliteNull)
  let params = @[actorParam, toDbValue(action), toDbValue(targetType),
    toDbValue(targetId), toDbValue(detailJson), toDbValue(ipAddr), toDbValue(createdAt)]
  withLock s.lock:
    s.db.exec("""
      INSERT INTO audit_logs(actor_id, action, target_type, target_id, detail_json, ip_addr, created_at)
      VALUES(?, ?, ?, ?, ?, ?, ?)
    """, params)
    let id = s.db.lastInsertRowId()
    var actorName = ""
    if actorId.isSome:
      let nameVal = s.db.value("SELECT username FROM users WHERE id = ?", actorId.get())
      if nameVal.isSome and nameVal.get().kind != sqliteNull:
        actorName = nameVal.get().fromDbValue(string)
    result = AuditLogRecord(
      id: id, actorId: actorId, actorName: actorName, action: action,
      targetType: targetType, targetId: targetId, detailJson: detailJson,
      ipAddr: ipAddr, createdAt: createdAt
    )

method listAuditLogs*(s: SqliteStore, limit,
    offset: int): seq[AuditLogRecord] {.gcsafe.} =
  let lim = if limit <= 0: 50 else: limit
  let off = if offset < 0: 0 else: offset
  withLock s.lock:
    for row in s.db.all("""
      SELECT a.id, a.actor_id, u.username, a.action, a.target_type, a.target_id,
        a.detail_json, a.ip_addr, a.created_at
      FROM audit_logs a LEFT JOIN users u ON u.id = a.actor_id
      ORDER BY a.id DESC LIMIT ? OFFSET ?
    """, lim.int64, off.int64):
      result.add(toAudit(row))

include sqlite_store_collab
include sqlite_store_admin
