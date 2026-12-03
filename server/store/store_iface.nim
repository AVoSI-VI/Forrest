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
