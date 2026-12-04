# Included by sqlite_store.nim (keeps SqliteStore files under 450 lines).

const ReportCols = """m.id, m.reporter_id, u1.username, m.target_type, m.target_id, m.reason,
  m.status, m.resolved_by, u2.username, m.resolution_note, m.created_at, m.resolved_at"""

proc toReport(row: ResultRow): ModerationReportRecord {.gcsafe.} =
  let resBy =
    if row[7].kind == sqliteNull: none(int64)
    else: some(row[7].fromDbValue(int64))
  let resByName =
    if row[8].kind == sqliteNull: ""
    else: row[8].fromDbValue(string)
  ModerationReportRecord(
    id: row[0].fromDbValue(int64),
    reporterId: row[1].fromDbValue(int64),
    reporterName: row[2].fromDbValue(string),
    targetType: row[3].fromDbValue(string),
    targetId: row[4].fromDbValue(string),
    reason: row[5].fromDbValue(string),
    status: row[6].fromDbValue(string),
    resolvedBy: resBy,
    resolvedByName: resByName,
    resolutionNote: row[9].fromDbValue(string),
    createdAt: row[10].fromDbValue(string),
    resolvedAt: row[11].fromDbValue(string)
  )

method listUsers*(s: SqliteStore, query: UserQuery): UserPage {.gcsafe.} =
  let qNorm = query.q.strip().toLowerAscii
  let roleNorm = query.role.strip().toLowerAscii
  let stNorm = query.status.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 20 elif query.perPage > 100: 100 else: query.perPage
  let offset = (page - 1) * perPage

  var clauses: seq[string] = @[]
  var params: seq[DbValue] = @[]
  if roleNorm.len > 0 and roleNorm != "all":
    clauses.add("LOWER(role) = ?")
    params.add(toDbValue(roleNorm))
  if stNorm.len > 0 and stNorm != "all":
    clauses.add("LOWER(status) = ?")
    params.add(toDbValue(stNorm))
  if qNorm.len > 0:
    let pat = "%" & qNorm & "%"
    clauses.add("(username_norm LIKE ? OR email_norm LIKE ?)")
    params.add(toDbValue(pat))
    params.add(toDbValue(pat))

  let whereSql = if clauses.len > 0: " WHERE " & clauses.join(" AND ") else: ""
  let fromSql = " FROM users" & whereSql

  withLock s.lock:
    let cntVal = s.db.value("SELECT COUNT(*)" & fromSql, params)
    if cntVal.isSome:
      result.total = cntVal.get().fromDbValue(int64)
    var pageParams = params
    pageParams.add(toDbValue(perPage.int64))
    pageParams.add(toDbValue(offset.int64))
    for row in s.db.all("SELECT " & UserCols & fromSql &
        " ORDER BY id DESC LIMIT ? OFFSET ?", pageParams):
      result.items.add(toUser(row))

method listReposAdmin*(s: SqliteStore, query: AdminRepoQuery): RepoPage {.gcsafe.} =
  let qNorm = query.q.strip().toLowerAscii
  let stNorm = query.status.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 20 elif query.perPage > 100: 100 else: query.perPage
  let offset = (page - 1) * perPage

  var clauses: seq[string] = @[]
  var params: seq[DbValue] = @[]
  case stNorm
  of "", "all": discard
  of "active": clauses.add("r.is_archived = 0 AND r.is_quarantined = 0")
  of "archived": clauses.add("r.is_archived = 1")
  of "quarantined": clauses.add("r.is_quarantined = 1")
  of "private": clauses.add("r.is_private = 1")
  of "public": clauses.add("r.is_private = 0")
  else: discard

  if qNorm.len > 0:
    let pat = "%" & qNorm & "%"
    clauses.add("(LOWER(r.name) LIKE ? OR LOWER(r.description) LIKE ? OR u.username_norm LIKE ?)")
    params.add(toDbValue(pat))
    params.add(toDbValue(pat))
    params.add(toDbValue(pat))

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

method updateRepoModeration*(s: SqliteStore, id: int64, isArchived, isQuarantined: bool,
    ownerId: int64, diskPath, nowIso: string): RepoRecord {.gcsafe.} =
  let archInt = if isArchived: 1'i64 else: 0'i64
  let quarInt = if isQuarantined: 1'i64 else: 0'i64
  withLock s.lock:
    try:
      let curRow = s.db.one("SELECT owner_id FROM repositories WHERE id = ?", id)
      if curRow.isNone:
        raise newStoreError(seNotFound, "repository not found")
      let curOwnerId = curRow.get()[0].fromDbValue(int64)
      let ownerCheck = s.db.value("SELECT 1 FROM users WHERE id = ?", ownerId)
      if ownerCheck.isNone:
        raise newStoreError(seNotFound, "owner not found")
      if ownerId != curOwnerId:
        s.db.exec("""
          UPDATE repositories
          SET owner_id = ?, disk_path = ?, is_archived = ?, is_quarantined = ?, updated_at = ?
          WHERE id = ?
        """, ownerId, diskPath, archInt, quarInt, nowIso, id)
        s.db.exec("DELETE FROM repo_collaborators WHERE repo_id = ? AND user_id = ?", id, ownerId)
      else:
        s.db.exec("""
          UPDATE repositories
          SET is_archived = ?, is_quarantined = ?, updated_at = ?
          WHERE id = ?
        """, archInt, quarInt, nowIso, id)
      let row = s.db.one("SELECT " & RepoCols &
        " FROM repositories r JOIN users u ON u.id = r.owner_id WHERE r.id = ?", id)
      if row.isNone:
        raise newStoreError(seNotFound, "repository not found")
      result = toRepo(row.get())
    except SqliteError as e:
      raise mapSqliteErr(e)

method getIssueCommentById*(s: SqliteStore,
    id: int64): Option[IssueCommentRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("""
      SELECT c.id, c.issue_id, c.author_id, u.username, c.body, c.is_redacted, c.created_at, c.updated_at
      FROM issue_comments c JOIN users u ON u.id = c.author_id WHERE c.id = ?
    """, id)
    if row.isSome:
      return some(toIssueComment(row.get()))
  none(IssueCommentRecord)

method redactIssueComment*(s: SqliteStore, id: int64,
    nowIso: string): bool {.gcsafe.} =
  withLock s.lock:
    s.db.exec("UPDATE issue_comments SET body = '', is_redacted = 1, updated_at = ? WHERE id = ?",
      nowIso, id)
    result = s.db.changes() > 0

method getPrCommentById*(s: SqliteStore,
    id: int64): Option[PrCommentRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("""
      SELECT c.id, c.pr_id, c.author_id, u.username, c.file_path, c.line_num, c.body, c.is_redacted, c.created_at
      FROM pr_comments c JOIN users u ON u.id = c.author_id WHERE c.id = ?
    """, id)
    if row.isSome:
      return some(toPrComment(row.get()))
  none(PrCommentRecord)

method redactPrComment*(s: SqliteStore, id: int64): bool {.gcsafe.} =
  withLock s.lock:
    s.db.exec("UPDATE pr_comments SET body = '', is_redacted = 1 WHERE id = ?", id)
    result = s.db.changes() > 0

method createModerationReport*(s: SqliteStore, reporterId: int64, targetType, targetId,
    reason, nowIso: string): ModerationReportRecord {.gcsafe.} =
  withLock s.lock:
    try:
      s.db.exec("""
        INSERT INTO moderation_reports(reporter_id, target_type, target_id, reason, status,
          resolved_by, resolution_note, created_at, resolved_at)
        VALUES(?, ?, ?, ?, 'open', NULL, '', ?, '')
      """, reporterId, targetType, targetId, reason, nowIso)
      let id = s.db.lastInsertRowId()
      let row = s.db.one("SELECT " & ReportCols &
        """ FROM moderation_reports m
            JOIN users u1 ON u1.id = m.reporter_id
            LEFT JOIN users u2 ON u2.id = m.resolved_by
            WHERE m.id = ?""", id)
      if row.isNone:
        raise newStoreError(seUnavailable, "inserted report not found")
      result = toReport(row.get())
    except SqliteError as e:
      raise mapSqliteErr(e)

method getModerationReportById*(s: SqliteStore,
    id: int64): Option[ModerationReportRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("SELECT " & ReportCols &
      """ FROM moderation_reports m
          JOIN users u1 ON u1.id = m.reporter_id
          LEFT JOIN users u2 ON u2.id = m.resolved_by
          WHERE m.id = ?""", id)
    if row.isSome:
      return some(toReport(row.get()))
  none(ModerationReportRecord)

method listModerationReports*(s: SqliteStore,
    query: ReportQuery): ReportPage {.gcsafe.} =
  let stNorm = query.status.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 20 elif query.perPage > 100: 100 else: query.perPage
  let offset = (page - 1) * perPage

  var clauses: seq[string] = @[]
  var params: seq[DbValue] = @[]
  if stNorm.len > 0 and stNorm != "all":
    clauses.add("LOWER(m.status) = ?")
    params.add(toDbValue(stNorm))

  let whereSql = if clauses.len > 0: " WHERE " & clauses.join(" AND ") else: ""
  let fromSql = """ FROM moderation_reports m
    JOIN users u1 ON u1.id = m.reporter_id
    LEFT JOIN users u2 ON u2.id = m.resolved_by""" & whereSql

  withLock s.lock:
    let cntVal = s.db.value("SELECT COUNT(*)" & fromSql, params)
    if cntVal.isSome:
      result.total = cntVal.get().fromDbValue(int64)
    var pageParams = params
    pageParams.add(toDbValue(perPage.int64))
    pageParams.add(toDbValue(offset.int64))
    for row in s.db.all("SELECT " & ReportCols & fromSql &
        " ORDER BY m.id DESC LIMIT ? OFFSET ?", pageParams):
      result.items.add(toReport(row))

method resolveModerationReport*(s: SqliteStore, id: int64, status: string,
    resolvedBy: int64, resolutionNote,
    nowIso: string): ModerationReportRecord {.gcsafe.} =
  withLock s.lock:
    let userCheck = s.db.value("SELECT 1 FROM users WHERE id = ?", resolvedBy)
    if userCheck.isNone:
      raise newStoreError(seNotFound, "resolver not found")
    let resByParam =
      if status == "open": DbValue(kind: sqliteNull)
      else: toDbValue(resolvedBy)
    let resAt = if status == "open": "" else: nowIso
    let params = @[toDbValue(status), resByParam, toDbValue(resolutionNote),
      toDbValue(resAt), toDbValue(id)]
    s.db.exec("""
      UPDATE moderation_reports
      SET status = ?, resolved_by = ?, resolution_note = ?, resolved_at = ?
      WHERE id = ?
    """, params)
    if s.db.changes() == 0:
      raise newStoreError(seNotFound, "report not found")
    let row = s.db.one("SELECT " & ReportCols &
      """ FROM moderation_reports m
          JOIN users u1 ON u1.id = m.reporter_id
          LEFT JOIN users u2 ON u2.id = m.resolved_by
          WHERE m.id = ?""", id)
    if row.isNone:
      raise newStoreError(seNotFound, "report not found")
    result = toReport(row.get())

method queryAuditLogs*(s: SqliteStore,
    query: AuditQuery): AuditLogPage {.gcsafe.} =
  let actorNorm = query.actorName.strip().toLowerAscii
  let actNorm = query.action.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 30 elif query.perPage > 100: 100 else: query.perPage
  let offset = (page - 1) * perPage

  var clauses: seq[string] = @[]
  var params: seq[DbValue] = @[]
  if actorNorm.len > 0:
    clauses.add("COALESCE(u.username_norm, '') LIKE ?")
    params.add(toDbValue("%" & actorNorm & "%"))
  if actNorm.len > 0:
    clauses.add("LOWER(a.action) LIKE ?")
    params.add(toDbValue("%" & actNorm & "%"))

  let whereSql = if clauses.len > 0: " WHERE " & clauses.join(" AND ") else: ""
  let fromSql = " FROM audit_logs a LEFT JOIN users u ON u.id = a.actor_id" & whereSql

  withLock s.lock:
    let cntVal = s.db.value("SELECT COUNT(*)" & fromSql, params)
    if cntVal.isSome:
      result.total = cntVal.get().fromDbValue(int64)
    var pageParams = params
    pageParams.add(toDbValue(perPage.int64))
    pageParams.add(toDbValue(offset.int64))
    for row in s.db.all("""
      SELECT a.id, a.actor_id, u.username, a.action, a.target_type, a.target_id,
        a.detail_json, a.ip_addr, a.created_at""" & fromSql &
      " ORDER BY a.id DESC LIMIT ? OFFSET ?", pageParams):
      result.items.add(toAudit(row))

proc countQuery(db: DbConn, sql: string): int64 {.gcsafe.} =
  let v = db.value(sql)
  if v.isSome: v.get().fromDbValue(int64) else: 0'i64

method getSiteCounts*(s: SqliteStore): SiteCounts {.gcsafe.} =
  withLock s.lock:
    result.users = countQuery(s.db, "SELECT COUNT(*) FROM users")
    result.activeUsers = countQuery(s.db, "SELECT COUNT(*) FROM users WHERE status = 'active'")
    result.suspendedUsers = countQuery(s.db, "SELECT COUNT(*) FROM users WHERE status = 'suspended'")
    result.bannedUsers = countQuery(s.db, "SELECT COUNT(*) FROM users WHERE status = 'banned'")
    result.repos = countQuery(s.db, "SELECT COUNT(*) FROM repositories")
    result.privateRepos = countQuery(s.db, "SELECT COUNT(*) FROM repositories WHERE is_private = 1")
    result.archivedRepos = countQuery(s.db, "SELECT COUNT(*) FROM repositories WHERE is_archived = 1")
    result.quarantinedRepos = countQuery(s.db, "SELECT COUNT(*) FROM repositories WHERE is_quarantined = 1")
    result.issues = countQuery(s.db, "SELECT COUNT(*) FROM issues")
    result.openIssues = countQuery(s.db, "SELECT COUNT(*) FROM issues WHERE state = 'open'")
    result.pullRequests = countQuery(s.db, "SELECT COUNT(*) FROM pull_requests")
    result.openPullRequests = countQuery(s.db, "SELECT COUNT(*) FROM pull_requests WHERE state = 'open'")
    result.openReports = countQuery(s.db, "SELECT COUNT(*) FROM moderation_reports WHERE status = 'open'")

method getAllSwitches*(s: SqliteStore): seq[SwitchRecord] {.gcsafe.} =
  withLock s.lock:
    for row in s.db.all("""
      SELECT key, value_json, updated_by, updated_at
      FROM ui_switches ORDER BY key ASC
    """):
      let updBy =
        if row[2].kind == sqliteNull: none(int64)
        else: some(row[2].fromDbValue(int64))
      result.add(SwitchRecord(
        key: row[0].fromDbValue(string),
        valueJson: row[1].fromDbValue(string),
        updatedBy: updBy,
        updatedAt: row[3].fromDbValue(string)
      ))

method upsertSwitches*(s: SqliteStore, items: seq[SwitchRecord]) {.gcsafe.} =
  if items.len == 0:
    return
  withLock s.lock:
    try:
      s.db.exec("BEGIN IMMEDIATE")
      for rec in items:
        let updParam = if rec.updatedBy.isSome: toDbValue(rec.updatedBy.get())
                       else: DbValue(kind: sqliteNull)
        let params = @[toDbValue(rec.key), toDbValue(rec.valueJson), updParam, toDbValue(rec.updatedAt)]
        s.db.exec("""
          INSERT INTO ui_switches(key, value_json, updated_by, updated_at)
          VALUES(?, ?, ?, ?)
          ON CONFLICT(key) DO UPDATE SET
            value_json = excluded.value_json,
            updated_by = excluded.updated_by,
            updated_at = excluded.updated_at
        """, params)
      s.db.exec("COMMIT")
    except SqliteError as e:
      try: s.db.exec("ROLLBACK")
      except CatchableError: discard
      raise mapSqliteErr(e)

method deleteSwitches*(s: SqliteStore, keys: seq[string]) {.gcsafe.} =
  withLock s.lock:
    try:
      if keys.len == 0:
        s.db.exec("DELETE FROM ui_switches")
        return
      s.db.exec("BEGIN IMMEDIATE")
      for k in keys:
        s.db.exec("DELETE FROM ui_switches WHERE key = ?", k)
      s.db.exec("COMMIT")
    except SqliteError as e:
      try: s.db.exec("ROLLBACK")
      except CatchableError: discard
      raise mapSqliteErr(e)
