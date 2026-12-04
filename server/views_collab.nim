import std/strutils

import middleware, vcs_service, views_diff, views_layout, views_repo
import store/store_iface

proc stateBadge*(state: string, isLocked: bool = false): string {.gcsafe.} =
  let st = state.toLowerAscii
  result =
    case st
    of "open": "<span class=\"badge badge-open\">Open</span>"
    of "merged": "<span class=\"badge badge-merged\">Merged</span>"
    else: "<span class=\"badge badge-closed\">Closed</span>"
  if isLocked:
    result.add(" <span class=\"badge badge-locked\">Locked</span>")

proc renderLabelBadges*(labels: seq[string], baseIssuesUrl: string = ""): string {.gcsafe.} =
  for lb in labels:
    let esc = escapeHtml(lb)
    if baseIssuesUrl.len > 0:
      let href = escapeHtml(baseIssuesUrl & buildQuery([("label", lb)]))
      result.add(" <a href=\"" & href & "\" class=\"badge badge-label\">" & esc & "</a>")
    else:
      result.add(" <span class=\"badge badge-label\">" & esc & "</span>")

proc collabPageHref(baseUrl: string, p: int,
    extra: openArray[(string, string)]): string {.gcsafe.} =
  var pairs: seq[(string, string)] = @[]
  for (k, v) in extra:
    if v.len > 0:
      pairs.add((k, v))
  pairs.add(("page", $p))
  escapeHtml(baseUrl & buildQuery(pairs))

proc renderCollabPagination*(baseUrl: string, page, perPage: int, total: int64,
    extra: openArray[(string, string)]): string {.gcsafe.} =
  let totalPages = int((total + perPage - 1) div perPage)
  if totalPages <= 1:
    return ""
  result = "<nav class=\"pagination\">"
  if page > 1:
    result.add("<a class=\"btn btn-sm\" href=\"" & collabPageHref(baseUrl, page - 1, extra) & "\">Previous</a>")
  result.add("<span class=\"muted\">Page " & $page & " of " & $totalPages & "</span>")
  if page < totalPages:
    result.add("<a class=\"btn btn-sm\" href=\"" & collabPageHref(baseUrl, page + 1, extra) & "\">Next</a>")
  result.add("</nav>")

proc renderIssuesListPage*(ctx: AuthContext, repo: RepoRecord, refs: RepoRefs,
    pageRes: IssuePage, stateFilter, labelFilter, qFilter: string,
    page, perPage: int, cloneUrl: string, canManage: bool): string {.gcsafe.} =
  let base = repoBasePath(repo)
  let issuesUrl = base & "/issues"
  let activeState = if stateFilter.len > 0: stateFilter else: "open"
  var h = renderRepoHeader(repo, refs, repo.defaultBranch, "issues", cloneUrl, canManage, activeSwitches(ctx))

  h.add("<div class=\"collab-toolbar\"><div class=\"segmented\" role=\"group\" aria-label=\"Issue state\">")
  for st in ["open", "closed", "all"]:
    let labelTxt = capitalizeAscii(st)
    let href = escapeHtml(issuesUrl & buildQuery([("state", st), ("label", labelFilter), ("q", qFilter)]))
    let cls = if activeState == st: "btn btn-sm btn-primary" else: "btn btn-sm"
    h.add("<a href=\"" & href & "\" class=\"" & cls & "\">" & labelTxt & "</a>")
  h.add("</div>")

  h.add("<form method=\"get\" action=\"" & escapeHtml(issuesUrl) & "\" class=\"collab-filter-form\">" &
    "<input type=\"hidden\" name=\"state\" value=\"" & escapeHtml(activeState) & "\">" &
    "<input type=\"search\" name=\"q\" value=\"" & escapeHtml(qFilter) & "\" placeholder=\"Search issues...\">" &
    "<input type=\"text\" name=\"label\" value=\"" & escapeHtml(labelFilter) & "\" placeholder=\"Label\">" &
    "<button type=\"submit\" class=\"btn btn-sm\">Filter</button></form>")

  if ctx.authenticated and not repo.isArchived:
    h.add("<a href=\"" & escapeHtml(issuesUrl & "/new") & "\" class=\"btn btn-primary btn-sm\">New issue</a>")
  h.add("</div>")

  if pageRes.items.len == 0:
    h.add("<section class=\"card empty-state\"><p class=\"muted\">No issues match this filter.</p></section>")
  else:
    h.add("<section class=\"card collab-list-card\"><ul class=\"collab-list\">")
    for iss in pageRes.items:
      let href = escapeHtml(issuesUrl & "/" & $iss.number)
      h.add("<li class=\"collab-row\"><div class=\"collab-main\">" &
        "<div class=\"collab-title-line\">" & stateBadge(iss.state, iss.isLocked) &
        " <a href=\"" & href & "\" class=\"collab-title\">" & escapeHtml(iss.title) & "</a>" &
        renderLabelBadges(iss.labels, issuesUrl) & "</div>" &
        "<div class=\"collab-meta\"><span>#" & $iss.number & "</span>" &
        "<span>opened by <strong>" & escapeHtml(iss.authorName) & "</strong></span>" &
        "<span>" & escapeHtml(iss.createdAt) & "</span></div></div>" &
        "<div class=\"collab-counts\"><span class=\"muted\">" & $iss.commentCount &
        (if iss.commentCount == 1: " comment" else: " comments") & "</span></div></li>")
    h.add("</ul></section>")

  h.add(renderCollabPagination(issuesUrl, page, perPage, pageRes.total,
    [("state", activeState), ("label", labelFilter), ("q", qFilter)]))

  renderLayout("Issues - " & repo.ownerName & "/" & repo.name, ctx, h,
    extraScripts = @["/assets/js/collab.js"])

proc renderNewIssuePage*(ctx: AuthContext, repo: RepoRecord, refs: RepoRefs,
    title, body, labelsCsv, cloneUrl: string, canManage: bool,
    errorMsg: string = ""): string {.gcsafe.} =
  let base = repoBasePath(repo)
  let issuesUrl = base & "/issues"
  let csrf = escapeHtml(ctx.csrfToken)
  var h = renderRepoHeader(repo, refs, repo.defaultBranch, "issues", cloneUrl, canManage, activeSwitches(ctx))
  h.add("<section class=\"card\"><h2>New issue</h2>" &
    "<form method=\"post\" action=\"" & escapeHtml(issuesUrl & "/new") & "\" class=\"stack-form\">" &
    "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
    "<label>Title<input type=\"text\" name=\"title\" required maxlength=\"200\" value=\"" &
    escapeHtml(title) & "\" placeholder=\"Short summary of the issue\"></label>" &
    "<label>Labels (comma-separated)<input type=\"text\" id=\"issue-labels-input\" name=\"labels\" value=\"" &
    escapeHtml(labelsCsv) & "\" placeholder=\"e.g. bug, enhancement\"></label>" &
    "<div class=\"label-suggestions\">Quick labels: " &
    "<button type=\"button\" class=\"btn btn-sm\" data-add-label=\"bug\">bug</button> " &
    "<button type=\"button\" class=\"btn btn-sm\" data-add-label=\"enhancement\">enhancement</button> " &
    "<button type=\"button\" class=\"btn btn-sm\" data-add-label=\"docs\">docs</button> " &
    "<button type=\"button\" class=\"btn btn-sm\" data-add-label=\"question\">question</button></div>" &
    "<label>Description (Markdown supported)<textarea name=\"body\" rows=\"8\" maxlength=\"32768\" placeholder=\"Describe the issue...\">" &
    escapeHtml(body) & "</textarea></label>" &
    "<div class=\"form-actions\"><button type=\"submit\" class=\"btn btn-primary\">Create issue</button>" &
    "<a href=\"" & escapeHtml(issuesUrl) & "\" class=\"btn\">Cancel</a></div></form></section>")
  renderLayout("New Issue - " & repo.ownerName & "/" & repo.name, ctx, h,
    flashErr = errorMsg, extraScripts = @["/assets/js/collab.js"])

proc renderReportControl*(ctx: AuthContext, targetType: string, targetId: int64,
    returnTo: string): string {.gcsafe.} =
  if not ctx.authenticated:
    return ""
  let csrf = escapeHtml(ctx.csrfToken)
  "<details class=\"report-inline-details\">" &
    "<summary class=\"btn btn-ghost btn-sm\">Report</summary>" &
    "<div class=\"report-inline-panel\">" &
    "<form method=\"post\" action=\"/reports\" class=\"stack-form\" data-report-form=\"1\">" &
    "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
    "<input type=\"hidden\" name=\"target_type\" value=\"" & escapeHtml(targetType) & "\">" &
    "<input type=\"hidden\" name=\"target_id\" value=\"" & $targetId & "\">" &
    "<input type=\"hidden\" name=\"return_to\" value=\"" & escapeHtml(returnTo) & "\">" &
    "<label>Reason<textarea name=\"reason\" rows=\"2\" required maxlength=\"2000\" placeholder=\"Describe the abuse or policy violation...\"></textarea></label>" &
    "<div><button type=\"submit\" class=\"btn btn-danger btn-sm\">Submit report</button>" &
    " <span class=\"muted\" data-report-feedback></span></div></form></div></details>"

proc renderIssueDetailPage*(ctx: AuthContext, repo: RepoRecord, refs: RepoRefs,
    issue: IssueRecord, comments: seq[IssueCommentRecord], cloneUrl: string,
    canManage, canEdit, canModerate: bool,
    flashMsg: string = "", flashErr: string = ""): string {.gcsafe.} =
  let base = repoBasePath(repo)
  let issuesUrl = base & "/issues"
  let issueUrl = issuesUrl & "/" & $issue.number
  let csrf = escapeHtml(ctx.csrfToken)

  var h = renderRepoHeader(repo, refs, repo.defaultBranch, "issues", cloneUrl, canManage, activeSwitches(ctx))
  h.add("<section class=\"card thread-header\"><div class=\"thread-head-top\"><div>" &
    "<h1 class=\"thread-title\">" & escapeHtml(issue.title) &
    " <span class=\"muted\">#" & $issue.number & "</span></h1>" &
    "<div class=\"thread-meta\">" & stateBadge(issue.state, issue.isLocked) &
    " <span>Opened by <strong>" & escapeHtml(issue.authorName) & "</strong> on " &
    escapeHtml(issue.createdAt) & "</span>" &
    renderLabelBadges(issue.labels, issuesUrl) & "</div></div>" &
    "<a href=\"" & escapeHtml(issuesUrl) & "\" class=\"btn btn-sm\">All issues</a></div>")

  if not repo.isArchived and (canEdit or canModerate):
    h.add("<div class=\"thread-controls\">")
    if canModerate or (canEdit and not issue.isLocked):
      let nextState = if issue.state == "open": "closed" else: "open"
      let btnLabel = if issue.state == "open": "Close issue" else: "Reopen issue"
      h.add("<form method=\"post\" action=\"" & escapeHtml(issueUrl & "/state") & "\" class=\"inline-form\">" &
        "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
        "<input type=\"hidden\" name=\"state\" value=\"" & nextState & "\">" &
        "<button type=\"submit\" class=\"btn btn-sm\">" & btnLabel & "</button></form>")
    if canModerate:
      let lockAction = if issue.isLocked: "unlock" else: "lock"
      let lockLabel = if issue.isLocked: "Unlock conversation" else: "Lock conversation"
      h.add("<form method=\"post\" action=\"" & escapeHtml(issueUrl & "/state") & "\" class=\"inline-form\">" &
        "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
        "<input type=\"hidden\" name=\"lock_action\" value=\"" & lockAction & "\">" &
        "<button type=\"submit\" class=\"btn btn-sm\">" & lockLabel & "</button></form>")
      h.add("<form method=\"post\" action=\"" & escapeHtml(issueUrl & "/state") & "\" class=\"inline-add-form compact-inline\">" &
        "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
        "<input type=\"hidden\" name=\"update_labels\" value=\"1\">" &
        "<input type=\"text\" name=\"labels\" value=\"" & escapeHtml(issue.labels.join(", ")) &
        "\" placeholder=\"Comma-separated labels\">" &
        "<button type=\"submit\" class=\"btn btn-sm\">Save labels</button></form>")
    h.add("</div>")
  h.add("</section>")

  h.add("<article class=\"card comment-card\"><div class=\"comment-head\"><div>" &
    "<strong>" & escapeHtml(issue.authorName) & "</strong> " &
    "<span class=\"muted\">commented " & escapeHtml(issue.createdAt) & "</span></div>" &
    renderReportControl(ctx, "issue", issue.id, issueUrl) & "</div>" &
    "<div class=\"comment-body\">" &
    (if issue.body.strip().len > 0: renderSafeMarkdown(issue.body)
     else: "<p class=\"muted\"><em>No description provided.</em></p>") &
    "</div></article>")

  for c in comments:
    let bodyHtml =
      if c.isRedacted: "<p class=\"muted\"><em>[comment redacted by moderator]</em></p>"
      else: renderSafeMarkdown(c.body)
    let reportBtn = if c.isRedacted: "" else: renderReportControl(ctx, "issue_comment", c.id, issueUrl)
    h.add("<article class=\"card comment-card\" id=\"comment-" & $c.id & "\">" &
      "<div class=\"comment-head\"><div><strong>" & escapeHtml(c.authorName) & "</strong> " &
      "<span class=\"muted\">commented " & escapeHtml(c.createdAt) & "</span></div>" &
      reportBtn & "</div>" &
      "<div class=\"comment-body\">" & bodyHtml & "</div></article>")

  if repo.isArchived:
    h.add("<div class=\"alert\">This repository is archived. New comments and edits are disabled.</div>")
  elif issue.isLocked:
    h.add("<div class=\"alert\">This conversation is locked. Unlock it to post new comments.</div>")
  elif ctx.authenticated:
    h.add("<section class=\"card\"><h2>Add a comment</h2>" &
      "<form method=\"post\" action=\"" & escapeHtml(issueUrl & "/comments") & "\" class=\"stack-form\">" &
      "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
      "<label><span class=\"sr-only\">Comment</span>" &
      "<textarea name=\"body\" rows=\"4\" required maxlength=\"16384\" placeholder=\"Write a comment...\"></textarea></label>" &
      "<div><button type=\"submit\" class=\"btn btn-primary\">Comment</button></div></form></section>")
  else:
    h.add("<div class=\"card muted\"><a href=\"/login\">Sign in</a> to join this conversation.</div>")

  renderLayout("Issue #" & $issue.number & " - " & repo.ownerName & "/" & repo.name, ctx, h,
    flashMsg = flashMsg, flashErr = flashErr, extraScripts = @["/assets/js/collab.js"],
    extraStyles = @["/assets/css/admin.css"])
