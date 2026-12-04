import std/[strutils, uri]

import middleware, vcs_service, views_collab, views_diff, views_layout, views_repo
import store/store_iface

proc mergeStatusBanner(pr: PullRequestRecord, preview: PrPreview): string {.gcsafe.} =
  if pr.state == "merged":
    let oidHtml =
      if pr.mergeCommitOid.len > 0: " as commit <code>" & escapeHtml(shortOid(pr.mergeCommitOid)) & "</code>"
      else: ""
    return "<div class=\"alert alert-success\">Pull request merged into <code>" &
      escapeHtml(pr.targetBranch) & "</code>" & oidHtml & ".</div>"
  if pr.state == "closed":
    return "<div class=\"alert\">This pull request is closed.</div>"
  case preview.merge_strategy
  of "fast-forward":
    "<div class=\"alert alert-success\"><strong>Able to merge (fast-forward)</strong> &mdash; <code>" &
      escapeHtml(pr.sourceBranch) & "</code> can fast-forward cleanly into <code>" &
      escapeHtml(pr.targetBranch) & "</code>.</div>"
  of "merge-commit":
    "<div class=\"alert alert-success\"><strong>Able to merge (3-way merge commit)</strong> &mdash; no conflicts between <code>" &
      escapeHtml(pr.sourceBranch) & "</code> and <code>" & escapeHtml(pr.targetBranch) & "</code>.</div>"
  of "conflict":
    var cList = ""
    if preview.conflicts.len > 0:
      cList = " Conflicting files: "
      for idx, p in preview.conflicts:
        if idx > 0: cList.add(", ")
        cList.add("<code>" & escapeHtml(p) & "</code>")
    "<div class=\"alert alert-danger\"><strong>Merge conflicts detected.</strong>" & cList & "</div>"
  of "up-to-date":
    "<div class=\"alert\">No unmerged commits: <code>" & escapeHtml(pr.sourceBranch) &
      "</code> is already up to date with <code>" & escapeHtml(pr.targetBranch) & "</code>.</div>"
  of "unrelated":
    "<div class=\"alert alert-danger\">Branches share no common ancestor and cannot be merged automatically.</div>"
  else:
    "<div class=\"alert alert-danger\">One or both branches are missing or empty.</div>"

proc renderPullsListPage*(ctx: AuthContext, repo: RepoRecord, refs: RepoRefs,
    pageRes: PullPage, stateFilter: string, page, perPage: int,
    cloneUrl: string, canManage: bool): string {.gcsafe.} =
  let base = repoBasePath(repo)
  let pullsUrl = base & "/pulls"
  let activeState = if stateFilter.len > 0: stateFilter else: "open"
  var h = renderRepoHeader(repo, refs, repo.defaultBranch, "pulls", cloneUrl, canManage, activeSwitches(ctx))

  h.add("<div class=\"collab-toolbar\"><div class=\"segmented\" role=\"group\" aria-label=\"Pull request state\">")
  for st in ["open", "merged", "closed", "all"]:
    let href = escapeHtml(pullsUrl & buildQuery([("state", st)]))
    let cls = if activeState == st: "btn btn-sm btn-primary" else: "btn btn-sm"
    h.add("<a href=\"" & href & "\" class=\"" & cls & "\">" & capitalizeAscii(st) & "</a>")
  h.add("</div>")
  if ctx.authenticated and not repo.isArchived:
    h.add("<a href=\"" & escapeHtml(pullsUrl & "/new") & "\" class=\"btn btn-primary btn-sm\">New pull request</a>")
  h.add("</div>")

  if pageRes.items.len == 0:
    h.add("<section class=\"card empty-state\"><p class=\"muted\">No pull requests match this filter.</p></section>")
  else:
    h.add("<section class=\"card collab-list-card\"><ul class=\"collab-list\">")
    for pr in pageRes.items:
      let href = escapeHtml(pullsUrl & "/" & $pr.number)
      h.add("<li class=\"collab-row\"><div class=\"collab-main\">" &
        "<div class=\"collab-title-line\">" & stateBadge(pr.state, pr.isLocked) &
        " <a href=\"" & href & "\" class=\"collab-title\">" & escapeHtml(pr.title) & "</a></div>" &
        "<div class=\"collab-meta\"><span>#" & $pr.number & "</span>" &
        "<span><code>" & escapeHtml(pr.sourceBranch) & "</code> &rarr; <code>" &
        escapeHtml(pr.targetBranch) & "</code></span>" &
        "<span>by <strong>" & escapeHtml(pr.authorName) & "</strong></span>" &
        "<span>" & escapeHtml(pr.createdAt) & "</span></div></div>" &
        "<div class=\"collab-counts\"><span class=\"muted\">" & $pr.commentCount &
        (if pr.commentCount == 1: " comment" else: " comments") & "</span></div></li>")
    h.add("</ul></section>")

  h.add(renderCollabPagination(pullsUrl, page, perPage, pageRes.total, [("state", activeState)]))
  renderLayout("Pull Requests - " & repo.ownerName & "/" & repo.name, ctx, h,
    extraScripts = @["/assets/js/collab.js"])

proc renderBranchOptions(branches: seq[BranchInfo], selected: string): string {.gcsafe.} =
  for b in branches:
    let sel = if b.name == selected: " selected" else: ""
    result.add("<option value=\"" & escapeHtml(b.name) & "\"" & sel & ">" & escapeHtml(b.name) & "</option>")

proc renderNewPullPage*(ctx: AuthContext, repo: RepoRecord, refs: RepoRefs,
    sourceBranch, targetBranch, title, body: string, hasPreview: bool,
    preview: PrPreview, cloneUrl: string, canManage: bool,
    errorMsg: string = ""): string {.gcsafe.} =
  let base = repoBasePath(repo)
  let pullsUrl = base & "/pulls"
  let apiCompareUrl = "/api/v1/repos/" & encodeUrl(repo.ownerName, usePlus = false) & "/" &
    encodeUrl(repo.name, usePlus = false) & "/compare"
  let csrf = escapeHtml(ctx.csrfToken)
  var h = renderRepoHeader(repo, refs, repo.defaultBranch, "pulls", cloneUrl, canManage, activeSwitches(ctx))

  h.add("<section class=\"card\"><h2>Compare branches</h2>" &
    "<form method=\"get\" action=\"" & escapeHtml(pullsUrl & "/new") & "\" class=\"compare-bar\" data-compare-api=\"" &
    escapeHtml(apiCompareUrl) & "\">" &
    "<label>Target (base) <select id=\"pr-target-select\" name=\"target\">" &
    renderBranchOptions(refs.branches, targetBranch) & "</select></label>" &
    "<span class=\"muted\">&larr;</span>" &
    "<label>Source (compare) <select id=\"pr-source-select\" name=\"source\">" &
    renderBranchOptions(refs.branches, sourceBranch) & "</select></label>" &
    "<button type=\"submit\" class=\"btn btn-sm\">Compare</button></form>" &
    "<div id=\"pr-compare-live\" class=\"muted\"></div></section>")

  if hasPreview:
    let dummyPr = PullRequestRecord(sourceBranch: sourceBranch, targetBranch: targetBranch, state: "open")
    h.add(mergeStatusBanner(dummyPr, preview))

  h.add("<section class=\"card\"><h2>Open pull request</h2>" &
    "<form method=\"post\" action=\"" & escapeHtml(pullsUrl & "/new") & "\" class=\"stack-form\">" &
    "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
    "<input type=\"hidden\" id=\"pr-source-hidden\" name=\"source_branch\" value=\"" & escapeHtml(sourceBranch) & "\">" &
    "<input type=\"hidden\" id=\"pr-target-hidden\" name=\"target_branch\" value=\"" & escapeHtml(targetBranch) & "\">" &
    "<label>Title<input type=\"text\" name=\"title\" required maxlength=\"200\" value=\"" &
    escapeHtml(title) & "\" placeholder=\"Summarize your changes\"></label>" &
    "<label>Description (Markdown supported)<textarea name=\"body\" rows=\"6\" maxlength=\"32768\" placeholder=\"Explain what changed and why...\">" &
    escapeHtml(body) & "</textarea></label>" &
    "<div class=\"form-actions\"><button type=\"submit\" class=\"btn btn-primary\">Create pull request</button>" &
    "<a href=\"" & escapeHtml(pullsUrl) & "\" class=\"btn\">Cancel</a></div></form></section>")

  if hasPreview and preview.files.len > 0:
    let diffBase = pullsUrl & "/new" & buildQuery([("source", sourceBranch), ("target", targetBranch)])
    h.add("<h2>Preview: " & $preview.commits.len & " commits, " & $preview.files_changed & " files changed</h2>")
    h.add(renderFileDiffList(base, preview.source_oid, preview.files, preview.additions,
      preview.deletions, activeSwitches(ctx).diffStyle, diffBase & "&diff=unified", diffBase & "&diff=split"))

  renderLayout("New Pull Request - " & repo.ownerName & "/" & repo.name, ctx, h,
    flashErr = errorMsg, extraScripts = @["/assets/js/repo.js", "/assets/js/collab.js"])

proc renderPrCommitsTab(repoBase: string, commits: seq[CommitSummaryDto]): string {.gcsafe.} =
  if commits.len == 0:
    return "<section class=\"card empty-state\"><p class=\"muted\">No commits to display for this pull request.</p></section>"
  result = "<section class=\"card commit-list-card\"><ul class=\"commit-list\">"
  for c in commits:
    let cHref = escapeHtml(repoBase & "/commits/" & encodeUrl(c.oid, usePlus = false))
    let subj = if c.subject.len > 0: escapeHtml(c.subject) else: "(no commit message)"
    let author = if c.author_name.len > 0: escapeHtml(c.author_name) else: "unknown"
    result.add("<li class=\"commit-row\"><div class=\"commit-main\">" &
      "<a href=\"" & cHref & "\" class=\"commit-subject\">" & subj & "</a>" &
      "<div class=\"commit-meta\"><span>" & author & "</span>" &
      (if c.timestamp.len > 0: "<span>" & escapeHtml(c.timestamp) & "</span>" else: "") &
      "<span>" & $c.changed_files & (if c.changed_files == 1: " file" else: " files") & "</span>" &
      "</div></div><div class=\"commit-actions\"><a href=\"" & cHref & "\" class=\"oid-pill\"><code>" &
      escapeHtml(c.short_oid) & "</code></a></div></li>")
  result.add("</ul></section>")

proc renderPullDetailPage*(ctx: AuthContext, repo: RepoRecord, refs: RepoRefs,
    pr: PullRequestRecord, comments: seq[PrCommentRecord], preview: PrPreview,
    tab, diffMode, cloneUrl: string, canManage, canWrite, canEdit, canModerate: bool,
    flashMsg: string = "", flashErr: string = ""): string {.gcsafe.} =
  let base = repoBasePath(repo)
  let pullsUrl = base & "/pulls"
  let prUrl = pullsUrl & "/" & $pr.number
  let csrf = escapeHtml(ctx.csrfToken)

  var h = renderRepoHeader(repo, refs, repo.defaultBranch, "pulls", cloneUrl, canManage, activeSwitches(ctx))
  h.add("<section class=\"card thread-header\"><div class=\"thread-head-top\"><div>" &
    "<h1 class=\"thread-title\">" & escapeHtml(pr.title) &
    " <span class=\"muted\">#" & $pr.number & "</span></h1>" &
    "<div class=\"thread-meta\">" & stateBadge(pr.state, pr.isLocked) &
    " <span><strong>" & escapeHtml(pr.authorName) & "</strong> wants to merge <code>" &
    escapeHtml(pr.sourceBranch) & "</code> into <code>" & escapeHtml(pr.targetBranch) &
    "</code></span> <span>" & escapeHtml(pr.createdAt) & "</span></div></div>" &
    "<a href=\"" & escapeHtml(pullsUrl) & "\" class=\"btn btn-sm\">All pull requests</a></div>")

  if not repo.isArchived and (canEdit or canModerate):
    h.add("<div class=\"thread-controls\">")
    if pr.state != "merged" and (canModerate or (canEdit and not pr.isLocked)):
      let nextState = if pr.state == "open": "closed" else: "open"
      let btnLabel = if pr.state == "open": "Close pull request" else: "Reopen pull request"
      h.add("<form method=\"post\" action=\"" & escapeHtml(prUrl & "/state") & "\" class=\"inline-form\">" &
        "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
        "<input type=\"hidden\" name=\"state\" value=\"" & nextState & "\">" &
        "<button type=\"submit\" class=\"btn btn-sm\">" & btnLabel & "</button></form>")
    if canModerate:
      let lockAction = if pr.isLocked: "unlock" else: "lock"
      let lockLabel = if pr.isLocked: "Unlock conversation" else: "Lock conversation"
      h.add("<form method=\"post\" action=\"" & escapeHtml(prUrl & "/state") & "\" class=\"inline-form\">" &
        "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
        "<input type=\"hidden\" name=\"lock_action\" value=\"" & lockAction & "\">" &
        "<button type=\"submit\" class=\"btn btn-sm\">" & lockLabel & "</button></form>")
    h.add("</div>")

  h.add("<nav class=\"pr-subtabs\" aria-label=\"Pull request sections\">" &
    "<a href=\"" & escapeHtml(prUrl & "?tab=conversation") & "\" class=\"repo-tab" &
    (if tab == "conversation": " active" else: "") & "\">Conversation (" & $comments.len & ")</a>" &
    "<a href=\"" & escapeHtml(prUrl & "?tab=commits") & "\" class=\"repo-tab" &
    (if tab == "commits": " active" else: "") & "\">Commits (" & $preview.commits.len & ")</a>" &
    "<a href=\"" & escapeHtml(prUrl & "?tab=files") & "\" class=\"repo-tab" &
    (if tab == "files": " active" else: "") & "\">Files Changed (" & $preview.files_changed & ")</a>" &
    "</nav></section>")

  h.add(mergeStatusBanner(pr, preview))

  if tab == "commits":
    h.add(renderPrCommitsTab(base, preview.commits))
  elif tab == "files":
    let unifiedHref = prUrl & "?tab=files&diff=unified"
    let splitHref = prUrl & "?tab=files&diff=split"
    h.add(renderFileDiffList(base, preview.source_oid, preview.files, preview.additions,
      preview.deletions, diffMode, unifiedHref, splitHref,
      emptyText = "No file differences in this pull request."))
  else:
    h.add("<article class=\"card comment-card\"><div class=\"comment-head\"><div>" &
      "<strong>" & escapeHtml(pr.authorName) & "</strong> " &
      "<span class=\"muted\">opened pull request " & escapeHtml(pr.createdAt) & "</span></div>" &
      renderReportControl(ctx, "pull_request", pr.id, prUrl) & "</div>" &
      "<div class=\"comment-body\">" &
      (if pr.body.strip().len > 0: renderSafeMarkdown(pr.body)
       else: "<p class=\"muted\"><em>No description provided.</em></p>") &
      "</div></article>")

    for c in comments:
      let locTag =
        if c.filePath.len > 0:
          " <span class=\"badge\"><code>" & escapeHtml(c.filePath) &
            (if c.lineNum > 0: ":" & $c.lineNum else: "") & "</code></span>"
        else: ""
      let bodyHtml =
        if c.isRedacted: "<p class=\"muted\"><em>[comment redacted by moderator]</em></p>"
        else: renderSafeMarkdown(c.body)
      let reportBtn = if c.isRedacted: "" else: renderReportControl(ctx, "pr_comment", c.id, prUrl)
      h.add("<article class=\"card comment-card\" id=\"pr-comment-" & $c.id & "\">" &
        "<div class=\"comment-head\"><div><strong>" & escapeHtml(c.authorName) & "</strong>" & locTag &
        " <span class=\"muted\">commented " & escapeHtml(c.createdAt) & "</span></div>" &
        reportBtn & "</div>" &
        "<div class=\"comment-body\">" & bodyHtml & "</div></article>")

    if pr.state == "open" and canWrite and not repo.isArchived:
      if preview.mergeable:
        h.add("<section class=\"card merge-box\"><h2>Merge pull request</h2>" &
          "<form method=\"post\" action=\"" & escapeHtml(prUrl & "/merge") & "\" class=\"stack-form\">" &
          "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
          "<label>Commit message (optional)<input type=\"text\" name=\"message\" maxlength=\"200\" placeholder=\"Merge pull request #" &
          $pr.number & " from " & escapeHtml(pr.sourceBranch) & "\"></label>" &
          "<div><button type=\"submit\" class=\"btn btn-primary\">Merge pull request (" &
          escapeHtml(preview.merge_strategy) & ")</button></div></form></section>")
      else:
        h.add("<section class=\"card merge-box\"><p class=\"muted\">Merge is disabled until conflicts or branch issues are resolved.</p></section>")

    if repo.isArchived:
      h.add("<div class=\"alert\">This repository is archived. New comments and merges are disabled.</div>")
    elif pr.isLocked:
      h.add("<div class=\"alert\">This conversation is locked. Unlock it to post new comments.</div>")
    elif ctx.authenticated:
      h.add("<section class=\"card\"><h2>Add a comment</h2>" &
        "<form method=\"post\" action=\"" & escapeHtml(prUrl & "/comments") & "\" class=\"stack-form\">" &
        "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
        "<label><span class=\"sr-only\">Comment</span>" &
        "<textarea name=\"body\" rows=\"4\" required maxlength=\"16384\" placeholder=\"Write a review comment...\"></textarea></label>" &
        "<div><button type=\"submit\" class=\"btn btn-primary\">Comment</button></div></form></section>")
    else:
      h.add("<div class=\"card muted\"><a href=\"/login\">Sign in</a> to review or comment.</div>")

  renderLayout("PR #" & $pr.number & " - " & repo.ownerName & "/" & repo.name, ctx, h,
    flashMsg = flashMsg, flashErr = flashErr, extraScripts = @["/assets/js/repo.js", "/assets/js/collab.js"],
    extraStyles = @["/assets/css/admin.css"])
