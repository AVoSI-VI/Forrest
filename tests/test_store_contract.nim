import std/[options, os, strutils, tempfiles, unittest]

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

    test "issues and comments per-repo numbering, filtering, pagination, and updates":
      let ctx = factory()
      defer:
        ctx.store.closeStore()
        ctx.cleanup()
      let s = ctx.store
      let alice = s.createUser("Alice", "a@example.com", "h", "user", "2026-12-03T00:00:00Z")
      let bob = s.createUser("Bob", "b@example.com", "h", "user", "2026-12-03T00:00:00Z")
      let r1 = s.createRepo(alice.id, "alpha", "", "main", false, "/tmp/alpha", "2026-12-03T00:00:00Z")
      let r2 = s.createRepo(alice.id, "beta", "", "main", false, "/tmp/beta", "2026-12-03T00:00:00Z")

      let i1 = s.createIssue(r1.id, alice.id, "Bug in parser", "Crashes on empty input", @["bug", "urgent"], "2026-12-03T01:00:00Z")
      let i2 = s.createIssue(r1.id, bob.id, "Add dark mode", "Theme polish", @["enhancement"], "2026-12-03T01:05:00Z")
      let i3 = s.createIssue(r1.id, alice.id, "Docs typo", "Fix README bug", @["docs", "bug"], "2026-12-03T01:10:00Z")
      let r2i1 = s.createIssue(r2.id, alice.id, "Beta issue", "", @[], "2026-12-03T01:15:00Z")

      check i1.number == 1
      check i2.number == 2
      check i3.number == 3
      check r2i1.number == 1
      check i1.authorName == "Alice"
      check i1.labels == @["bug", "urgent"]
      check i1.state == "open"
      check not i1.isLocked

      check s.getIssueByNumber(r1.id, 2).get().id == i2.id
      check s.getIssueById(i1.id).get().number == 1
      check s.getIssueByNumber(r1.id, 99).isNone

      let upd = s.updateIssue(r1.id, 2, "Add dark mode!", "Updated body", @["ui", "enhancement"], "closed", true, "2026-12-03T02:00:00Z")
      check upd.title == "Add dark mode!"
      check upd.state == "closed"
      check upd.isLocked
      check upd.labels == @["ui", "enhancement"]

      # Filtering by state, label (case-insensitive), q, and pagination
      let openPage = s.listIssues(IssueQuery(repoId: r1.id, state: "open", page: 1, perPage: 10))
      check openPage.total == 2
      check openPage.items[0].number == 3
      check openPage.items[1].number == 1

      let closedPage = s.listIssues(IssueQuery(repoId: r1.id, state: "closed", page: 1, perPage: 10))
      check closedPage.total == 1
      check closedPage.items[0].number == 2

      let bugPage = s.listIssues(IssueQuery(repoId: r1.id, label: "BUG", page: 1, perPage: 1))
      check bugPage.total == 2
      check bugPage.items.len == 1
      check bugPage.items[0].number == 3

      let bugPage2 = s.listIssues(IssueQuery(repoId: r1.id, label: "bug", page: 2, perPage: 1))
      check bugPage2.items.len == 1
      check bugPage2.items[0].number == 1

      let qPage = s.listIssues(IssueQuery(repoId: r1.id, q: "crashes", page: 1, perPage: 10))
      check qPage.total == 1
      check qPage.items[0].number == 1

      # Comments increment commentCount and update updatedAt
      let c1 = s.createIssueComment(i1.id, bob.id, "I can reproduce this", "2026-12-03T03:00:00Z")
      let c2 = s.createIssueComment(i1.id, alice.id, "Fix incoming", "2026-12-03T03:05:00Z")
      check c1.authorName == "Bob"
      check c2.id > c1.id
      let comments = s.listIssueComments(i1.id)
      check comments.len == 2
      check comments[0].body == "I can reproduce this"
      check comments[1].body == "Fix incoming"

      let reloaded = s.getIssueByNumber(r1.id, 1).get()
      check reloaded.commentCount == 2
      check reloaded.updatedAt == "2026-12-03T03:05:00Z"

    test "pull requests and pr comments lifecycle, state filtering, and cascade delete":
      let ctx = factory()
      defer:
        ctx.store.closeStore()
        ctx.cleanup()
      let s = ctx.store
      let alice = s.createUser("Alice", "a@example.com", "h", "user", "2026-12-03T00:00:00Z")
      let bob = s.createUser("Bob", "b@example.com", "h", "user", "2026-12-03T00:00:00Z")
      let r1 = s.createRepo(alice.id, "alpha", "", "main", false, "/tmp/alpha", "2026-12-03T00:00:00Z")
      let r2 = s.createRepo(alice.id, "beta", "", "main", false, "/tmp/beta", "2026-12-03T00:00:00Z")

      let p1 = s.createPullRequest(r1.id, bob.id, "Feature A", "Adds A", "feat/a", "main", "2026-12-03T01:00:00Z")
      let p2 = s.createPullRequest(r1.id, alice.id, "Feature B", "Adds B", "feat/b", "main", "2026-12-03T01:05:00Z")
      let r2p1 = s.createPullRequest(r2.id, alice.id, "Beta PR", "", "dev", "main", "2026-12-03T01:10:00Z")

      check p1.number == 1
      check p2.number == 2
      check r2p1.number == 1
      check p1.state == "open"
      check p1.authorName == "Bob"
      check p1.sourceBranch == "feat/a"
      check p1.targetBranch == "main"

      let merged = s.updatePullRequest(r1.id, 1, p1.title, p1.body, "merged", "a".repeat(64), true, "2026-12-03T02:00:00Z")
      check merged.state == "merged"
      check merged.mergeCommitOid == "a".repeat(64)
      check merged.isLocked

      check s.getPullRequestById(p1.id).get().state == "merged"
      check s.listPullRequests(PullQuery(repoId: r1.id, state: "open", page: 1, perPage: 10)).total == 1
      check s.listPullRequests(PullQuery(repoId: r1.id, state: "merged", page: 1, perPage: 10)).total == 1
      check s.listPullRequests(PullQuery(repoId: r1.id, state: "all", page: 1, perPage: 1)).items[0].number == 2

      let pc1 = s.createPrComment(p2.id, bob.id, "", 0, "Looks good overall", "2026-12-03T03:00:00Z")
      let pc2 = s.createPrComment(p2.id, alice.id, "src/app.nim", 42, "Nit: rename var", "2026-12-03T03:01:00Z")
      check pc1.filePath == ""
      check pc2.filePath == "src/app.nim"
      check pc2.lineNum == 42
      let prComments = s.listPrComments(p2.id)
      check prComments.len == 2
      check s.getPullRequestByNumber(r1.id, 2).get().commentCount == 2

      # Deleting repo cleans up its issues/PRs cleanly
      check s.deleteRepo(r1.id)
      check s.getPullRequestById(p2.id).isNone

    test "admin user/repo queries, moderation, comment redaction, reports, audit, and counts":
      let ctx = factory()
      defer:
        ctx.store.closeStore()
        ctx.cleanup()
      let s = ctx.store
      let admin = s.createUser("Admin", "admin@example.com", "h", "admin", "2026-12-03T00:00:00Z")
      let modU = s.createUser("Mod", "mod@example.com", "h", "moderator", "2026-12-03T00:01:00Z")
      let bob = s.createUser("Bob", "bob@example.com", "h", "user", "2026-12-03T00:02:00Z")
      discard s.updateUserRoleStatus(bob.id, "user", "suspended", "spam")

      check s.listUsers(UserQuery(page: 1, perPage: 10)).total == 3
      check s.listUsers(UserQuery(role: "moderator", page: 1, perPage: 10)).total == 1
      check s.listUsers(UserQuery(status: "suspended", page: 1, perPage: 10)).items[0].id == bob.id
      check s.listUsers(UserQuery(q: "admin@", page: 1, perPage: 10)).items[0].id == admin.id

      let r1 = s.createRepo(admin.id, "core", "Core repo", "main", false, "/tmp/admin/core.Forrest", "2026-12-03T00:03:00Z")
      let r2 = s.createRepo(bob.id, "notes", "Private notes", "main", true, "/tmp/bob/notes.Forrest", "2026-12-03T00:04:00Z")
      s.upsertCollaborator(r1.id, modU.id, "write", "2026-12-03T00:04:30Z")

      let modRepo = s.updateRepoModeration(r1.id, true, true, modU.id, "/tmp/mod/core.Forrest", "2026-12-03T00:05:00Z")
      check modRepo.isArchived
      check modRepo.isQuarantined
      check modRepo.ownerId == modU.id
      check modRepo.ownerName == "Mod"
      check modRepo.diskPath == "/tmp/mod/core.Forrest"
      check s.getCollaboratorPermission(r1.id, modU.id).isNone
      check s.getRepoByOwnerName("mod", "core").get().id == r1.id
      check s.getRepoByOwnerName("admin", "core").isNone

      check s.listReposAdmin(AdminRepoQuery(status: "archived", page: 1, perPage: 10)).total == 1
      check s.listReposAdmin(AdminRepoQuery(status: "quarantined", page: 1, perPage: 10)).total == 1
      check s.listReposAdmin(AdminRepoQuery(status: "private", page: 1, perPage: 10)).items[0].id == r2.id
      check s.listReposAdmin(AdminRepoQuery(status: "active", page: 1, perPage: 10)).items[0].id == r2.id

      # Comment redaction
      let iss = s.createIssue(r1.id, bob.id, "Bad issue", "body", @[], "2026-12-03T00:06:00Z")
      let ic = s.createIssueComment(iss.id, bob.id, "abusive text", "2026-12-03T00:07:00Z")
      check s.getIssueCommentById(ic.id).get().body == "abusive text"
      check s.redactIssueComment(ic.id, "2026-12-03T00:08:00Z")
      check not s.redactIssueComment(999999, "2026-12-03T00:08:00Z")
      let icAfter = s.getIssueCommentById(ic.id).get()
      check icAfter.isRedacted
      check icAfter.body == ""

      let pr = s.createPullRequest(r1.id, bob.id, "PR", "", "feat", "main", "2026-12-03T00:09:00Z")
      let pc = s.createPrComment(pr.id, bob.id, "a.txt", 3, "bad pr comment", "2026-12-03T00:10:00Z")
      check s.getPrCommentById(pc.id).get().body == "bad pr comment"
      check s.redactPrComment(pc.id)
      let pcAfter = s.getPrCommentById(pc.id).get()
      check pcAfter.isRedacted
      check pcAfter.body == ""

      # Moderation reports
      let rep1 = s.createModerationReport(admin.id, "issue_comment", $ic.id, "harassment", "2026-12-03T00:11:00Z")
      let rep2 = s.createModerationReport(bob.id, "repo", $r1.id, "spam repo", "2026-12-03T00:12:00Z")
      check rep1.status == "open"
      check rep1.reporterName == "Admin"
      check s.getModerationReportById(rep1.id).get().targetId == $ic.id
      check s.listModerationReports(ReportQuery(status: "open", page: 1, perPage: 10)).total == 2

      let resolved = s.resolveModerationReport(rep1.id, "resolved", modU.id, "comment redacted", "2026-12-03T00:13:00Z")
      check resolved.status == "resolved"
      check resolved.resolvedBy.get() == modU.id
      check resolved.resolvedByName == "Mod"
      check resolved.resolutionNote == "comment redacted"
      check resolved.resolvedAt == "2026-12-03T00:13:00Z"
      check s.listModerationReports(ReportQuery(status: "open", page: 1, perPage: 10)).total == 1
      check s.listModerationReports(ReportQuery(status: "resolved", page: 1, perPage: 10)).total == 1

      # Audit log filtered pagination & site counts
      discard s.appendAuditLog(some(admin.id), "admin.user.update", "user", $bob.id, "{}", "127.0.0.1", "2026-12-03T00:14:00Z")
      discard s.appendAuditLog(some(modU.id), "admin.comment.redact", "issue_comment", $ic.id, "{}", "127.0.0.1", "2026-12-03T00:15:00Z")
      let audMod = s.queryAuditLogs(AuditQuery(actorName: "mod", page: 1, perPage: 10))
      check audMod.total == 1
      check audMod.items[0].actorName == "Mod"
      check audMod.items[0].action == "admin.comment.redact"
      let audAct = s.queryAuditLogs(AuditQuery(action: "user.update", page: 1, perPage: 10))
      check audAct.total == 1
      check audAct.items[0].actorName == "Admin"

      let counts = s.getSiteCounts()
      check counts.users == 3
      check counts.activeUsers == 2
      check counts.suspendedUsers == 1
      check counts.repos == 2
      check counts.archivedRepos == 1
      check counts.quarantinedRepos == 1
      check counts.issues == 1
      check counts.openIssues == 1
      check counts.pullRequests == 1
      check counts.openPullRequests == 1
      check counts.openReports == 1
      check rep2.id > rep1.id

    test "ui_switches upsert, list, selective delete, and reset all":
      let ctx = factory()
      defer:
        ctx.store.closeStore()
        ctx.cleanup()
      let s = ctx.store
      let admin = s.createUser("Admin", "admin@example.com", "h", "admin", "2026-12-03T00:00:00Z")

      check s.getAllSwitches().len == 0
      s.upsertSwitches(@[
        SwitchRecord(key: "theme.radius_px", valueJson: "4", updatedBy: some(admin.id), updatedAt: "2026-12-03T01:00:00Z"),
        SwitchRecord(key: "branding.site_title", valueJson: "\"Acme\"", updatedBy: some(admin.id), updatedAt: "2026-12-03T01:00:00Z"),
        SwitchRecord(key: "features.issues_enabled", valueJson: "false", updatedBy: none(int64), updatedAt: "2026-12-03T01:00:00Z")
      ])
      let loaded = s.getAllSwitches()
      check loaded.len == 3
      check loaded[0].key == "branding.site_title"
      check loaded[0].valueJson == "\"Acme\""
      check loaded[0].updatedBy.get() == admin.id
      check loaded[1].key == "features.issues_enabled"
      check loaded[1].updatedBy.isNone

      # Upsert overwrites existing key atomically
      s.upsertSwitches(@[
        SwitchRecord(key: "branding.site_title", valueJson: "\"Forrest Pro\"", updatedBy: some(admin.id), updatedAt: "2026-12-03T02:00:00Z")
      ])
      let afterUpd = s.getAllSwitches()
      check afterUpd.len == 3
      check afterUpd[0].valueJson == "\"Forrest Pro\""
      check afterUpd[0].updatedAt == "2026-12-03T02:00:00Z"

      # Delete specific keys
      s.deleteSwitches(@["theme.radius_px"])
      check s.getAllSwitches().len == 2

      # Empty keys deletes all
      s.deleteSwitches(@[])
      check s.getAllSwitches().len == 0

runStoreContract("MemStore", proc(): tuple[store: Store, cleanup: proc()] =
  (Store(newMemStore()), proc() = discard)
)

runStoreContract("SqliteStore (WAL file)", proc(): tuple[store: Store, cleanup: proc()] =
  let dir = createTempDir("forrest-sqlite-", "")
  let dbPath = dir / "forrest.db"
  (Store(newSqliteStore(dbPath)), proc() = removeDir(dir))
)
