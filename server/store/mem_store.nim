import std/[algorithm, locks, options, strutils, tables]

import store_iface

type
  MemStore* = ref object of Store
    lock: Lock
    nextUserId: int64
    nextTokenId: int64
    nextRepoId: int64
    nextAuditId: int64
    nextIssueId: int64
    nextIssueCommentId: int64
    nextPrId: int64
    nextPrCommentId: int64
    nextReportId: int64
    users: Table[int64, UserRecord]
    usersByName: Table[string, int64]
    usersByEmail: Table[string, int64]
    sessions: Table[string, SessionRecord]
    tokens: Table[int64, ApiTokenRecord]
    tokensByHash: Table[string, int64]
    repos: Table[int64, RepoRecord]
    reposByOwnerName: Table[string, int64]
    collaborators: Table[int64, Table[int64, CollaboratorRecord]]
    auditLogs: seq[AuditLogRecord]
    issues: Table[int64, IssueRecord]
    issuesByRepoNum: Table[string, int64]
    nextIssueNum: Table[int64, int64]
    issueComments: Table[int64, seq[IssueCommentRecord]]
    pulls: Table[int64, PullRequestRecord]
    pullsByRepoNum: Table[string, int64]
    nextPrNum: Table[int64, int64]
    prComments: Table[int64, seq[PrCommentRecord]]
    reports: Table[int64, ModerationReportRecord]
    switches: Table[string, SwitchRecord]

proc newMemStore*(): MemStore =
  result = MemStore(
    nextUserId: 1,
    nextTokenId: 1,
    nextRepoId: 1,
    nextAuditId: 1,
    nextIssueId: 1,
    nextIssueCommentId: 1,
    nextPrId: 1,
    nextPrCommentId: 1,
    nextReportId: 1,
    users: initTable[int64, UserRecord](),
    usersByName: initTable[string, int64](),
    usersByEmail: initTable[string, int64](),
    sessions: initTable[string, SessionRecord](),
    tokens: initTable[int64, ApiTokenRecord](),
    tokensByHash: initTable[string, int64](),
    repos: initTable[int64, RepoRecord](),
    reposByOwnerName: initTable[string, int64](),
    collaborators: initTable[int64, Table[int64, CollaboratorRecord]](),
    auditLogs: @[],
    issues: initTable[int64, IssueRecord](),
    issuesByRepoNum: initTable[string, int64](),
    nextIssueNum: initTable[int64, int64](),
    issueComments: initTable[int64, seq[IssueCommentRecord]](),
    pulls: initTable[int64, PullRequestRecord](),
    pullsByRepoNum: initTable[string, int64](),
    nextPrNum: initTable[int64, int64](),
    prComments: initTable[int64, seq[PrCommentRecord]](),
    reports: initTable[int64, ModerationReportRecord](),
    switches: initTable[string, SwitchRecord]()
  )
  initLock(result.lock)

proc repoKey(ownerId: int64, name: string): string =
  $ownerId & "/" & name.toLowerAscii

method closeStore*(s: MemStore) {.gcsafe.} =
  discard

method createUser*(s: MemStore, username, email, passwordHash, role,
    createdAt: string): UserRecord {.gcsafe.} =
  let uNorm = username.toLowerAscii
  let eNorm = email.toLowerAscii
  withLock s.lock:
    if uNorm in s.usersByName:
      raise newStoreError(seConflict, "username already exists")
    if eNorm in s.usersByEmail:
      raise newStoreError(seConflict, "email already exists")
    let id = s.nextUserId
    inc s.nextUserId
    result = UserRecord(
      id: id,
      username: username,
      email: email,
      passwordHash: passwordHash,
      role: role,
      status: "active",
      banReason: "",
      createdAt: createdAt
    )
    s.users[id] = result
    s.usersByName[uNorm] = id
    s.usersByEmail[eNorm] = id

method getUserById*(s: MemStore, id: int64): Option[UserRecord] {.gcsafe.} =
  withLock s.lock:
    if id in s.users:
      return some(s.users[id])
  none(UserRecord)

method getUserByUsername*(s: MemStore, username: string): Option[UserRecord] {.gcsafe.} =
  let uNorm = username.toLowerAscii
  withLock s.lock:
    if uNorm in s.usersByName:
      return some(s.users[s.usersByName[uNorm]])
  none(UserRecord)

method getUserByEmail*(s: MemStore, email: string): Option[UserRecord] {.gcsafe.} =
  let eNorm = email.toLowerAscii
  withLock s.lock:
    if eNorm in s.usersByEmail:
      return some(s.users[s.usersByEmail[eNorm]])
  none(UserRecord)

method countUsers*(s: MemStore): int64 {.gcsafe.} =
  withLock s.lock:
    result = s.users.len.int64

method updateUserRoleStatus*(s: MemStore, id: int64, role, status,
    banReason: string): UserRecord {.gcsafe.} =
  withLock s.lock:
    if id notin s.users:
      raise newStoreError(seNotFound, "user not found")
    var u = s.users[id]
    u.role = role
    u.status = status
    u.banReason = banReason
    s.users[id] = u
    result = u

method updateUserPassword*(s: MemStore, id: int64,
    passwordHash: string) {.gcsafe.} =
  withLock s.lock:
    if id notin s.users:
      raise newStoreError(seNotFound, "user not found")
    var u = s.users[id]
    u.passwordHash = passwordHash
    s.users[id] = u

method createSession*(s: MemStore, sess: SessionRecord) {.gcsafe.} =
  withLock s.lock:
    if sess.userId notin s.users:
      raise newStoreError(seNotFound, "user not found")
    s.sessions[sess.tokenHash] = sess

method getSession*(s: MemStore, tokenHash: string): Option[SessionRecord] {.gcsafe.} =
  withLock s.lock:
    if tokenHash in s.sessions:
      return some(s.sessions[tokenHash])
  none(SessionRecord)

method deleteSession*(s: MemStore, tokenHash: string) {.gcsafe.} =
  withLock s.lock:
    s.sessions.del(tokenHash)

method deleteSessionsForUser*(s: MemStore, userId: int64) {.gcsafe.} =
  withLock s.lock:
    var toDel: seq[string] = @[]
    for k, v in s.sessions:
      if v.userId == userId:
        toDel.add(k)
    for k in toDel:
      s.sessions.del(k)

method sweepExpiredSessions*(s: MemStore, nowIso: string): int64 {.gcsafe.} =
  withLock s.lock:
    var toDel: seq[string] = @[]
    for k, v in s.sessions:
      if v.expiresAt <= nowIso:
        toDel.add(k)
    for k in toDel:
      s.sessions.del(k)
    result = toDel.len.int64

method createApiToken*(s: MemStore, tok: ApiTokenRecord): ApiTokenRecord {.gcsafe.} =
  withLock s.lock:
    if tok.userId notin s.users:
      raise newStoreError(seNotFound, "user not found")
    if tok.tokenHash in s.tokensByHash:
      raise newStoreError(seConflict, "token already exists")
    result = tok
    result.id = s.nextTokenId
    inc s.nextTokenId
    s.tokens[result.id] = result
    s.tokensByHash[result.tokenHash] = result.id

method getApiTokenByHash*(s: MemStore, tokenHash: string): Option[ApiTokenRecord] {.gcsafe.} =
  withLock s.lock:
    if tokenHash in s.tokensByHash:
      let id = s.tokensByHash[tokenHash]
      if id in s.tokens:
        return some(s.tokens[id])
  none(ApiTokenRecord)

method listApiTokens*(s: MemStore, userId: int64): seq[ApiTokenRecord] {.gcsafe.} =
  withLock s.lock:
    for _, tok in s.tokens:
      if tok.userId == userId:
        result.add(tok)
  result.sort(proc(a, b: ApiTokenRecord): int = cmp(b.id, a.id))

method touchApiToken*(s: MemStore, id: int64, nowIso: string) {.gcsafe.} =
  withLock s.lock:
    if id in s.tokens:
      var tok = s.tokens[id]
      tok.lastUsedAt = nowIso
      s.tokens[id] = tok

method deleteApiToken*(s: MemStore, userId, tokenId: int64): bool {.gcsafe.} =
  withLock s.lock:
    if tokenId in s.tokens and s.tokens[tokenId].userId == userId:
      let h = s.tokens[tokenId].tokenHash
      s.tokens.del(tokenId)
      s.tokensByHash.del(h)
      return true
  false

method deleteApiTokensForUser*(s: MemStore, userId: int64) {.gcsafe.} =
  withLock s.lock:
    var toDel: seq[int64] = @[]
    for id, tok in s.tokens:
      if tok.userId == userId:
        toDel.add(id)
    for id in toDel:
      let h = s.tokens[id].tokenHash
      s.tokens.del(id)
      s.tokensByHash.del(h)

method createRepo*(s: MemStore, ownerId: int64, name, description,
    defaultBranch: string, isPrivate: bool, diskPath,
    nowIso: string): RepoRecord {.gcsafe.} =
  withLock s.lock:
    if ownerId notin s.users:
      raise newStoreError(seNotFound, "owner not found")
    let key = repoKey(ownerId, name)
    if key in s.reposByOwnerName:
      raise newStoreError(seConflict, "repository already exists")
    let id = s.nextRepoId
    inc s.nextRepoId
    result = RepoRecord(
      id: id,
      ownerId: ownerId,
      ownerName: s.users[ownerId].username,
      name: name,
      description: description,
      defaultBranch: defaultBranch,
      isPrivate: isPrivate,
      isArchived: false,
      isQuarantined: false,
      diskPath: diskPath,
      createdAt: nowIso,
      updatedAt: nowIso
    )
    s.repos[id] = result
    s.reposByOwnerName[key] = id

method getRepoById*(s: MemStore, id: int64): Option[RepoRecord] {.gcsafe.} =
  withLock s.lock:
    if id in s.repos:
      return some(s.repos[id])
  none(RepoRecord)

method getRepoByOwnerName*(s: MemStore, ownerName,
    repoName: string): Option[RepoRecord] {.gcsafe.} =
  let oNorm = ownerName.toLowerAscii
  withLock s.lock:
    if oNorm notin s.usersByName:
      return none(RepoRecord)
    let ownerId = s.usersByName[oNorm]
    let key = repoKey(ownerId, repoName)
    if key in s.reposByOwnerName:
      return some(s.repos[s.reposByOwnerName[key]])
  none(RepoRecord)

method listRepos*(s: MemStore, query: RepoQuery): RepoPage {.gcsafe.} =
  let qNorm = query.q.strip().toLowerAscii
  let ownerNorm = query.ownerName.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 20 elif query.perPage > 100: 100 else: query.perPage
  var matched: seq[RepoRecord] = @[]
  withLock s.lock:
    for _, r in s.repos:
      if ownerNorm.len > 0 and r.ownerName.toLowerAscii != ownerNorm:
        continue
      if qNorm.len > 0:
        if qNorm notin r.name.toLowerAscii and qNorm notin r.description.toLowerAscii and
            qNorm notin r.ownerName.toLowerAscii:
          continue
      var visible = not r.isPrivate
      if not visible:
        if query.viewerIsAdmin:
          visible = true
        elif query.viewerUserId.isSome:
          let vid = query.viewerUserId.get()
          if r.ownerId == vid:
            visible = true
          elif r.id in s.collaborators and vid in s.collaborators[r.id]:
            visible = true
      if visible:
        matched.add(r)
  matched.sort(proc(a, b: RepoRecord): int =
    let c = cmp(b.updatedAt, a.updatedAt)
    if c != 0: c else: cmp(b.id, a.id))
  result.total = matched.len.int64
  let offset = (page - 1) * perPage
  if offset < matched.len:
    let stopIdx = min(offset + perPage, matched.len)
    result.items = matched[offset ..< stopIdx]

method updateRepo*(s: MemStore, id: int64, description: string, isPrivate: bool,
    defaultBranch, nowIso: string): RepoRecord {.gcsafe.} =
  withLock s.lock:
    if id notin s.repos:
      raise newStoreError(seNotFound, "repository not found")
    var r = s.repos[id]
    r.description = description
    r.isPrivate = isPrivate
    r.defaultBranch = defaultBranch
    r.updatedAt = nowIso
    s.repos[id] = r
    result = r

method deleteRepo*(s: MemStore, id: int64): bool {.gcsafe.} =
  withLock s.lock:
    if id notin s.repos:
      return false
    let r = s.repos[id]
    s.reposByOwnerName.del(repoKey(r.ownerId, r.name))
    s.repos.del(id)
    s.collaborators.del(id)
    var delIssues: seq[int64] = @[]
    for iid, iss in s.issues:
      if iss.repoId == id:
        delIssues.add(iid)
        s.issuesByRepoNum.del($id & "#" & $iss.number)
    for iid in delIssues:
      s.issues.del(iid)
      s.issueComments.del(iid)
    s.nextIssueNum.del(id)
    var delPrs: seq[int64] = @[]
    for pid, pr in s.pulls:
      if pr.repoId == id:
        delPrs.add(pid)
        s.pullsByRepoNum.del($id & "#" & $pr.number)
    for pid in delPrs:
      s.pulls.del(pid)
      s.prComments.del(pid)
    s.nextPrNum.del(id)
    return true

method upsertCollaborator*(s: MemStore, repoId, userId: int64,
    permission, nowIso: string) {.gcsafe.} =
  withLock s.lock:
    if repoId notin s.repos:
      raise newStoreError(seNotFound, "repository not found")
    if userId notin s.users:
      raise newStoreError(seNotFound, "user not found")
    if repoId notin s.collaborators:
      s.collaborators[repoId] = initTable[int64, CollaboratorRecord]()
    s.collaborators[repoId][userId] = CollaboratorRecord(
      repoId: repoId,
      userId: userId,
      username: s.users[userId].username,
      permission: permission,
      addedAt: nowIso
    )

method getCollaboratorPermission*(s: MemStore, repoId,
    userId: int64): Option[string] {.gcsafe.} =
  withLock s.lock:
    if repoId in s.collaborators and userId in s.collaborators[repoId]:
      return some(s.collaborators[repoId][userId].permission)
  none(string)

method listCollaborators*(s: MemStore,
    repoId: int64): seq[CollaboratorRecord] {.gcsafe.} =
  withLock s.lock:
    if repoId in s.collaborators:
      for _, c in s.collaborators[repoId]:
        result.add(c)
  result.sort(proc(a, b: CollaboratorRecord): int = cmp(a.username.toLowerAscii, b.username.toLowerAscii))

method removeCollaborator*(s: MemStore, repoId, userId: int64): bool {.gcsafe.} =
  withLock s.lock:
    if repoId in s.collaborators and userId in s.collaborators[repoId]:
      s.collaborators[repoId].del(userId)
      return true
  false

method appendAuditLog*(s: MemStore, actorId: Option[int64], action, targetType,
    targetId, detailJson, ipAddr, createdAt: string): AuditLogRecord {.gcsafe.} =
  withLock s.lock:
    let id = s.nextAuditId
    inc s.nextAuditId
    let actorName =
      if actorId.isSome and actorId.get() in s.users: s.users[actorId.get()].username
      else: ""
    result = AuditLogRecord(
      id: id,
      actorId: actorId,
      actorName: actorName,
      action: action,
      targetType: targetType,
      targetId: targetId,
      detailJson: detailJson,
      ipAddr: ipAddr,
      createdAt: createdAt
    )
    s.auditLogs.add(result)

method listAuditLogs*(s: MemStore, limit,
    offset: int): seq[AuditLogRecord] {.gcsafe.} =
  let lim = if limit <= 0: 50 else: limit
  let off = if offset < 0: 0 else: offset
  withLock s.lock:
    var rev = s.auditLogs
    rev.reverse()
    if off < rev.len:
      let stopIdx = min(off + lim, rev.len)
      result = rev[off ..< stopIdx]

include mem_store_collab
include mem_store_admin
