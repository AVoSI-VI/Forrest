import std/options

type
  StoreErrorKind* = enum
    seNotFound
    seConflict
    seUnavailable

  StoreError* = object of CatchableError
    kind*: StoreErrorKind

  UserRecord* = object
    id*: int64
    username*: string
    email*: string
    passwordHash*: string
    role*: string
    status*: string
    banReason*: string
    createdAt*: string

  SessionRecord* = object
    tokenHash*: string
    userId*: int64
    csrfSecret*: string
    ipAddr*: string
    userAgent*: string
    expiresAt*: string
    createdAt*: string

  ApiTokenRecord* = object
    id*: int64
    userId*: int64
    name*: string
    tokenHash*: string
    scopes*: string
    expiresAt*: string
    lastUsedAt*: string
    createdAt*: string

  RepoRecord* = object
    id*: int64
    ownerId*: int64
    ownerName*: string
    name*: string
    description*: string
    defaultBranch*: string
    isPrivate*: bool
    isArchived*: bool
    isQuarantined*: bool
    diskPath*: string
    createdAt*: string
    updatedAt*: string

  CollaboratorRecord* = object
    repoId*: int64
    userId*: int64
    username*: string
    permission*: string
    addedAt*: string

  AuditLogRecord* = object
    id*: int64
    actorId*: Option[int64]
    action*: string
    targetType*: string
    targetId*: string
    detailJson*: string
    ipAddr*: string
    createdAt*: string

  RepoQuery* = object
    q*: string
    ownerName*: string
    viewerUserId*: Option[int64]
    viewerIsAdmin*: bool
    page*: int
    perPage*: int

  RepoPage* = object
    items*: seq[RepoRecord]
    total*: int64

  IssueRecord* = object
    id*: int64
    repoId*: int64
    number*: int64
    authorId*: int64
    authorName*: string
    title*: string
    body*: string
    labels*: seq[string]
    state*: string
    isLocked*: bool
    commentCount*: int64
    createdAt*: string
    updatedAt*: string

  IssueCommentRecord* = object
    id*: int64
    issueId*: int64
    authorId*: int64
    authorName*: string
    body*: string
    isRedacted*: bool
    createdAt*: string
    updatedAt*: string

  IssueQuery* = object
    repoId*: int64
    state*: string
    label*: string
    q*: string
    page*: int
    perPage*: int

  IssuePage* = object
    items*: seq[IssueRecord]
    total*: int64

  PullRequestRecord* = object
    id*: int64
    repoId*: int64
    number*: int64
    authorId*: int64
    authorName*: string
    title*: string
    body*: string
    sourceBranch*: string
    targetBranch*: string
    state*: string
    mergeCommitOid*: string
    isLocked*: bool
    commentCount*: int64
    createdAt*: string
    updatedAt*: string

  PrCommentRecord* = object
    id*: int64
    prId*: int64
    authorId*: int64
    authorName*: string
    filePath*: string
    lineNum*: int
    body*: string
    isRedacted*: bool
    createdAt*: string

  PullQuery* = object
    repoId*: int64
    state*: string
    page*: int
    perPage*: int

  PullPage* = object
    items*: seq[PullRequestRecord]
    total*: int64

  Store* {.acyclic.} = ref object of RootObj

proc newStoreError*(kind: StoreErrorKind, msg: string): ref StoreError =
  result = newException(StoreError, msg)
  result.kind = kind

method closeStore*(s: Store) {.base, gcsafe.} =
  discard

# Users
method createUser*(s: Store, username, email, passwordHash, role,
    createdAt: string): UserRecord {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method getUserById*(s: Store, id: int64): Option[UserRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method getUserByUsername*(s: Store, username: string): Option[UserRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method getUserByEmail*(s: Store, email: string): Option[UserRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method countUsers*(s: Store): int64 {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method updateUserRoleStatus*(s: Store, id: int64, role, status,
    banReason: string): UserRecord {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method updateUserPassword*(s: Store, id: int64,
    passwordHash: string) {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

# Sessions
method createSession*(s: Store, sess: SessionRecord) {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method getSession*(s: Store, tokenHash: string): Option[SessionRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method deleteSession*(s: Store, tokenHash: string) {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method deleteSessionsForUser*(s: Store, userId: int64) {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method sweepExpiredSessions*(s: Store, nowIso: string): int64 {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

# API tokens
method createApiToken*(s: Store, tok: ApiTokenRecord): ApiTokenRecord {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method getApiTokenByHash*(s: Store, tokenHash: string): Option[ApiTokenRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method listApiTokens*(s: Store, userId: int64): seq[ApiTokenRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method touchApiToken*(s: Store, id: int64, nowIso: string) {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method deleteApiToken*(s: Store, userId, tokenId: int64): bool {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method deleteApiTokensForUser*(s: Store, userId: int64) {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

# Repositories
method createRepo*(s: Store, ownerId: int64, name, description,
    defaultBranch: string, isPrivate: bool, diskPath,
    nowIso: string): RepoRecord {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method getRepoById*(s: Store, id: int64): Option[RepoRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method getRepoByOwnerName*(s: Store, ownerName,
    repoName: string): Option[RepoRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method listRepos*(s: Store, query: RepoQuery): RepoPage {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method updateRepo*(s: Store, id: int64, description: string, isPrivate: bool,
    defaultBranch, nowIso: string): RepoRecord {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method deleteRepo*(s: Store, id: int64): bool {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

# Collaborators
method upsertCollaborator*(s: Store, repoId, userId: int64,
    permission, nowIso: string) {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method getCollaboratorPermission*(s: Store, repoId,
    userId: int64): Option[string] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method listCollaborators*(s: Store,
    repoId: int64): seq[CollaboratorRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method removeCollaborator*(s: Store, repoId, userId: int64): bool {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

# Audit logs
method appendAuditLog*(s: Store, actorId: Option[int64], action, targetType,
    targetId, detailJson, ipAddr, createdAt: string): AuditLogRecord {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method listAuditLogs*(s: Store, limit,
    offset: int): seq[AuditLogRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

# Issues
method createIssue*(s: Store, repoId, authorId: int64, title, body: string,
    labels: seq[string], nowIso: string): IssueRecord {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method getIssueByNumber*(s: Store, repoId,
    number: int64): Option[IssueRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method getIssueById*(s: Store, id: int64): Option[IssueRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method listIssues*(s: Store, query: IssueQuery): IssuePage {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method updateIssue*(s: Store, repoId, number: int64, title, body: string,
    labels: seq[string], state: string, isLocked: bool,
    nowIso: string): IssueRecord {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method createIssueComment*(s: Store, issueId, authorId: int64, body,
    nowIso: string): IssueCommentRecord {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method listIssueComments*(s: Store,
    issueId: int64): seq[IssueCommentRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

# Pull requests
method createPullRequest*(s: Store, repoId, authorId: int64, title, body,
    sourceBranch, targetBranch, nowIso: string): PullRequestRecord {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method getPullRequestByNumber*(s: Store, repoId,
    number: int64): Option[PullRequestRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method getPullRequestById*(s: Store,
    id: int64): Option[PullRequestRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method listPullRequests*(s: Store, query: PullQuery): PullPage {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method updatePullRequest*(s: Store, repoId, number: int64, title, body, state,
    mergeCommitOid: string, isLocked: bool,
    nowIso: string): PullRequestRecord {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method createPrComment*(s: Store, prId, authorId: int64, filePath: string,
    lineNum: int, body, nowIso: string): PrCommentRecord {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")

method listPrComments*(s: Store,
    prId: int64): seq[PrCommentRecord] {.base, gcsafe.} =
  raise newStoreError(seUnavailable, "not implemented")
