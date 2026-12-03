import std/[options, os, tempfiles, unittest]

import ../server/store/[store_iface, mem_store, sqlite_store]

proc runStoreContract(label: string, factory: proc(): tuple[store: Store, cleanup: proc()]) =
  suite "store contract: " & label:
    test "users lifecycle and case-insensitive uniqueness":
      let ctx = factory()
      defer:
        ctx.store.closeStore()
        ctx.cleanup()
      let s = ctx.store
      check s.countUsers() == 0

      let alice = s.createUser("Alice", "Alice@Example.com", "hash1", "admin", "2026-12-02T00:00:00Z")
      check alice.id > 0
      check alice.username == "Alice"
      check alice.role == "admin"
      check alice.status == "active"
      check s.countUsers() == 1

      check s.getUserById(alice.id).get().username == "Alice"
      check s.getUserByUsername("alice").get().id == alice.id
      check s.getUserByEmail("alice@example.com").get().id == alice.id
      check s.getUserByUsername("nobody").isNone

      var dupUser = false
      try:
        discard s.createUser("ALICE", "other@example.com", "hash2", "user", "2026-12-02T00:01:00Z")
      except StoreError as e:
        dupUser = e.kind == seConflict
      check dupUser

      var dupEmail = false
      try:
        discard s.createUser("bob", "alice@EXAMPLE.com", "hash2", "user", "2026-12-02T00:01:00Z")
      except StoreError as e:
        dupEmail = e.kind == seConflict
      check dupEmail

      let updated = s.updateUserRoleStatus(alice.id, "moderator", "suspended", "test")
      check updated.role == "moderator"
      check updated.status == "suspended"
      check updated.banReason == "test"

      s.updateUserPassword(alice.id, "hash_new")
      check s.getUserById(alice.id).get().passwordHash == "hash_new"

    test "sessions create, lookup, delete, and sweep":
      let ctx = factory()
      defer:
        ctx.store.closeStore()
        ctx.cleanup()
      let s = ctx.store
      let u = s.createUser("alice", "a@example.com", "h", "user", "2026-12-02T00:00:00Z")

      s.createSession(SessionRecord(
        tokenHash: "th1", userId: u.id, csrfSecret: "csrf1",
        ipAddr: "127.0.0.1", userAgent: "ua",
        expiresAt: "2026-12-02T01:00:00Z", createdAt: "2026-12-02T00:00:00Z"
      ))
      s.createSession(SessionRecord(
        tokenHash: "th2", userId: u.id, csrfSecret: "csrf2",
        ipAddr: "127.0.0.1", userAgent: "ua",
        expiresAt: "2026-12-05T00:00:00Z", createdAt: "2026-12-02T00:00:00Z"
      ))
      check s.getSession("th1").isSome
      check s.getSession("th1").get().csrfSecret == "csrf1"

      let swept = s.sweepExpiredSessions("2026-12-02T02:00:00Z")
      check swept == 1
      check s.getSession("th1").isNone
      check s.getSession("th2").isSome

      s.deleteSession("th2")
      check s.getSession("th2").isNone

      s.createSession(SessionRecord(
        tokenHash: "th3", userId: u.id, csrfSecret: "csrf3",
        ipAddr: "127.0.0.1", userAgent: "ua",
        expiresAt: "2026-12-05T00:00:00Z", createdAt: "2026-12-02T00:00:00Z"
      ))
      s.deleteSessionsForUser(u.id)
      check s.getSession("th3").isNone

    test "api tokens create, touch, list, and delete":
      let ctx = factory()
      defer:
        ctx.store.closeStore()
        ctx.cleanup()
      let s = ctx.store
      let u = s.createUser("alice", "a@example.com", "h", "user", "2026-12-02T00:00:00Z")
      let u2 = s.createUser("bob", "b@example.com", "h", "user", "2026-12-02T00:00:00Z")

      let t1 = s.createApiToken(ApiTokenRecord(
        userId: u.id, name: "laptop", tokenHash: "pat_h1",
        scopes: "repo:read,repo:write", expiresAt: "", lastUsedAt: "",
        createdAt: "2026-12-02T00:00:00Z"
      ))
      let t2 = s.createApiToken(ApiTokenRecord(
        userId: u.id, name: "ci", tokenHash: "pat_h2",
        scopes: "repo:read", expiresAt: "2027-01-01T00:00:00Z", lastUsedAt: "",
        createdAt: "2026-12-02T00:01:00Z"
      ))
      check t1.id > 0 and t2.id > t1.id
      check s.getApiTokenByHash("pat_h1").get().name == "laptop"

      s.touchApiToken(t1.id, "2026-12-02T05:00:00Z")
      check s.getApiTokenByHash("pat_h1").get().lastUsedAt == "2026-12-02T05:00:00Z"

      let listed = s.listApiTokens(u.id)
      check listed.len == 2
      check listed[0].id == t2.id

      check not s.deleteApiToken(u2.id, t1.id)
      check s.deleteApiToken(u.id, t1.id)
      check s.getApiTokenByHash("pat_h1").isNone

      s.deleteApiTokensForUser(u.id)
      check s.listApiTokens(u.id).len == 0

    test "repositories, visibility filtering, and collaborators":
      let ctx = factory()
      defer:
        ctx.store.closeStore()
        ctx.cleanup()
      let s = ctx.store
      let alice = s.createUser("Alice", "a@example.com", "h", "user", "2026-12-02T00:00:00Z")
      let bob = s.createUser("Bob", "b@example.com", "h", "user", "2026-12-02T00:00:00Z")
      let carol = s.createUser("Carol", "c@example.com", "h", "user", "2026-12-02T00:00:00Z")

      let rPub = s.createRepo(alice.id, "Forrest-Demo", "public tree", "main", false,
        "/tmp/alice/forrest-demo.Forrest", "2026-12-02T00:00:00Z")
      let rPriv = s.createRepo(alice.id, "Secret-Box", "private vault", "main", true,
        "/tmp/alice/secret-box.Forrest", "2026-12-02T00:01:00Z")
      check rPub.ownerName == "Alice"
      check s.getRepoByOwnerName("alice", "forrest-demo").get().id == rPub.id
      check s.getRepoById(rPriv.id).get().isPrivate

      var dupRepo = false
      try:
        discard s.createRepo(alice.id, "forrest-demo", "", "main", false, "/tmp/x", "2026-12-02T00:02:00Z")
      except StoreError as e:
        dupRepo = e.kind == seConflict
      check dupRepo

      # Anonymous sees only public
      let anonPage = s.listRepos(RepoQuery(page: 1, perPage: 10))
      check anonPage.total == 1
      check anonPage.items.len == 1
      check anonPage.items[0].id == rPub.id

      # Owner sees both
      let ownerPage = s.listRepos(RepoQuery(viewerUserId: some(alice.id), page: 1, perPage: 10))
      check ownerPage.total == 2

      # Non-collaborator sees only public
      check s.listRepos(RepoQuery(viewerUserId: some(bob.id), page: 1, perPage: 10)).total == 1

      # Add bob as collaborator on private repo
      s.upsertCollaborator(rPriv.id, bob.id, "write", "2026-12-02T00:05:00Z")
      check s.getCollaboratorPermission(rPriv.id, bob.id).get() == "write"
      check s.getCollaboratorPermission(rPriv.id, carol.id).isNone
      check s.listRepos(RepoQuery(viewerUserId: some(bob.id), page: 1, perPage: 10)).total == 2

      # Upsert updates permission
      s.upsertCollaborator(rPriv.id, bob.id, "read", "2026-12-02T00:06:00Z")
      check s.getCollaboratorPermission(rPriv.id, bob.id).get() == "read"
      check s.listCollaborators(rPriv.id).len == 1

      # Admin sees all private repos
      check s.listRepos(RepoQuery(viewerIsAdmin: true, page: 1, perPage: 10)).total == 2

      # Search query
      let qPage = s.listRepos(RepoQuery(q: "vault", viewerUserId: some(alice.id), page: 1, perPage: 10))
      check qPage.total == 1
      check qPage.items[0].id == rPriv.id

      # Update repo
      let upd = s.updateRepo(rPub.id, "updated desc", true, "trunk", "2026-12-02T00:10:00Z")
      check upd.description == "updated desc"
      check upd.isPrivate
      check upd.defaultBranch == "trunk"

      # Remove collaborator & delete repo
      check s.removeCollaborator(rPriv.id, bob.id)
      check not s.removeCollaborator(rPriv.id, bob.id)
      check s.deleteRepo(rPriv.id)
      check s.getRepoById(rPriv.id).isNone

    test "audit logs append and list newest-first":
      let ctx = factory()
      defer:
        ctx.store.closeStore()
        ctx.cleanup()
      let s = ctx.store
      let a1 = s.appendAuditLog(none(int64), "user.register", "user", "1", "{}", "127.0.0.1", "2026-12-02T00:00:00Z")
      let a2 = s.appendAuditLog(some(1'i64), "repo.create", "repo", "2", """{"name":"x"}""", "127.0.0.1", "2026-12-02T00:01:00Z")
      check a2.id > a1.id
      let rows = s.listAuditLogs(10, 0)
      check rows.len == 2
      check rows[0].id == a2.id
      check rows[0].actorId.get() == 1'i64
      check rows[1].actorId.isNone

runStoreContract("MemStore", proc(): tuple[store: Store, cleanup: proc()] =
  (Store(newMemStore()), proc() = discard)
)

runStoreContract("SqliteStore (WAL file)", proc(): tuple[store: Store, cleanup: proc()] =
  let dir = createTempDir("forrest-sqlite-", "")
  let dbPath = dir / "forrest.db"
  (Store(newSqliteStore(dbPath)), proc() = removeDir(dir))
)
