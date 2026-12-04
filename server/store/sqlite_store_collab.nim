# Included by sqlite_store.nim (keeps SqliteStore files under 450 lines).

const IssueCols = """i.id, i.repo_id, i.number, i.author_id, u.username, i.title, i.body,
  i.labels_json, i.state, i.is_locked,
  (SELECT COUNT(*) FROM issue_comments ic WHERE ic.issue_id = i.id),
  i.created_at, i.updated_at"""

const PrCols = """p.id, p.repo_id, p.number, p.author_id, u.username, p.title, p.body,
  p.source_branch, p.target_branch, p.state, p.merge_commit_oid, p.is_locked,
  (SELECT COUNT(*) FROM pr_comments pc WHERE pc.pr_id = p.id),
  p.created_at, p.updated_at"""

proc parseLabelsJson(raw: string): seq[string] {.gcsafe.} =
  if raw.len == 0:
    return @[]
  try:
    result = raw.fromJson(seq[string])
  except CatchableError:
    result = @[]

proc hasLabelCaseInsensitive(labels: seq[string], wanted: string): bool {.gcsafe.} =
  let w = wanted.toLowerAscii
  for lb in labels:
    if lb.toLowerAscii == w:
      return true
  false

proc toIssue(row: ResultRow): IssueRecord {.gcsafe.} =
  IssueRecord(
    id: row[0].fromDbValue(int64),
    repoId: row[1].fromDbValue(int64),
    number: row[2].fromDbValue(int64),
    authorId: row[3].fromDbValue(int64),
    authorName: row[4].fromDbValue(string),
    title: row[5].fromDbValue(string),
    body: row[6].fromDbValue(string),
    labels: parseLabelsJson(row[7].fromDbValue(string)),
    state: row[8].fromDbValue(string),
    isLocked: row[9].fromDbValue(int64) != 0,
    commentCount: row[10].fromDbValue(int64),
    createdAt: row[11].fromDbValue(string),
    updatedAt: row[12].fromDbValue(string)
  )

proc toIssueComment(row: ResultRow): IssueCommentRecord {.gcsafe.} =
  IssueCommentRecord(
    id: row[0].fromDbValue(int64),
    issueId: row[1].fromDbValue(int64),
    authorId: row[2].fromDbValue(int64),
    authorName: row[3].fromDbValue(string),
    body: row[4].fromDbValue(string),
    isRedacted: row[5].fromDbValue(int64) != 0,
    createdAt: row[6].fromDbValue(string),
    updatedAt: row[7].fromDbValue(string)
  )

proc toPullRequest(row: ResultRow): PullRequestRecord {.gcsafe.} =
  PullRequestRecord(
    id: row[0].fromDbValue(int64),
    repoId: row[1].fromDbValue(int64),
    number: row[2].fromDbValue(int64),
    authorId: row[3].fromDbValue(int64),
    authorName: row[4].fromDbValue(string),
    title: row[5].fromDbValue(string),
    body: row[6].fromDbValue(string),
    sourceBranch: row[7].fromDbValue(string),
    targetBranch: row[8].fromDbValue(string),
    state: row[9].fromDbValue(string),
    mergeCommitOid: row[10].fromDbValue(string),
    isLocked: row[11].fromDbValue(int64) != 0,
    commentCount: row[12].fromDbValue(int64),
    createdAt: row[13].fromDbValue(string),
    updatedAt: row[14].fromDbValue(string)
  )

proc toPrComment(row: ResultRow): PrCommentRecord {.gcsafe.} =
  PrCommentRecord(
    id: row[0].fromDbValue(int64),
    prId: row[1].fromDbValue(int64),
    authorId: row[2].fromDbValue(int64),
    authorName: row[3].fromDbValue(string),
    filePath: row[4].fromDbValue(string),
    lineNum: row[5].fromDbValue(int64).int,
    body: row[6].fromDbValue(string),
    isRedacted: row[7].fromDbValue(int64) != 0,
    createdAt: row[8].fromDbValue(string)
  )

method createIssue*(s: SqliteStore, repoId, authorId: int64, title, body: string,
    labels: seq[string], nowIso: string): IssueRecord {.gcsafe.} =
  let labelsJson = labels.toJson()
  withLock s.lock:
    try:
      let maxVal = s.db.value("SELECT COALESCE(MAX(number), 0) FROM issues WHERE repo_id = ?", repoId)
      let nextNum = (if maxVal.isSome: maxVal.get().fromDbValue(int64) else: 0'i64) + 1
      s.db.exec("""
        INSERT INTO issues(repo_id, number, author_id, title, body, labels_json, state, is_locked, created_at, updated_at)
        VALUES(?, ?, ?, ?, ?, ?, 'open', 0, ?, ?)
      """, repoId, nextNum, authorId, title, body, labelsJson, nowIso, nowIso)
      let id = s.db.lastInsertRowId()
      let row = s.db.one("SELECT " & IssueCols &
        " FROM issues i JOIN users u ON u.id = i.author_id WHERE i.id = ?", id)
      if row.isNone:
        raise newStoreError(seUnavailable, "inserted issue not found")
      result = toIssue(row.get())
    except SqliteError as e:
      raise mapSqliteErr(e)

method getIssueByNumber*(s: SqliteStore, repoId,
    number: int64): Option[IssueRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("SELECT " & IssueCols &
      " FROM issues i JOIN users u ON u.id = i.author_id WHERE i.repo_id = ? AND i.number = ?",
      repoId, number)
    if row.isSome:
      return some(toIssue(row.get()))
  none(IssueRecord)

method getIssueById*(s: SqliteStore, id: int64): Option[IssueRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("SELECT " & IssueCols &
      " FROM issues i JOIN users u ON u.id = i.author_id WHERE i.id = ?", id)
    if row.isSome:
      return some(toIssue(row.get()))
  none(IssueRecord)

method listIssues*(s: SqliteStore, query: IssueQuery): IssuePage {.gcsafe.} =
  let st = query.state.strip().toLowerAscii
  let lb = query.label.strip()
  let qNorm = query.q.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 20 elif query.perPage > 100: 100 else: query.perPage
  let offset = (page - 1) * perPage

  var clauses = @["i.repo_id = ?"]
  var params = @[toDbValue(query.repoId)]
  if st.len > 0 and st != "all":
    clauses.add("i.state = ?")
    params.add(toDbValue(st))
  if qNorm.len > 0:
    let pat = "%" & qNorm & "%"
    clauses.add("(LOWER(i.title) LIKE ? OR LOWER(i.body) LIKE ?)")
    params.add(toDbValue(pat))
    params.add(toDbValue(pat))

  let fromSql = " FROM issues i JOIN users u ON u.id = i.author_id WHERE " & clauses.join(" AND ")

  withLock s.lock:
    if lb.len == 0:
      let cntVal = s.db.value("SELECT COUNT(*)" & fromSql, params)
      if cntVal.isSome:
        result.total = cntVal.get().fromDbValue(int64)
      var pageParams = params
      pageParams.add(toDbValue(perPage.int64))
      pageParams.add(toDbValue(offset.int64))
      for row in s.db.all("SELECT " & IssueCols & fromSql &
          " ORDER BY i.number DESC LIMIT ? OFFSET ?", pageParams):
        result.items.add(toIssue(row))
    else:
      var matched: seq[IssueRecord] = @[]
      for row in s.db.all("SELECT " & IssueCols & fromSql & " ORDER BY i.number DESC", params):
        let rec = toIssue(row)
        if hasLabelCaseInsensitive(rec.labels, lb):
          matched.add(rec)
      result.total = matched.len.int64
      if offset < matched.len:
        let stopIdx = min(offset + perPage, matched.len)
        result.items = matched[offset ..< stopIdx]

method updateIssue*(s: SqliteStore, repoId, number: int64, title, body: string,
    labels: seq[string], state: string, isLocked: bool,
    nowIso: string): IssueRecord {.gcsafe.} =
  let labelsJson = labels.toJson()
  let lockInt = if isLocked: 1'i64 else: 0'i64
  withLock s.lock:
    s.db.exec("""
      UPDATE issues
      SET title = ?, body = ?, labels_json = ?, state = ?, is_locked = ?, updated_at = ?
      WHERE repo_id = ? AND number = ?
    """, title, body, labelsJson, state, lockInt, nowIso, repoId, number)
    if s.db.changes() == 0:
      raise newStoreError(seNotFound, "issue not found")
    let row = s.db.one("SELECT " & IssueCols &
      " FROM issues i JOIN users u ON u.id = i.author_id WHERE i.repo_id = ? AND i.number = ?",
      repoId, number)
    if row.isNone:
      raise newStoreError(seNotFound, "issue not found")
    result = toIssue(row.get())

method createIssueComment*(s: SqliteStore, issueId, authorId: int64, body,
    nowIso: string): IssueCommentRecord {.gcsafe.} =
  withLock s.lock:
    try:
      s.db.exec("""
        INSERT INTO issue_comments(issue_id, author_id, body, is_redacted, created_at, updated_at)
        VALUES(?, ?, ?, 0, ?, ?)
      """, issueId, authorId, body, nowIso, nowIso)
      let id = s.db.lastInsertRowId()
      s.db.exec("UPDATE issues SET updated_at = ? WHERE id = ?", nowIso, issueId)
      let row = s.db.one("""
        SELECT c.id, c.issue_id, c.author_id, u.username, c.body, c.is_redacted, c.created_at, c.updated_at
        FROM issue_comments c JOIN users u ON u.id = c.author_id WHERE c.id = ?
      """, id)
      if row.isNone:
        raise newStoreError(seUnavailable, "inserted comment not found")
      result = toIssueComment(row.get())
    except SqliteError as e:
      raise mapSqliteErr(e)

method listIssueComments*(s: SqliteStore,
    issueId: int64): seq[IssueCommentRecord] {.gcsafe.} =
  withLock s.lock:
    for row in s.db.all("""
      SELECT c.id, c.issue_id, c.author_id, u.username, c.body, c.is_redacted, c.created_at, c.updated_at
      FROM issue_comments c JOIN users u ON u.id = c.author_id
      WHERE c.issue_id = ? ORDER BY c.id ASC
    """, issueId):
      result.add(toIssueComment(row))

method createPullRequest*(s: SqliteStore, repoId, authorId: int64, title, body,
    sourceBranch, targetBranch, nowIso: string): PullRequestRecord {.gcsafe.} =
  withLock s.lock:
    try:
      let maxVal = s.db.value("SELECT COALESCE(MAX(number), 0) FROM pull_requests WHERE repo_id = ?", repoId)
      let nextNum = (if maxVal.isSome: maxVal.get().fromDbValue(int64) else: 0'i64) + 1
      s.db.exec("""
        INSERT INTO pull_requests(repo_id, number, author_id, title, body, source_branch,
          target_branch, state, merge_commit_oid, is_locked, created_at, updated_at)
        VALUES(?, ?, ?, ?, ?, ?, ?, 'open', '', 0, ?, ?)
      """, repoId, nextNum, authorId, title, body, sourceBranch, targetBranch, nowIso, nowIso)
      let id = s.db.lastInsertRowId()
      let row = s.db.one("SELECT " & PrCols &
        " FROM pull_requests p JOIN users u ON u.id = p.author_id WHERE p.id = ?", id)
      if row.isNone:
        raise newStoreError(seUnavailable, "inserted pull request not found")
      result = toPullRequest(row.get())
    except SqliteError as e:
      raise mapSqliteErr(e)

method getPullRequestByNumber*(s: SqliteStore, repoId,
    number: int64): Option[PullRequestRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("SELECT " & PrCols &
      " FROM pull_requests p JOIN users u ON u.id = p.author_id WHERE p.repo_id = ? AND p.number = ?",
      repoId, number)
    if row.isSome:
      return some(toPullRequest(row.get()))
  none(PullRequestRecord)

method getPullRequestById*(s: SqliteStore,
    id: int64): Option[PullRequestRecord] {.gcsafe.} =
  withLock s.lock:
    let row = s.db.one("SELECT " & PrCols &
      " FROM pull_requests p JOIN users u ON u.id = p.author_id WHERE p.id = ?", id)
    if row.isSome:
      return some(toPullRequest(row.get()))
  none(PullRequestRecord)

method listPullRequests*(s: SqliteStore, query: PullQuery): PullPage {.gcsafe.} =
  let st = query.state.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 20 elif query.perPage > 100: 100 else: query.perPage
  let offset = (page - 1) * perPage

  var clauses = @["p.repo_id = ?"]
  var params = @[toDbValue(query.repoId)]
  if st.len > 0 and st != "all":
    clauses.add("p.state = ?")
    params.add(toDbValue(st))

  let fromSql = " FROM pull_requests p JOIN users u ON u.id = p.author_id WHERE " & clauses.join(" AND ")
  withLock s.lock:
    let cntVal = s.db.value("SELECT COUNT(*)" & fromSql, params)
    if cntVal.isSome:
      result.total = cntVal.get().fromDbValue(int64)
    var pageParams = params
    pageParams.add(toDbValue(perPage.int64))
    pageParams.add(toDbValue(offset.int64))
    for row in s.db.all("SELECT " & PrCols & fromSql &
        " ORDER BY p.number DESC LIMIT ? OFFSET ?", pageParams):
      result.items.add(toPullRequest(row))

method updatePullRequest*(s: SqliteStore, repoId, number: int64, title, body, state,
    mergeCommitOid: string, isLocked: bool,
    nowIso: string): PullRequestRecord {.gcsafe.} =
  let lockInt = if isLocked: 1'i64 else: 0'i64
  withLock s.lock:
    s.db.exec("""
      UPDATE pull_requests
      SET title = ?, body = ?, state = ?, merge_commit_oid = ?, is_locked = ?, updated_at = ?
      WHERE repo_id = ? AND number = ?
    """, title, body, state, mergeCommitOid, lockInt, nowIso, repoId, number)
    if s.db.changes() == 0:
      raise newStoreError(seNotFound, "pull request not found")
    let row = s.db.one("SELECT " & PrCols &
      " FROM pull_requests p JOIN users u ON u.id = p.author_id WHERE p.repo_id = ? AND p.number = ?",
      repoId, number)
    if row.isNone:
      raise newStoreError(seNotFound, "pull request not found")
    result = toPullRequest(row.get())

method createPrComment*(s: SqliteStore, prId, authorId: int64, filePath: string,
    lineNum: int, body, nowIso: string): PrCommentRecord {.gcsafe.} =
  withLock s.lock:
    try:
      s.db.exec("""
        INSERT INTO pr_comments(pr_id, author_id, file_path, line_num, body, is_redacted, created_at)
        VALUES(?, ?, ?, ?, ?, 0, ?)
      """, prId, authorId, filePath, lineNum.int64, body, nowIso)
      let id = s.db.lastInsertRowId()
      s.db.exec("UPDATE pull_requests SET updated_at = ? WHERE id = ?", nowIso, prId)
      let row = s.db.one("""
        SELECT c.id, c.pr_id, c.author_id, u.username, c.file_path, c.line_num, c.body, c.is_redacted, c.created_at
        FROM pr_comments c JOIN users u ON u.id = c.author_id WHERE c.id = ?
      """, id)
      if row.isNone:
        raise newStoreError(seUnavailable, "inserted pr comment not found")
      result = toPrComment(row.get())
    except SqliteError as e:
      raise mapSqliteErr(e)

method listPrComments*(s: SqliteStore,
    prId: int64): seq[PrCommentRecord] {.gcsafe.} =
  withLock s.lock:
    for row in s.db.all("""
      SELECT c.id, c.pr_id, c.author_id, u.username, c.file_path, c.line_num, c.body, c.is_redacted, c.created_at
      FROM pr_comments c JOIN users u ON u.id = c.author_id
      WHERE c.pr_id = ? ORDER BY c.id ASC
    """, prId):
      result.add(toPrComment(row))
