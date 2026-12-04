# Included by mem_store.nim (keeps MemStore files under 450 lines).

method listUsers*(s: MemStore, query: UserQuery): UserPage {.gcsafe.} =
  let qNorm = query.q.strip().toLowerAscii
  let roleNorm = query.role.strip().toLowerAscii
  let stNorm = query.status.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 20 elif query.perPage > 100: 100 else: query.perPage
  var matched: seq[UserRecord] = @[]
  withLock s.lock:
    for _, u in s.users:
      if roleNorm.len > 0 and roleNorm != "all" and u.role.toLowerAscii != roleNorm:
        continue
      if stNorm.len > 0 and stNorm != "all" and u.status.toLowerAscii != stNorm:
        continue
      if qNorm.len > 0:
        if qNorm notin u.username.toLowerAscii and qNorm notin u.email.toLowerAscii:
          continue
      matched.add(u)
  matched.sort(proc(a, b: UserRecord): int = cmp(b.id, a.id))
  result.total = matched.len.int64
  let offset = (page - 1) * perPage
  if offset < matched.len:
    let stopIdx = min(offset + perPage, matched.len)
    result.items = matched[offset ..< stopIdx]

method listReposAdmin*(s: MemStore, query: AdminRepoQuery): RepoPage {.gcsafe.} =
  let qNorm = query.q.strip().toLowerAscii
  let stNorm = query.status.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 20 elif query.perPage > 100: 100 else: query.perPage
  var matched: seq[RepoRecord] = @[]
  withLock s.lock:
    for _, r in s.repos:
      case stNorm
      of "", "all": discard
      of "active":
        if r.isArchived or r.isQuarantined: continue
      of "archived":
        if not r.isArchived: continue
      of "quarantined":
        if not r.isQuarantined: continue
      of "private":
        if not r.isPrivate: continue
      of "public":
        if r.isPrivate: continue
      else: discard
      if qNorm.len > 0:
        if qNorm notin r.name.toLowerAscii and qNorm notin r.description.toLowerAscii and
            qNorm notin r.ownerName.toLowerAscii:
          continue
      matched.add(r)
  matched.sort(proc(a, b: RepoRecord): int =
    let c = cmp(b.updatedAt, a.updatedAt)
    if c != 0: c else: cmp(b.id, a.id))
  result.total = matched.len.int64
  let offset = (page - 1) * perPage
  if offset < matched.len:
    let stopIdx = min(offset + perPage, matched.len)
    result.items = matched[offset ..< stopIdx]

method updateRepoModeration*(s: MemStore, id: int64, isArchived, isQuarantined: bool,
    ownerId: int64, diskPath, nowIso: string): RepoRecord {.gcsafe.} =
  withLock s.lock:
    if id notin s.repos:
      raise newStoreError(seNotFound, "repository not found")
    if ownerId notin s.users:
      raise newStoreError(seNotFound, "owner not found")
    var r = s.repos[id]
    if ownerId != r.ownerId:
      let newKey = repoKey(ownerId, r.name)
      if newKey in s.reposByOwnerName:
        raise newStoreError(seConflict, "target owner already has a repository with that name")
      s.reposByOwnerName.del(repoKey(r.ownerId, r.name))
      s.reposByOwnerName[newKey] = id
      r.ownerId = ownerId
      r.ownerName = s.users[ownerId].username
      r.diskPath = diskPath
      if id in s.collaborators:
        s.collaborators[id].del(ownerId)
    r.isArchived = isArchived
    r.isQuarantined = isQuarantined
    r.updatedAt = nowIso
    s.repos[id] = r
    result = r

method getIssueCommentById*(s: MemStore,
    id: int64): Option[IssueCommentRecord] {.gcsafe.} =
  withLock s.lock:
    for _, list in s.issueComments:
      for c in list:
        if c.id == id:
          return some(c)
  none(IssueCommentRecord)

method redactIssueComment*(s: MemStore, id: int64,
    nowIso: string): bool {.gcsafe.} =
  withLock s.lock:
    for issId, list in s.issueComments.mpairs:
      for i in 0 ..< list.len:
        if list[i].id == id:
          list[i].body = ""
          list[i].isRedacted = true
          list[i].updatedAt = nowIso
          return true
  false

method getPrCommentById*(s: MemStore,
    id: int64): Option[PrCommentRecord] {.gcsafe.} =
  withLock s.lock:
    for _, list in s.prComments:
      for c in list:
        if c.id == id:
          return some(c)
  none(PrCommentRecord)

method redactPrComment*(s: MemStore, id: int64): bool {.gcsafe.} =
  withLock s.lock:
    for prId, list in s.prComments.mpairs:
      for i in 0 ..< list.len:
        if list[i].id == id:
          list[i].body = ""
          list[i].isRedacted = true
          return true
  false

method createModerationReport*(s: MemStore, reporterId: int64, targetType, targetId,
    reason, nowIso: string): ModerationReportRecord {.gcsafe.} =
  withLock s.lock:
    if reporterId notin s.users:
      raise newStoreError(seNotFound, "reporter not found")
    let id = s.nextReportId
    inc s.nextReportId
    result = ModerationReportRecord(
      id: id,
      reporterId: reporterId,
      reporterName: s.users[reporterId].username,
      targetType: targetType,
      targetId: targetId,
      reason: reason,
      status: "open",
      resolvedBy: none(int64),
      resolvedByName: "",
      resolutionNote: "",
      createdAt: nowIso,
      resolvedAt: ""
    )
    s.reports[id] = result

method getModerationReportById*(s: MemStore,
    id: int64): Option[ModerationReportRecord] {.gcsafe.} =
  withLock s.lock:
    if id in s.reports:
      return some(s.reports[id])
  none(ModerationReportRecord)

method listModerationReports*(s: MemStore,
    query: ReportQuery): ReportPage {.gcsafe.} =
  let stNorm = query.status.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 20 elif query.perPage > 100: 100 else: query.perPage
  var matched: seq[ModerationReportRecord] = @[]
  withLock s.lock:
    for _, rep in s.reports:
      if stNorm.len > 0 and stNorm != "all" and rep.status.toLowerAscii != stNorm:
        continue
      matched.add(rep)
  matched.sort(proc(a, b: ModerationReportRecord): int = cmp(b.id, a.id))
  result.total = matched.len.int64
  let offset = (page - 1) * perPage
  if offset < matched.len:
    let stopIdx = min(offset + perPage, matched.len)
    result.items = matched[offset ..< stopIdx]

method resolveModerationReport*(s: MemStore, id: int64, status: string,
    resolvedBy: int64, resolutionNote,
    nowIso: string): ModerationReportRecord {.gcsafe.} =
  withLock s.lock:
    if id notin s.reports:
      raise newStoreError(seNotFound, "report not found")
    if resolvedBy notin s.users:
      raise newStoreError(seNotFound, "resolver not found")
    var rep = s.reports[id]
    rep.status = status
    if status == "open":
      rep.resolvedBy = none(int64)
      rep.resolvedByName = ""
      rep.resolutionNote = resolutionNote
      rep.resolvedAt = ""
    else:
      rep.resolvedBy = some(resolvedBy)
      rep.resolvedByName = s.users[resolvedBy].username
      rep.resolutionNote = resolutionNote
      rep.resolvedAt = nowIso
    s.reports[id] = rep
    result = rep

method queryAuditLogs*(s: MemStore,
    query: AuditQuery): AuditLogPage {.gcsafe.} =
  let actorNorm = query.actorName.strip().toLowerAscii
  let actNorm = query.action.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 30 elif query.perPage > 100: 100 else: query.perPage
  var matched: seq[AuditLogRecord] = @[]
  withLock s.lock:
    for i in countdown(s.auditLogs.high, 0):
      var entry = s.auditLogs[i]
      if entry.actorId.isSome and entry.actorId.get() in s.users:
        entry.actorName = s.users[entry.actorId.get()].username
      if actorNorm.len > 0 and actorNorm notin entry.actorName.toLowerAscii:
        continue
      if actNorm.len > 0 and actNorm notin entry.action.toLowerAscii:
        continue
      matched.add(entry)
  result.total = matched.len.int64
  let offset = (page - 1) * perPage
  if offset < matched.len:
    let stopIdx = min(offset + perPage, matched.len)
    result.items = matched[offset ..< stopIdx]

method getSiteCounts*(s: MemStore): SiteCounts {.gcsafe.} =
  withLock s.lock:
    for _, u in s.users:
      inc result.users
      case u.status
      of "active": inc result.activeUsers
      of "suspended": inc result.suspendedUsers
      of "banned": inc result.bannedUsers
      else: discard
    for _, r in s.repos:
      inc result.repos
      if r.isPrivate: inc result.privateRepos
      if r.isArchived: inc result.archivedRepos
      if r.isQuarantined: inc result.quarantinedRepos
    for _, iss in s.issues:
      inc result.issues
      if iss.state == "open": inc result.openIssues
    for _, pr in s.pulls:
      inc result.pullRequests
      if pr.state == "open": inc result.openPullRequests
    for _, rep in s.reports:
      if rep.status == "open": inc result.openReports

method getAllSwitches*(s: MemStore): seq[SwitchRecord] {.gcsafe.} =
  withLock s.lock:
    for _, rec in s.switches:
      result.add(rec)
  result.sort(proc(a, b: SwitchRecord): int = cmp(a.key, b.key))

method upsertSwitches*(s: MemStore, items: seq[SwitchRecord]) {.gcsafe.} =
  withLock s.lock:
    for rec in items:
      s.switches[rec.key] = rec

method deleteSwitches*(s: MemStore, keys: seq[string]) {.gcsafe.} =
  withLock s.lock:
    if keys.len == 0:
      s.switches.clear()
    else:
      for k in keys:
        s.switches.del(k)
