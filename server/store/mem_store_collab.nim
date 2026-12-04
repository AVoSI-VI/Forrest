# Included by mem_store.nim (keeps MemStore files under 400 lines).

proc issueNumberKey(repoId, number: int64): string =
  $repoId & "#" & $number

proc hasLabelIgnoreCase(labels: seq[string], wanted: string): bool =
  let w = wanted.toLowerAscii
  for lb in labels:
    if lb.toLowerAscii == w:
      return true
  false

method createIssue*(s: MemStore, repoId, authorId: int64, title, body: string,
    labels: seq[string], nowIso: string): IssueRecord {.gcsafe.} =
  withLock s.lock:
    if repoId notin s.repos:
      raise newStoreError(seNotFound, "repository not found")
    if authorId notin s.users:
      raise newStoreError(seNotFound, "author not found")
    let id = s.nextIssueId
    inc s.nextIssueId
    let num = s.nextIssueNum.getOrDefault(repoId, 1'i64)
    s.nextIssueNum[repoId] = num + 1
    result = IssueRecord(
      id: id,
      repoId: repoId,
      number: num,
      authorId: authorId,
      authorName: s.users[authorId].username,
      title: title,
      body: body,
      labels: labels,
      state: "open",
      isLocked: false,
      commentCount: 0,
      createdAt: nowIso,
      updatedAt: nowIso
    )
    s.issues[id] = result
    s.issuesByRepoNum[issueNumberKey(repoId, num)] = id

method getIssueByNumber*(s: MemStore, repoId,
    number: int64): Option[IssueRecord] {.gcsafe.} =
  withLock s.lock:
    let k = issueNumberKey(repoId, number)
    if k in s.issuesByRepoNum:
      let id = s.issuesByRepoNum[k]
      if id in s.issues:
        var rec = s.issues[id]
        rec.commentCount = s.issueComments.getOrDefault(id, @[]).len.int64
        return some(rec)
  none(IssueRecord)

method getIssueById*(s: MemStore, id: int64): Option[IssueRecord] {.gcsafe.} =
  withLock s.lock:
    if id in s.issues:
      var rec = s.issues[id]
      rec.commentCount = s.issueComments.getOrDefault(id, @[]).len.int64
      return some(rec)
  none(IssueRecord)

method listIssues*(s: MemStore, query: IssueQuery): IssuePage {.gcsafe.} =
  let st = query.state.strip().toLowerAscii
  let lb = query.label.strip()
  let qNorm = query.q.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 20 elif query.perPage > 100: 100 else: query.perPage
  var matched: seq[IssueRecord] = @[]
  withLock s.lock:
    for id, raw in s.issues:
      if raw.repoId != query.repoId:
        continue
      if st.len > 0 and st != "all" and raw.state != st:
        continue
      if lb.len > 0 and not hasLabelIgnoreCase(raw.labels, lb):
        continue
      if qNorm.len > 0:
        if qNorm notin raw.title.toLowerAscii and qNorm notin raw.body.toLowerAscii:
          continue
      var rec = raw
      rec.commentCount = s.issueComments.getOrDefault(id, @[]).len.int64
      matched.add(rec)
  matched.sort(proc(a, b: IssueRecord): int = cmp(b.number, a.number))
  result.total = matched.len.int64
  let offset = (page - 1) * perPage
  if offset < matched.len:
    let stopIdx = min(offset + perPage, matched.len)
    result.items = matched[offset ..< stopIdx]

method updateIssue*(s: MemStore, repoId, number: int64, title, body: string,
    labels: seq[string], state: string, isLocked: bool,
    nowIso: string): IssueRecord {.gcsafe.} =
  withLock s.lock:
    let k = issueNumberKey(repoId, number)
    if k notin s.issuesByRepoNum:
      raise newStoreError(seNotFound, "issue not found")
    let id = s.issuesByRepoNum[k]
    var rec = s.issues[id]
    rec.title = title
    rec.body = body
    rec.labels = labels
    rec.state = state
    rec.isLocked = isLocked
    rec.updatedAt = nowIso
    s.issues[id] = rec
    rec.commentCount = s.issueComments.getOrDefault(id, @[]).len.int64
    result = rec

method createIssueComment*(s: MemStore, issueId, authorId: int64, body,
    nowIso: string): IssueCommentRecord {.gcsafe.} =
  withLock s.lock:
    if issueId notin s.issues:
      raise newStoreError(seNotFound, "issue not found")
    if authorId notin s.users:
      raise newStoreError(seNotFound, "author not found")
    let id = s.nextIssueCommentId
    inc s.nextIssueCommentId
    result = IssueCommentRecord(
      id: id,
      issueId: issueId,
      authorId: authorId,
      authorName: s.users[authorId].username,
      body: body,
      isRedacted: false,
      createdAt: nowIso,
      updatedAt: nowIso
    )
    if issueId notin s.issueComments:
      s.issueComments[issueId] = @[]
    s.issueComments[issueId].add(result)
    var iss = s.issues[issueId]
    iss.updatedAt = nowIso
    s.issues[issueId] = iss

method listIssueComments*(s: MemStore,
    issueId: int64): seq[IssueCommentRecord] {.gcsafe.} =
  withLock s.lock:
    result = s.issueComments.getOrDefault(issueId, @[])

method createPullRequest*(s: MemStore, repoId, authorId: int64, title, body,
    sourceBranch, targetBranch, nowIso: string): PullRequestRecord {.gcsafe.} =
  withLock s.lock:
    if repoId notin s.repos:
      raise newStoreError(seNotFound, "repository not found")
    if authorId notin s.users:
      raise newStoreError(seNotFound, "author not found")
    let id = s.nextPrId
    inc s.nextPrId
    let num = s.nextPrNum.getOrDefault(repoId, 1'i64)
    s.nextPrNum[repoId] = num + 1
    result = PullRequestRecord(
      id: id,
      repoId: repoId,
      number: num,
      authorId: authorId,
      authorName: s.users[authorId].username,
      title: title,
      body: body,
      sourceBranch: sourceBranch,
      targetBranch: targetBranch,
      state: "open",
      mergeCommitOid: "",
      isLocked: false,
      commentCount: 0,
      createdAt: nowIso,
      updatedAt: nowIso
    )
    s.pulls[id] = result
    s.pullsByRepoNum[issueNumberKey(repoId, num)] = id

method getPullRequestByNumber*(s: MemStore, repoId,
    number: int64): Option[PullRequestRecord] {.gcsafe.} =
  withLock s.lock:
    let k = issueNumberKey(repoId, number)
    if k in s.pullsByRepoNum:
      let id = s.pullsByRepoNum[k]
      if id in s.pulls:
        var rec = s.pulls[id]
        rec.commentCount = s.prComments.getOrDefault(id, @[]).len.int64
        return some(rec)
  none(PullRequestRecord)

method getPullRequestById*(s: MemStore,
    id: int64): Option[PullRequestRecord] {.gcsafe.} =
  withLock s.lock:
    if id in s.pulls:
      var rec = s.pulls[id]
      rec.commentCount = s.prComments.getOrDefault(id, @[]).len.int64
      return some(rec)
  none(PullRequestRecord)

method listPullRequests*(s: MemStore, query: PullQuery): PullPage {.gcsafe.} =
  let st = query.state.strip().toLowerAscii
  let page = if query.page < 1: 1 else: query.page
  let perPage = if query.perPage < 1: 20 elif query.perPage > 100: 100 else: query.perPage
  var matched: seq[PullRequestRecord] = @[]
  withLock s.lock:
    for id, raw in s.pulls:
      if raw.repoId != query.repoId:
        continue
      if st.len > 0 and st != "all" and raw.state != st:
        continue
      var rec = raw
      rec.commentCount = s.prComments.getOrDefault(id, @[]).len.int64
      matched.add(rec)
  matched.sort(proc(a, b: PullRequestRecord): int = cmp(b.number, a.number))
  result.total = matched.len.int64
  let offset = (page - 1) * perPage
  if offset < matched.len:
    let stopIdx = min(offset + perPage, matched.len)
    result.items = matched[offset ..< stopIdx]

method updatePullRequest*(s: MemStore, repoId, number: int64, title, body, state,
    mergeCommitOid: string, isLocked: bool,
    nowIso: string): PullRequestRecord {.gcsafe.} =
  withLock s.lock:
    let k = issueNumberKey(repoId, number)
    if k notin s.pullsByRepoNum:
      raise newStoreError(seNotFound, "pull request not found")
    let id = s.pullsByRepoNum[k]
    var rec = s.pulls[id]
    rec.title = title
    rec.body = body
    rec.state = state
    rec.mergeCommitOid = mergeCommitOid
    rec.isLocked = isLocked
    rec.updatedAt = nowIso
    s.pulls[id] = rec
    rec.commentCount = s.prComments.getOrDefault(id, @[]).len.int64
    result = rec

method createPrComment*(s: MemStore, prId, authorId: int64, filePath: string,
    lineNum: int, body, nowIso: string): PrCommentRecord {.gcsafe.} =
  withLock s.lock:
    if prId notin s.pulls:
      raise newStoreError(seNotFound, "pull request not found")
    if authorId notin s.users:
      raise newStoreError(seNotFound, "author not found")
    let id = s.nextPrCommentId
    inc s.nextPrCommentId
    result = PrCommentRecord(
      id: id,
      prId: prId,
      authorId: authorId,
      authorName: s.users[authorId].username,
      filePath: filePath,
      lineNum: lineNum,
      body: body,
      isRedacted: false,
      createdAt: nowIso
    )
    if prId notin s.prComments:
      s.prComments[prId] = @[]
    s.prComments[prId].add(result)
    var pr = s.pulls[prId]
    pr.updatedAt = nowIso
    s.pulls[prId] = pr

method listPrComments*(s: MemStore,
    prId: int64): seq[PrCommentRecord] {.gcsafe.} =
  withLock s.lock:
    result = s.prComments.getOrDefault(prId, @[])
