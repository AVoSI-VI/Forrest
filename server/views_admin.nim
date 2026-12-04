import std/[options, strutils, uri]

import auth, middleware, views_layout
import store/store_iface

type
  AdminRepoViewItem* = object
    repo*: RepoRecord
    diskBytes*: int64

  AdminReportViewItem* = object
    report*: ModerationReportRecord
    targetSummary*: string
    targetUrl*: string

proc formatBytes*(bytes: int64): string {.gcsafe.} =
  if bytes < 1024:
    return $bytes & " B"
  if bytes < 1024 * 1024:
    return formatFloat(bytes.float / 1024.0, ffDecimal, 1) & " KiB"
  if bytes < 1024'i64 * 1024 * 1024:
    return formatFloat(bytes.float / (1024.0 * 1024.0), ffDecimal, 2) & " MiB"
  formatFloat(bytes.float / (1024.0 * 1024.0 * 1024.0), ffDecimal, 2) & " GiB"

proc adminQueryStr(pairs: openArray[(string, string)]): string {.gcsafe.} =
  var parts: seq[string] = @[]
  for (k, v) in pairs:
    if v.len > 0:
      parts.add(encodeUrl(k, usePlus = false) & "=" & encodeUrl(v, usePlus = false))
  if parts.len > 0: "?" & parts.join("&") else: ""

proc adminPageHref(baseUrl: string, p: int,
    extra: openArray[(string, string)]): string {.gcsafe.} =
  var allPairs: seq[(string, string)] = @[]
  for item in extra:
    allPairs.add(item)
  allPairs.add(("page", $p))
  escapeHtml(baseUrl & adminQueryStr(allPairs))

proc renderAdminPagination(baseUrl: string, page, perPage: int, total: int64,
    extra: openArray[(string, string)]): string {.gcsafe.} =
  let totalPages = int((total + perPage - 1) div perPage)
  if totalPages <= 1:
    return ""
  result = "<nav class=\"pagination\">"
  if page > 1:
    result.add("<a class=\"btn btn-sm\" href=\"" & adminPageHref(baseUrl, page - 1, extra) & "\">Previous</a>")
  result.add("<span class=\"muted\">Page " & $page & " of " & $totalPages & "</span>")
  if page < totalPages:
    result.add("<a class=\"btn btn-sm\" href=\"" & adminPageHref(baseUrl, page + 1, extra) & "\">Next</a>")
  result.add("</nav>")

proc renderAdminShell*(ctx: AuthContext, activeTab, pageTitle, bodyHtml: string,
    flashMsg: string = "", flashErr: string = "",
    extraScripts: seq[string] = @["/assets/js/admin.js"],
    extraStyles: seq[string] = @["/assets/css/admin.css"]): string {.gcsafe.} =
  let isAdmin = isSiteAdmin(ctx.user)
  var nav = "<section class=\"page-head\"><div><h1>Admin &amp; Moderation</h1>" &
    "<p class=\"muted\">Site operations, user &amp; repository moderation, abuse reports, switches, and audit logs.</p></div></section>"
  nav.add("<nav class=\"admin-tabs\" aria-label=\"Admin sections\">")
  nav.add("<a href=\"/admin\" class=\"admin-tab" & (if activeTab == "overview": " active" else: "") & "\">Overview</a>")
  nav.add("<a href=\"/admin/users\" class=\"admin-tab" & (if activeTab == "users": " active" else: "") & "\">Users</a>")
  nav.add("<a href=\"/admin/repos\" class=\"admin-tab" & (if activeTab == "repos": " active" else: "") & "\">Repositories</a>")
  nav.add("<a href=\"/admin/reports\" class=\"admin-tab" & (if activeTab == "reports": " active" else: "") & "\">Moderation Queue</a>")
  if isAdmin:
    nav.add("<a href=\"/admin/audit\" class=\"admin-tab" & (if activeTab == "audit": " active" else: "") & "\">Audit Log</a>")
    nav.add("<a href=\"/admin/switches\" class=\"admin-tab" & (if activeTab == "switches": " active" else: "") & "\">Switches</a>")
  nav.add("</nav>")
  nav.add("<div id=\"admin-live-status\" class=\"alert hidden\" role=\"status\"></div>")

  renderLayout(pageTitle & " - Admin", ctx, nav & bodyHtml,
    activeNav = "admin", flashMsg = flashMsg, flashErr = flashErr,
    extraScripts = extraScripts, extraStyles = extraStyles)

proc statusBadge(status: string): string {.gcsafe.} =
  case status.toLowerAscii
  of "active": "<span class=\"badge badge-public\">active</span>"
  of "suspended": "<span class=\"badge badge-suspended\">suspended</span>"
  of "banned": "<span class=\"badge badge-banned\">banned</span>"
  else: "<span class=\"badge\">" & escapeHtml(status) & "</span>"

proc reportStatusBadge(status: string): string {.gcsafe.} =
  case status.toLowerAscii
  of "open": "<span class=\"badge badge-open-report\">open</span>"
  of "resolved": "<span class=\"badge badge-resolved\">resolved</span>"
  else: "<span class=\"badge\">" & escapeHtml(status) & "</span>"

proc renderAdminOverviewPage*(ctx: AuthContext, counts: SiteCounts,
    diskBytes: int64, recentReports: seq[AdminReportViewItem]): string {.gcsafe.} =
  var h = "<section class=\"stats-grid\">"
  h.add("<div class=\"card stat-card\"><div class=\"stat-label\">Users</div>" &
    "<div class=\"stat-value\">" & $counts.users & "</div>" &
    "<div class=\"stat-sub\">" & $counts.activeUsers & " active &middot; " &
    $counts.suspendedUsers & " suspended &middot; " & $counts.bannedUsers & " banned</div></div>")
  h.add("<div class=\"card stat-card\"><div class=\"stat-label\">Repositories</div>" &
    "<div class=\"stat-value\">" & $counts.repos & "</div>" &
    "<div class=\"stat-sub\">" & $counts.privateRepos & " private &middot; " &
    $counts.archivedRepos & " archived &middot; " & $counts.quarantinedRepos & " quarantined</div></div>")
  h.add("<div class=\"card stat-card\"><div class=\"stat-label\">Repository Storage</div>" &
    "<div class=\"stat-value\">" & escapeHtml(formatBytes(diskBytes)) & "</div>" &
    "<div class=\"stat-sub\">" & $diskBytes & " bytes on disk</div></div>")
  h.add("<div class=\"card stat-card\"><div class=\"stat-label\">Open Reports</div>" &
    "<div class=\"stat-value\">" & $counts.openReports & "</div>" &
    "<div class=\"stat-sub\"><a href=\"/admin/reports?status=open\">Review moderation queue</a></div></div>")
  h.add("<div class=\"card stat-card\"><div class=\"stat-label\">Issues</div>" &
    "<div class=\"stat-value\">" & $counts.issues & "</div>" &
    "<div class=\"stat-sub\">" & $counts.openIssues & " open</div></div>")
  h.add("<div class=\"card stat-card\"><div class=\"stat-label\">Pull Requests</div>" &
    "<div class=\"stat-value\">" & $counts.pullRequests & "</div>" &
    "<div class=\"stat-sub\">" & $counts.openPullRequests & " open</div></div>")
  h.add("</section>")

  h.add("<section class=\"card\"><h2>Open Moderation Queue Snapshot</h2>")
  if recentReports.len == 0:
    h.add("<p class=\"muted\">No open moderation reports.</p>")
  else:
    h.add("<div class=\"table-scroll\"><table class=\"data-table\"><thead><tr>" &
      "<th>ID</th><th>Target</th><th>Reporter</th><th>Reason</th><th>Created</th><th></th></tr></thead><tbody>")
    for item in recentReports:
      let rep = item.report
      h.add("<tr><td>#" & $rep.id & "</td><td><code>" & escapeHtml(rep.targetType) & ":" &
        escapeHtml(rep.targetId) & "</code> " & escapeHtml(item.targetSummary) &
        "</td><td>" & escapeHtml(rep.reporterName) & "</td><td>" &
        escapeHtml(rep.reason) & "</td><td>" & escapeHtml(rep.createdAt) &
        "</td><td><a href=\"/admin/reports?status=open\" class=\"btn btn-sm\">Triage</a></td></tr>")
    h.add("</tbody></table></div>")
  h.add("</section>")
  renderAdminShell(ctx, "overview", "Overview", h)

proc renderAdminUsersPage*(ctx: AuthContext, pageRes: UserPage, q, roleFilter,
    statusFilter: string, page, perPage: int): string {.gcsafe.} =
  let isAdmin = isSiteAdmin(ctx.user)
  let currentId = if ctx.user.isSome: ctx.user.get().id else: 0'i64
  var h = "<div id=\"temp-pw-reveal\" class=\"card temp-pw-box hidden\">" &
    "<strong>Temporary password generated (shown once &mdash; all user sessions revoked):</strong>" &
    "<div class=\"copy-row\"><code id=\"temp-pw-value\"></code>" &
    "<button type=\"button\" class=\"btn btn-sm\" data-copy-target=\"temp-pw-value\">Copy</button></div></div>"

  h.add("<form method=\"get\" action=\"/admin/users\" class=\"admin-filters\">" &
    "<input type=\"search\" name=\"q\" value=\"" & escapeHtml(q) & "\" placeholder=\"Search username or email...\">" &
    "<select name=\"role\" aria-label=\"Role filter\">")
  for r in ["", "user", "moderator", "admin"]:
    let lbl = if r.len == 0: "All roles" else: r
    let sel = if roleFilter == r: " selected" else: ""
    h.add("<option value=\"" & r & "\"" & sel & ">" & lbl & "</option>")
  h.add("</select><select name=\"status\" aria-label=\"Status filter\">")
  for st in ["", "active", "suspended", "banned"]:
    let lbl = if st.len == 0: "All statuses" else: st
    let sel = if statusFilter == st: " selected" else: ""
    h.add("<option value=\"" & st & "\"" & sel & ">" & lbl & "</option>")
  h.add("</select><button type=\"submit\" class=\"btn btn-sm\">Filter</button></form>")

  h.add("<section class=\"card\"><div class=\"table-scroll\"><table class=\"data-table\">" &
    "<thead><tr><th>ID</th><th>User</th><th>Email</th><th>Role</th><th>Status</th><th>Created</th>" &
    (if isAdmin: "<th>Actions</th>" else: "") & "</tr></thead><tbody>")
  if pageRes.items.len == 0:
    h.add("<tr><td colspan=\"7\" class=\"muted\">No users match this filter.</td></tr>")
  else:
    for u in pageRes.items:
      let reasonHtml =
        if u.banReason.len > 0: "<div class=\"muted\">Reason: " & escapeHtml(u.banReason) & "</div>"
        else: ""
      h.add("<tr data-user-row=\"" & $u.id & "\"><td>" & $u.id & "</td><td><strong>" &
        escapeHtml(u.username) & "</strong></td><td>" & escapeHtml(u.email) & "</td><td>")
      if isAdmin and u.id != currentId:
        h.add("<select class=\"admin-role-select\" data-user-role=\"" & $u.id & "\" aria-label=\"Role for " & escapeHtml(u.username) & "\">")
        for r in ["user", "moderator", "admin"]:
          let sel = if u.role == r: " selected" else: ""
          h.add("<option value=\"" & r & "\"" & sel & ">" & r & "</option>")
        h.add("</select>")
      else:
        h.add("<span class=\"badge badge-role\">" & escapeHtml(u.role) & "</span>")
      h.add("</td><td>" & statusBadge(u.status) & reasonHtml & "</td><td>" &
        escapeHtml(u.createdAt) & "</td>")
      if isAdmin:
        h.add("<td><div class=\"admin-actions\">")
        if u.id != currentId:
          if u.status == "active":
            h.add("<button type=\"button\" class=\"btn btn-sm\" data-open-status-modal=\"" & $u.id &
              "\" data-username=\"" & escapeHtml(u.username) & "\" data-next-status=\"suspended\">Suspend</button>")
            h.add("<button type=\"button\" class=\"btn btn-danger btn-sm\" data-open-status-modal=\"" & $u.id &
              "\" data-username=\"" & escapeHtml(u.username) & "\" data-next-status=\"banned\">Ban</button>")
          else:
            h.add("<button type=\"button\" class=\"btn btn-sm\" data-activate-user=\"" & $u.id & "\">Reactivate</button>")
          h.add("<button type=\"button\" class=\"btn btn-sm\" data-revoke-sessions=\"" & $u.id & "\">Revoke sessions</button>")
          h.add("<button type=\"button\" class=\"btn btn-sm\" data-reset-password=\"" & $u.id &
            "\" data-username=\"" & escapeHtml(u.username) & "\">Reset password</button>")
        else:
          h.add("<span class=\"muted\">Current admin</span>")
        h.add("</div></td>")
      h.add("</tr>")
  h.add("</tbody></table></div></section>")

  h.add(renderAdminPagination("/admin/users", page, perPage, pageRes.total,
    [("q", q), ("role", roleFilter), ("status", statusFilter)]))

  if isAdmin:
    h.add("""
<div id="user-status-modal" class="admin-modal-backdrop hidden" role="dialog" aria-modal="true" aria-labelledby="status-modal-title">
  <div class="card admin-modal">
    <h2 id="status-modal-title">Update user status</h2>
    <form id="user-status-form" class="stack-form">
      <input type="hidden" id="status-modal-user-id" value="">
      <input type="hidden" id="status-modal-status" value="">
      <p id="status-modal-summary" class="muted"></p>
      <label>Moderation reason
        <textarea id="status-modal-reason" rows="3" maxlength="500" placeholder="Reason recorded in user profile and audit log"></textarea>
      </label>
      <div class="form-actions">
        <button type="submit" class="btn btn-danger">Confirm</button>
        <button type="button" class="btn" id="status-modal-cancel">Cancel</button>
      </div>
    </form>
  </div>
</div>""")

  renderAdminShell(ctx, "users", "Users", h)

proc renderAdminReposPage*(ctx: AuthContext, items: seq[AdminRepoViewItem], total: int64,
    q, statusFilter: string, page, perPage: int): string {.gcsafe.} =
  let isAdmin = isSiteAdmin(ctx.user)
  var h = "<form method=\"get\" action=\"/admin/repos\" class=\"admin-filters\">" &
    "<input type=\"search\" name=\"q\" value=\"" & escapeHtml(q) & "\" placeholder=\"Search repository or owner...\">" &
    "<select name=\"status\" aria-label=\"Repository status filter\">"
  for st in ["", "active", "archived", "quarantined", "private", "public"]:
    let lbl = if st.len == 0: "All repositories" else: st
    let sel = if statusFilter == st: " selected" else: ""
    h.add("<option value=\"" & st & "\"" & sel & ">" & lbl & "</option>")
  h.add("</select><button type=\"submit\" class=\"btn btn-sm\">Filter</button></form>")

  h.add("<section class=\"card\"><div class=\"table-scroll\"><table class=\"data-table\">" &
    "<thead><tr><th>ID</th><th>Repository</th><th>Visibility / Flags</th><th>Size</th><th>Updated</th>" &
    (if isAdmin: "<th>Moderation</th>" else: "") & "</tr></thead><tbody>")
  if items.len == 0:
    h.add("<tr><td colspan=\"6\" class=\"muted\">No repositories match this filter.</td></tr>")
  else:
    for item in items:
      let r = item.repo
      let href = "/" & escapeHtml(r.ownerName) & "/" & escapeHtml(r.name)
      var badges = if r.isPrivate: "<span class=\"badge badge-private\">private</span>"
                   else: "<span class=\"badge badge-public\">public</span>"
      if r.isArchived:
        badges.add(" <span class=\"badge badge-archived\">archived</span>")
      if r.isQuarantined:
        badges.add(" <span class=\"badge badge-quarantined\">quarantined</span>")
      h.add("<tr data-repo-row=\"" & $r.id & "\"><td>" & $r.id & "</td><td><a href=\"" & href &
        "\">" & escapeHtml(r.ownerName) & " / <strong>" & escapeHtml(r.name) & "</strong></a></td><td>" &
        badges & "</td><td>" & escapeHtml(formatBytes(item.diskBytes)) & "</td><td>" &
        escapeHtml(r.updatedAt) & "</td>")
      if isAdmin:
        let archVal = if r.isArchived: "false" else: "true"
        let archLbl = if r.isArchived: "Unarchive" else: "Archive"
        let quarVal = if r.isQuarantined: "false" else: "true"
        let quarLbl = if r.isQuarantined: "Unquarantine" else: "Quarantine"
        h.add("<td><div class=\"admin-actions\">" &
          "<button type=\"button\" class=\"btn btn-sm\" data-repo-flag=\"" & $r.id &
          "\" data-field=\"is_archived\" data-value=\"" & archVal & "\">" & archLbl & "</button>" &
          "<button type=\"button\" class=\"btn btn-sm\" data-repo-flag=\"" & $r.id &
          "\" data-field=\"is_quarantined\" data-value=\"" & quarVal & "\">" & quarLbl & "</button>" &
          "<button type=\"button\" class=\"btn btn-sm\" data-repo-transfer=\"" & $r.id &
          "\" data-repo-label=\"" & escapeHtml(r.ownerName & "/" & r.name) & "\">Transfer</button>" &
          "<button type=\"button\" class=\"btn btn-danger btn-sm\" data-repo-delete=\"" & $r.id &
          "\" data-repo-label=\"" & escapeHtml(r.ownerName & "/" & r.name) & "\">Delete</button>" &
          "</div></td>")
      h.add("</tr>")
  h.add("</tbody></table></div></section>")
  h.add(renderAdminPagination("/admin/repos", page, perPage, total,
    [("q", q), ("status", statusFilter)]))
  renderAdminShell(ctx, "repos", "Repositories", h)

proc renderAdminReportsPage*(ctx: AuthContext, items: seq[AdminReportViewItem], total: int64,
    statusFilter: string, page, perPage: int): string {.gcsafe.} =
  let isAdmin = isSiteAdmin(ctx.user)
  let activeSt = if statusFilter.len > 0: statusFilter else: "open"
  var h = "<div class=\"collab-toolbar\"><div class=\"segmented\" role=\"group\" aria-label=\"Report status\">"
  for st in ["open", "resolved", "dismissed", "all"]:
    let cls = if activeSt == st: "btn btn-sm btn-primary" else: "btn btn-sm"
    h.add("<a href=\"/admin/reports?status=" & st & "\" class=\"" & cls & "\">" &
      capitalizeAscii(st) & "</a>")
  h.add("</div><span class=\"muted\">" & $total & " report(s)</span></div>")

  if items.len == 0:
    h.add("<section class=\"card empty-state\"><p class=\"muted\">No moderation reports in this queue.</p></section>")
  else:
    for item in items:
      let rep = item.report
      let targetLink =
        if item.targetUrl.len > 0:
          " <a href=\"" & escapeHtml(item.targetUrl) & "\">" & escapeHtml(item.targetSummary) & "</a>"
        elif item.targetSummary.len > 0:
          " <span>" & escapeHtml(item.targetSummary) & "</span>"
        else: ""
      h.add("<article class=\"card\" data-report-card=\"" & $rep.id & "\">" &
        "<div class=\"report-card-head\"><div>" & reportStatusBadge(rep.status) &
        " <strong>Report #" & $rep.id & "</strong> &middot; <code>" &
        escapeHtml(rep.targetType) & ":" & escapeHtml(rep.targetId) & "</code>" & targetLink &
        "</div><div class=\"muted\">Reported by <strong>" & escapeHtml(rep.reporterName) &
        "</strong> on " & escapeHtml(rep.createdAt) & "</div></div>" &
        "<div class=\"report-reason\">" & escapeHtml(rep.reason) & "</div>")
      if rep.status != "open":
        h.add("<p class=\"muted\">Resolved by <strong>" & escapeHtml(rep.resolvedByName) &
          "</strong> on " & escapeHtml(rep.resolvedAt) &
          (if rep.resolutionNote.len > 0: " &mdash; " & escapeHtml(rep.resolutionNote) else: "") & "</p>")
      else:
        h.add("<div class=\"report-resolve-row\">" &
          "<input type=\"text\" data-report-note=\"" & $rep.id & "\" maxlength=\"2000\" placeholder=\"Resolution note (optional)...\">")
        if rep.targetType in ["issue_comment", "pr_comment"]:
          h.add("<button type=\"button\" class=\"btn btn-sm\" data-report-action=\"" & $rep.id &
            "\" data-status=\"resolved\" data-action=\"redact_comment\">Redact comment</button>")
          h.add("<button type=\"button\" class=\"btn btn-sm\" data-report-action=\"" & $rep.id &
            "\" data-status=\"resolved\" data-action=\"redact_and_lock\">Redact &amp; lock</button>")
        if rep.targetType in ["issue", "pull_request", "issue_comment", "pr_comment"]:
          h.add("<button type=\"button\" class=\"btn btn-sm\" data-report-action=\"" & $rep.id &
            "\" data-status=\"resolved\" data-action=\"lock_thread\">Lock thread</button>")
        if isAdmin:
          h.add("<button type=\"button\" class=\"btn btn-danger btn-sm\" data-report-action=\"" & $rep.id &
            "\" data-status=\"resolved\" data-action=\"suspend_user\">Suspend user &amp; resolve</button>")
        h.add("<button type=\"button\" class=\"btn btn-primary btn-sm\" data-report-action=\"" & $rep.id &
          "\" data-status=\"resolved\" data-action=\"none\">Resolve</button>" &
          "<button type=\"button\" class=\"btn btn-sm\" data-report-action=\"" & $rep.id &
          "\" data-status=\"dismissed\" data-action=\"none\">Dismiss</button></div>")
      h.add("</article>")

  h.add(renderAdminPagination("/admin/reports", page, perPage, total, [("status", activeSt)]))
  renderAdminShell(ctx, "reports", "Moderation Queue", h)

proc renderAdminAuditPage*(ctx: AuthContext, pageRes: AuditLogPage, actorFilter,
    actionFilter: string, page, perPage: int): string {.gcsafe.} =
  var h = "<form method=\"get\" action=\"/admin/audit\" class=\"admin-filters\">" &
    "<input type=\"search\" name=\"actor\" value=\"" & escapeHtml(actorFilter) & "\" placeholder=\"Filter by actor username...\">" &
    "<input type=\"search\" name=\"action\" value=\"" & escapeHtml(actionFilter) & "\" placeholder=\"Filter by action (e.g. admin.user)...\">" &
    "<button type=\"submit\" class=\"btn btn-sm\">Filter</button></form>"

  h.add("<section class=\"card\"><div class=\"table-scroll\"><table class=\"data-table\">" &
    "<thead><tr><th>ID</th><th>Time</th><th>Actor</th><th>Action</th><th>Target</th><th>IP</th><th>Details</th></tr></thead><tbody>")
  if pageRes.items.len == 0:
    h.add("<tr><td colspan=\"7\" class=\"muted\">No audit entries match this filter.</td></tr>")
  else:
    for a in pageRes.items:
      let actorTxt = if a.actorName.len > 0: escapeHtml(a.actorName)
                     elif a.actorId.isSome: "#" & $a.actorId.get()
                     else: "system"
      h.add("<tr><td>" & $a.id & "</td><td>" & escapeHtml(a.createdAt) & "</td><td>" &
        actorTxt & "</td><td><code>" & escapeHtml(a.action) & "</code></td><td><code>" &
        escapeHtml(a.targetType) & ":" & escapeHtml(a.targetId) & "</code></td><td>" &
        escapeHtml(a.ipAddr) & "</td><td class=\"audit-detail\">" &
        escapeHtml(a.detailJson) & "</td></tr>")
  h.add("</tbody></table></div></section>")
  h.add(renderAdminPagination("/admin/audit", page, perPage, pageRes.total,
    [("actor", actorFilter), ("action", actionFilter)]))
  renderAdminShell(ctx, "audit", "Audit Log", h)
