import std/[strutils, tables, uri]

import middleware, vcs_service, views_diff, views_layout
import store/store_iface

proc repoBasePath*(repo: RepoRecord): string {.gcsafe.} =
  "/" & encodeUrl(repo.ownerName, usePlus = false) & "/" & encodeUrl(repo.name, usePlus = false)

proc isSafeLinkUrl(url: string): bool {.gcsafe.} =
  let u = url.strip()
  if u.len == 0:
    return false
  let low = u.toLowerAscii
  low.startsWith("http://") or low.startsWith("https://") or
    u.startsWith("/") or u.startsWith("#")

proc renderInlineSafeMd(raw: string): string {.gcsafe.} =
  ## Renders inline code, bold, and safe links from strictly escaped input.
  var i = 0
  while i < raw.len:
    if raw[i] == '`':
      let closeIdx = raw.find('`', i + 1)
      if closeIdx > i:
        result.add("<code>" & escapeHtml(raw[i + 1 ..< closeIdx]) & "</code>")
        i = closeIdx + 1
        continue
    if raw[i] == '*' and i + 1 < raw.len and raw[i + 1] == '*':
      let closeIdx = raw.find("**", i + 2)
      if closeIdx > i + 1:
        result.add("<strong>" & escapeHtml(raw[i + 2 ..< closeIdx]) & "</strong>")
        i = closeIdx + 2
        continue
    if raw[i] == '[':
      let mid = raw.find("](", i + 1)
      if mid > i:
        let closeIdx = raw.find(')', mid + 2)
        if closeIdx > mid + 1:
          let label = raw[i + 1 ..< mid]
          let href = raw[mid + 2 ..< closeIdx].strip()
          if isSafeLinkUrl(href):
            result.add("<a href=\"" & escapeHtml(href) & "\" rel=\"noopener noreferrer\">" &
              escapeHtml(label) & "</a>")
            i = closeIdx + 1
            continue
    result.add(escapeHtml($raw[i]))
    inc i

proc renderSafeMarkdown*(raw: string): string {.gcsafe.} =
  ## Strictly XSS-safe Markdown subset renderer for repository READMEs.
  var inCode = false
  var inList = false
  var codeLines: seq[string] = @[]
  var paraLines: seq[string] = @[]

  template flushPara() =
    if paraLines.len > 0:
      result.add("<p>" & renderInlineSafeMd(paraLines.join(" ")) & "</p>\n")
      paraLines.setLen(0)

  template flushList() =
    if inList:
      result.add("</ul>\n")
      inList = false

  for line in raw.splitLines():
    let trimmed = line.strip()
    if trimmed.startsWith("```"):
      flushPara()
      flushList()
      if not inCode:
        inCode = true
        codeLines.setLen(0)
      else:
        result.add("<pre class=\"md-code\"><code>" & escapeHtml(codeLines.join("\n")) & "</code></pre>\n")
        inCode = false
      continue
    if inCode:
      codeLines.add(line)
      continue
    if trimmed.len == 0:
      flushPara()
      flushList()
      continue
    if trimmed.startsWith("### "):
      flushPara()
      flushList()
      result.add("<h4>" & renderInlineSafeMd(trimmed[4 .. ^1]) & "</h4>\n")
    elif trimmed.startsWith("## "):
      flushPara()
      flushList()
      result.add("<h3>" & renderInlineSafeMd(trimmed[3 .. ^1]) & "</h3>\n")
    elif trimmed.startsWith("# "):
      flushPara()
      flushList()
      result.add("<h2>" & renderInlineSafeMd(trimmed[2 .. ^1]) & "</h2>\n")
    elif trimmed.startsWith("- ") or trimmed.startsWith("* "):
      flushPara()
      if not inList:
        result.add("<ul>\n")
        inList = true
      result.add("<li>" & renderInlineSafeMd(trimmed[2 .. ^1]) & "</li>\n")
    else:
      flushList()
      paraLines.add(trimmed)
  if inCode:
    result.add("<pre class=\"md-code\"><code>" & escapeHtml(codeLines.join("\n")) & "</code></pre>\n")
  flushPara()
  flushList()

proc renderRefSwitcher(repoBase, targetSub, currentRef, currentPath: string,
    refs: RepoRefs): string {.gcsafe.} =
  var matched = false
  var opts = ""
  if refs.branches.len > 0:
    opts.add("<optgroup label=\"Branches\">")
    for b in refs.branches:
      let sel = if b.name == currentRef:
        matched = true
        " selected"
      else: ""
      opts.add("<option value=\"" & escapeHtml(b.name) & "\"" & sel & ">" & escapeHtml(b.name) & "</option>")
    opts.add("</optgroup>")
  if refs.tags.len > 0:
    opts.add("<optgroup label=\"Tags\">")
    for t in refs.tags:
      let sel = if t.name == currentRef:
        matched = true
        " selected"
      else: ""
      opts.add("<option value=\"" & escapeHtml(t.name) & "\"" & sel & ">" & escapeHtml(t.name) & "</option>")
    opts.add("</optgroup>")
  if not matched and currentRef.len > 0:
    opts = "<optgroup label=\"Commit / Ref\"><option value=\"" & escapeHtml(currentRef) &
      "\" selected>" & escapeHtml(shortOid(currentRef)) & "</option></optgroup>" & opts

  let formAction = escapeHtml(repoBase & targetSub)
  result = "<form method=\"get\" action=\"" & formAction & "\" class=\"ref-form\">" &
    "<label class=\"sr-only\" for=\"ref-switcher\">Branch or tag</label>" &
    "<select id=\"ref-switcher\" name=\"ref\" class=\"ref-select\" data-ref-switcher>" &
    opts & "</select>"
  if currentPath.len > 0:
    result.add("<input type=\"hidden\" name=\"path\" value=\"" & escapeHtml(currentPath) & "\">")
  result.add("<noscript><button type=\"submit\" class=\"btn btn-sm\">Go</button></noscript></form>")

proc renderRepoHeader*(repo: RepoRecord, refs: RepoRefs, currentRef, activeTab,
    cloneUrl: string, canManage: bool): string {.gcsafe.} =
  let base = repoBasePath(repo)
  let vis = if repo.isPrivate: "<span class=\"badge badge-private\">Private</span>"
            else: "<span class=\"badge badge-public\">Public</span>"
  let arch = if repo.isArchived: " <span class=\"badge\">Archived</span>" else: ""
  let refQ = buildQuery([("ref", currentRef)])
  var h = "<section class=\"repo-header\"><div class=\"repo-head-row\"><div>" &
    "<h1 class=\"repo-heading\"><a href=\"" & escapeHtml(base) & "\">" &
    escapeHtml(repo.ownerName) & " / <strong>" & escapeHtml(repo.name) & "</strong></a> " &
    vis & arch & "</h1>"
  if repo.description.len > 0:
    h.add("<p class=\"repo-desc muted\">" & escapeHtml(repo.description) & "</p>")
  h.add("</div><div class=\"copy-row clone-box\"><code id=\"repo-clone-url\">" &
    escapeHtml(cloneUrl) & "</code><button type=\"button\" class=\"btn btn-sm\" data-copy-target=\"repo-clone-url\">Copy URL</button></div></div>")

  proc tabCls(t: string): string =
    if activeTab == t: " class=\"repo-tab active\"" else: " class=\"repo-tab\""

  h.add("<nav class=\"repo-tabs\" aria-label=\"Repository sections\">" &
    "<a href=\"" & escapeHtml(base & refQ) & "\"" & tabCls("code") & ">Code</a>" &
    "<a href=\"" & escapeHtml(base & "/commits" & refQ) & "\"" & tabCls("commits") & ">Commits</a>" &
    "<a href=\"" & escapeHtml(base & "/branches") & "\"" & tabCls("refs") & ">Branches &amp; Tags (" &
    $refs.branches.len & "/" & $refs.tags.len & ")</a>" &
    "<a href=\"" & escapeHtml(base & "/issues") & "\"" & tabCls("issues") & ">Issues</a>" &
    "<a href=\"" & escapeHtml(base & "/pulls") & "\"" & tabCls("pulls") & ">Pull Requests</a>" &
    "<a href=\"" & escapeHtml(base & "/search" & refQ) & "\"" & tabCls("search") & ">Search</a>")
  if canManage:
    h.add("<a href=\"" & escapeHtml(base & "/settings") & "\"" & tabCls("settings") & ">Settings</a>")
  h.add("</nav></section>")
  h

proc renderBreadcrumbs(repoBase, repoName, currentRef, path: string, isFile: bool): string {.gcsafe.} =
  let rootHref = escapeHtml(repoBase & "/tree" & buildQuery([("ref", currentRef)]))
  result = "<nav class=\"breadcrumbs\" aria-label=\"Path\"><a href=\"" & rootHref & "\">" &
    escapeHtml(repoName) & "</a>"
  if path.len == 0:
    result.add("</nav>")
    return
  let parts = path.split('/')
  var acc = ""
  for i, seg in parts:
    acc = if acc.len == 0: seg else: acc & "/" & seg
    result.add(" <span class=\"crumb-sep\">/</span> ")
    if i == parts.high:
      result.add("<strong>" & escapeHtml(seg) & "</strong>")
    else:
      let subHref = escapeHtml(repoBase & "/tree" & buildQuery([("ref", currentRef), ("path", acc)]))
      result.add("<a href=\"" & subHref & "\">" & escapeHtml(seg) & "</a>")
  result.add("</nav>")

proc renderRepoTreePage*(ctx: AuthContext, repo: RepoRecord, refs: RepoRefs,
    tree: TreeView, cloneUrl: string, canManage: bool): string {.gcsafe.} =
  let base = repoBasePath(repo)
  var h = renderRepoHeader(repo, refs, tree.ref_name, "code", cloneUrl, canManage)
  h.add("<div class=\"repo-toolbar\">" &
    renderRefSwitcher(base, "/tree", tree.ref_name, tree.path, refs) &
    "<form method=\"get\" action=\"" & escapeHtml(base & "/search") & "\" class=\"quick-search\">" &
    "<input type=\"hidden\" name=\"ref\" value=\"" & escapeHtml(tree.ref_name) & "\">" &
    "<input type=\"search\" name=\"q\" placeholder=\"Search code in " & escapeHtml(tree.ref_name) & "...\">" &
    "<button type=\"submit\" class=\"btn btn-sm\">Search</button></form></div>")

  if tree.path.len > 0:
    h.add(renderBreadcrumbs(base, repo.name, tree.ref_name, tree.path, false))

  if tree.empty:
    h.add("<section class=\"card empty-state\"><h2>This repository is empty</h2>" &
      "<p class=\"muted\">Bare Forrest storage is initialized on branch <code>" &
      escapeHtml(tree.ref_name) & "</code>. Push commits from your Forrest CLI or seed commits to start browsing files.</p>" &
      "<p><code>Forrest set_remote --remotename=origin --remoteorigin=" & escapeHtml(cloneUrl) &
      " &amp;&amp; Forrest push origin " & escapeHtml(tree.ref_name) & "</code></p></section>")
    return renderLayout(repo.ownerName & "/" & repo.name, ctx, h, extraScripts = @["/assets/js/repo.js"])

  if tree.has_latest_commit:
    let c = tree.latest_commit
    let cHref = escapeHtml(base & "/commits/" & encodeUrl(c.oid, usePlus = false))
    h.add("<div class=\"latest-commit-bar\"><div><strong>" &
      escapeHtml(if c.author_name.len > 0: c.author_name else: "unknown") & "</strong> " &
      "<a href=\"" & cHref & "\">" & escapeHtml(c.subject) & "</a></div>" &
      "<div class=\"muted\"><a href=\"" & cHref & "\"><code>" & escapeHtml(c.short_oid) &
      "</code></a> " & escapeHtml(c.timestamp) & "</div></div>")

  h.add("<section class=\"card tree-card\"><table class=\"data-table tree-table\">" &
    "<thead><tr><th>Name</th><th>Latest OID</th><th>Revisions</th><th>Size</th></tr></thead><tbody>")
  if tree.path.len > 0:
    let slash = tree.path.rfind('/')
    let parentPath = if slash >= 0: tree.path[0 ..< slash] else: ""
    let upHref = escapeHtml(base & "/tree" & buildQuery([("ref", tree.ref_name), ("path", parentPath)]))
    h.add("<tr><td colspan=\"4\"><a href=\"" & upHref & "\" class=\"tree-link\">..</a></td></tr>")
  for e in tree.entries:
    if e.kind == "dir":
      let href = escapeHtml(base & "/tree" & buildQuery([("ref", tree.ref_name), ("path", e.path)]))
      h.add("<tr><td><span class=\"entry-kind entry-dir\">DIR</span> <a href=\"" & href &
        "\" class=\"tree-link\">" & escapeHtml(e.name) & "/</a></td><td class=\"muted\">&mdash;</td>" &
        "<td class=\"muted\">&mdash;</td><td class=\"muted\">&mdash;</td></tr>")
    else:
      let href = escapeHtml(base & "/blob" & buildQuery([("ref", tree.ref_name), ("path", e.path)]))
      let histHref = escapeHtml(base & "/blob" & buildQuery([("ref", tree.ref_name), ("path", e.path), ("tab", "history")]))
      h.add("<tr><td><span class=\"entry-kind entry-file\">FILE</span> <a href=\"" & href &
        "\" class=\"tree-link\">" & escapeHtml(e.name) & "</a></td>" &
        "<td><code>" & escapeHtml(shortOid(e.oid)) & "</code></td>" &
        "<td><a href=\"" & histHref & "\" class=\"oid-count-link\">" & $e.oid_count &
        (if e.oid_count == 1: " OID" else: " OIDs") & "</a></td>" &
        "<td class=\"muted\">" & formatBytes(e.size) & "</td></tr>")
  h.add("</tbody></table></section>")

  if tree.readme_name.len > 0:
    h.add("<section class=\"card readme-card\"><div class=\"readme-head\">" &
      "<strong>" & escapeHtml(tree.readme_name) & "</strong></div><div class=\"readme-body\">")
    if tree.readme_is_markdown:
      h.add(renderSafeMarkdown(tree.readme_content))
    else:
      h.add("<pre class=\"readme-plain\">" & escapeHtml(tree.readme_content) & "</pre>")
    h.add("</div></section>")

  renderLayout(repo.ownerName & "/" & repo.name, ctx, h, extraScripts = @["/assets/js/repo.js"])

proc renderBlobCode(blob: BlobView, rawHref: string): string {.gcsafe.} =
  if blob.is_binary:
    return "<div class=\"empty-state\"><p>Binary file (" & formatBytes(blob.size) &
      ").</p><p><a href=\"" & rawHref & "\" class=\"btn\">Download raw bytes</a></p></div>"
  var lines = blob.content.splitLines()
  if lines.len > 0 and blob.content.endsWith("\n") and lines[^1].len == 0:
    lines.setLen(lines.len - 1)
  var h = ""
  if blob.truncated:
    h.add("<div class=\"alert\">File display truncated at 2 MiB. <a href=\"" & rawHref & "\">View raw</a></div>")
  h.add("<div class=\"table-scroll\"><table class=\"code-table\"><tbody>")
  for idx, line in lines:
    let n = idx + 1
    h.add("<tr id=\"L" & $n & "\" data-line=\"" & $n & "\">" &
      "<td class=\"code-num\"><a href=\"#L" & $n & "\">" & $n & "</a></td>" &
      "<td class=\"code-line\">" & escapeHtml(line) & "</td></tr>")
  h.add("</tbody></table></div>")
  h

proc renderBlobBlame(repoBase: string, blame: BlameView, rawHref: string): string {.gcsafe.} =
  if blame.is_binary:
    return "<div class=\"empty-state\"><p>Blame is unavailable for binary files.</p>" &
      "<p><a href=\"" & rawHref & "\" class=\"btn\">Download raw bytes</a></p></div>"
  var h = "<div class=\"table-scroll\"><table class=\"code-table blame-table\"><tbody>"
  for ln in blame.lines:
    let cHref = escapeHtml(repoBase & "/commits/" & encodeUrl(ln.commit_oid, usePlus = false))
    let author = if ln.author_name.len > 0: escapeHtml(ln.author_name) else: "unknown"
    h.add("<tr id=\"L" & $ln.line_no & "\">" &
      "<td class=\"blame-meta\"><a href=\"" & cHref & "\"><code>" & escapeHtml(ln.short_oid) & "</code></a> " &
      "<span class=\"blame-author\">" & author & "</span> " &
      "<span class=\"muted blame-ts\">" & escapeHtml(ln.timestamp) & "</span></td>" &
      "<td class=\"code-num\"><a href=\"#L" & $ln.line_no & "\">" & $ln.line_no & "</a></td>" &
      "<td class=\"code-line\">" & escapeHtml(ln.text) & "</td></tr>")
  h.add("</tbody></table></div>")
  h

proc renderOidTimeline(repoBase: string, blob: BlobView): string {.gcsafe.} =
  var h = "<div class=\"timeline-intro muted\">Forrest tracks every content revision (OID) of <code>" &
    escapeHtml(blob.path) & "</code> directly. Click any revision to inspect its exact content.</div>"
  h.add("<table class=\"data-table oid-timeline-table\"><thead><tr>" &
    "<th>Rev</th><th>Object OID</th><th>Commit</th><th>Author &amp; Date</th><th>Size</th><th>Actions</th></tr></thead><tbody>")
  for idx, rev in blob.history:
    let viewHref = escapeHtml(repoBase & "/blob" & buildQuery([
      ("ref", blob.ref_name), ("path", blob.path), ("oid", rev.oid)
    ]))
    let rawHref = escapeHtml(repoBase & "/raw" & buildQuery([
      ("ref", blob.ref_name), ("path", blob.path), ("oid", rev.oid)
    ]))
    let isCurrent = rev.oid == blob.oid
    let badges =
      (if idx == 0: " <span class=\"badge badge-public\">Latest</span>" else: "") &
      (if isCurrent: " <span class=\"badge badge-role\">Viewing</span>" else: "")
    let commitCell =
      if rev.commit_oid.len > 0:
        let cHref = escapeHtml(repoBase & "/commits/" & encodeUrl(rev.commit_oid, usePlus = false))
        "<a href=\"" & cHref & "\"><code>" & escapeHtml(shortOid(rev.commit_oid)) & "</code> " &
          escapeHtml(rev.commit_subject) & "</a>"
      else:
        "<span class=\"muted\">&mdash;</span>"
    let authorCell =
      if rev.author_name.len > 0 or rev.timestamp.len > 0:
        escapeHtml(rev.author_name) & (if rev.timestamp.len > 0: "<div class=\"muted\">" & escapeHtml(rev.timestamp) & "</div>" else: "")
      else:
        "<span class=\"muted\">&mdash;</span>"
    h.add("<tr><td>#" & $rev.revision & badges & "</td>" &
      "<td><code title=\"" & escapeHtml(rev.oid) & "\">" & escapeHtml(shortOid(rev.oid)) & "</code></td>" &
      "<td>" & commitCell & "</td><td>" & authorCell & "</td>" &
      "<td class=\"muted\">" & formatBytes(rev.size) & (if rev.is_binary: " (bin)" else: "") & "</td>" &
      "<td class=\"oid-actions\"><a href=\"" & viewHref & "\" class=\"btn btn-sm\">View</a> " &
      "<a href=\"" & rawHref & "\" class=\"btn btn-sm\">Raw</a></td></tr>")
  h.add("</tbody></table>")
  h

proc renderRepoBlobPage*(ctx: AuthContext, repo: RepoRecord, refs: RepoRefs,
    blob: BlobView, tab: string, blame: BlameView, requestedOid: string,
    cloneUrl: string, canManage: bool): string {.gcsafe.} =
  let base = repoBasePath(repo)
  var h = renderRepoHeader(repo, refs, blob.ref_name, "code", cloneUrl, canManage)
  h.add("<div class=\"repo-toolbar\">" &
    renderRefSwitcher(base, "/blob", blob.ref_name, blob.path, refs) &
    renderBreadcrumbs(base, repo.name, blob.ref_name, blob.path, true) & "</div>")

  if requestedOid.len > 0 and blob.history.len > 0 and blob.oid != blob.history[0].oid:
    let tipHref = escapeHtml(base & "/blob" & buildQuery([("ref", blob.ref_name), ("path", blob.path)]))
    h.add("<div class=\"alert\">Viewing historical OID <code>" & escapeHtml(shortOid(blob.oid)) &
      "</code>. <a href=\"" & tipHref & "\">Return to latest revision</a></div>")

  let codeHref = escapeHtml(base & "/blob" & buildQuery([("ref", blob.ref_name), ("path", blob.path), ("oid", requestedOid)]))
  let blameHref = escapeHtml(base & "/blob" & buildQuery([("ref", blob.ref_name), ("path", blob.path), ("tab", "blame")]))
  let histHref = escapeHtml(base & "/blob" & buildQuery([("ref", blob.ref_name), ("path", blob.path), ("tab", "history")]))
  let rawHref = escapeHtml(base & "/raw" & buildQuery([("ref", blob.ref_name), ("path", blob.path), ("oid", requestedOid)]))
  let commitsHref = escapeHtml(base & "/commits" & buildQuery([("ref", blob.ref_name), ("path", blob.path)]))

  h.add("<section class=\"card blob-card\"><div class=\"blob-head\">" &
    "<div class=\"blob-meta\"><strong>" & escapeHtml(blob.path) & "</strong> " &
    "<code id=\"blob-oid-val\" title=\"" & escapeHtml(blob.oid) & "\">" & escapeHtml(shortOid(blob.oid)) & "</code> " &
    "<span class=\"muted\">" & formatBytes(blob.size) & " &middot; " & $blob.history.len &
    (if blob.history.len == 1: " OID" else: " OIDs") & "</span></div>" &
    "<div class=\"blob-tabs\">" &
    "<a href=\"" & codeHref & "\" class=\"btn btn-sm" & (if tab == "code": " btn-primary" else: "") & "\">Code</a>" &
    "<a href=\"" & blameHref & "\" class=\"btn btn-sm" & (if tab == "blame": " btn-primary" else: "") & "\">Blame</a>" &
    "<a href=\"" & histHref & "\" class=\"btn btn-sm" & (if tab == "history": " btn-primary" else: "") & "\">OID Timeline</a>" &
    "<a href=\"" & rawHref & "\" class=\"btn btn-sm\">Raw</a>" &
    "<a href=\"" & commitsHref & "\" class=\"btn btn-sm\">Commits</a>" &
    "</div></div>")

  if tab == "blame":
    h.add(renderBlobBlame(base, blame, rawHref))
  elif tab == "history":
    h.add(renderOidTimeline(base, blob))
  else:
    h.add(renderBlobCode(blob, rawHref))
  h.add("</section>")

  renderLayout(blob.path & " - " & repo.ownerName & "/" & repo.name, ctx, h,
    extraScripts = @["/assets/js/repo.js"])

proc renderRepoCommitsPage*(ctx: AuthContext, repo: RepoRecord, refs: RepoRefs,
    commits: CommitListView, limit, offset: int, cloneUrl: string,
    canManage: bool): string {.gcsafe.} =
  let base = repoBasePath(repo)
  var h = renderRepoHeader(repo, refs, commits.ref_name, "commits", cloneUrl, canManage)
  h.add("<div class=\"repo-toolbar\">" &
    renderRefSwitcher(base, "/commits", commits.ref_name, commits.path, refs) & "</div>")
  h.add(renderCommitsSection(base, commits, limit, offset))
  renderLayout("Commits - " & repo.ownerName & "/" & repo.name, ctx, h,
    extraScripts = @["/assets/js/repo.js"])

proc renderRepoCommitDetailPage*(ctx: AuthContext, repo: RepoRecord, refs: RepoRefs,
    detail: CommitDetailView, diffMode, cloneUrl: string,
    canManage: bool): string {.gcsafe.} =
  let base = repoBasePath(repo)
  var h = renderRepoHeader(repo, refs, detail.oid, "commits", cloneUrl, canManage)
  h.add(renderCommitDetailSection(base, detail, diffMode))
  renderLayout("Commit " & detail.short_oid & " - " & repo.ownerName & "/" & repo.name,
    ctx, h, extraScripts = @["/assets/js/repo.js"])

proc renderRepoRefsPage*(ctx: AuthContext, repo: RepoRecord, refs: RepoRefs,
    cloneUrl: string, canManage: bool): string {.gcsafe.} =
  let base = repoBasePath(repo)
  var h = renderRepoHeader(repo, refs, repo.defaultBranch, "refs", cloneUrl, canManage)
  h.add("<section class=\"card\"><h2>Branches (" & $refs.branches.len & ")</h2>")
  if refs.branches.len == 0:
    h.add("<p class=\"muted\">No branches yet.</p>")
  else:
    h.add("<table class=\"data-table\"><thead><tr><th>Branch</th><th>Tip Commit</th><th></th></tr></thead><tbody>")
    for b in refs.branches:
      let defBadge = if b.name == repo.defaultBranch: " <span class=\"badge badge-public\">default</span>" else: ""
      let treeHref = escapeHtml(base & "/tree" & buildQuery([("ref", b.name)]))
      let oidCell =
        if b.oid.len > 0:
          let cHref = escapeHtml(base & "/commits/" & encodeUrl(b.oid, usePlus = false))
          "<a href=\"" & cHref & "\"><code>" & escapeHtml(shortOid(b.oid)) & "</code></a>"
        else:
          "<span class=\"muted\">empty</span>"
      h.add("<tr><td><a href=\"" & treeHref & "\"><code>" & escapeHtml(b.name) & "</code></a>" & defBadge &
        "</td><td>" & oidCell & "</td><td><a href=\"" & treeHref & "\" class=\"btn btn-sm\">Browse</a></td></tr>")
    h.add("</tbody></table>")
  h.add("</section>")

  h.add("<section class=\"card\"><h2>Tags (" & $refs.tags.len & ")</h2>")
  if refs.tags.len == 0:
    h.add("<p class=\"muted\">No tags created yet.</p>")
  else:
    h.add("<table class=\"data-table\"><thead><tr><th>Tag</th><th>Type</th><th>Target</th><th>Details</th></tr></thead><tbody>")
    for t in refs.tags:
      let treeHref = escapeHtml(base & "/tree" & buildQuery([("ref", t.name)]))
      let cHref = escapeHtml(base & "/commits/" & encodeUrl(t.oid, usePlus = false))
      let kindBadge = if t.annotated: "<span class=\"badge badge-role\">annotated</span>"
                      else: "<span class=\"badge\">lightweight</span>"
      let details = if t.annotated:
        escapeHtml(t.message) & "<div class=\"muted\">" & escapeHtml(t.tagger) & " " & escapeHtml(t.timestamp) & "</div>"
      else: "<span class=\"muted\">&mdash;</span>"
      h.add("<tr><td><a href=\"" & treeHref & "\"><code>" & escapeHtml(t.name) & "</code></a></td>" &
        "<td>" & kindBadge & "</td><td><a href=\"" & cHref & "\"><code>" & escapeHtml(shortOid(t.oid)) &
        "</code></a></td><td>" & details & "</td></tr>")
    h.add("</tbody></table>")
  h.add("</section>")
  renderLayout("Branches & Tags - " & repo.ownerName & "/" & repo.name, ctx, h,
    extraScripts = @["/assets/js/repo.js"])

proc renderRepoSearchPage*(ctx: AuthContext, repo: RepoRecord, refs: RepoRefs,
    currentRef, query, pathFilter: string, ignoreCase, literal: bool,
    hasResults: bool, results: GrepView, errorMsg, cloneUrl: string,
    canManage: bool): string {.gcsafe.} =
  let base = repoBasePath(repo)
  var h = renderRepoHeader(repo, refs, currentRef, "search", cloneUrl, canManage)
  let icChk = if ignoreCase: " checked" else: ""
  let litChk = if literal: " checked" else: ""
  h.add("<section class=\"card\"><form method=\"get\" action=\"" & escapeHtml(base & "/search") & "\" class=\"search-form\">" &
    "<div class=\"search-bar\">" &
    "<input type=\"search\" name=\"q\" value=\"" & escapeHtml(query) & "\" placeholder=\"Search code (regex or literal)...\">" &
    "<input type=\"text\" name=\"path\" value=\"" & escapeHtml(pathFilter) & "\" placeholder=\"Optional path prefix (e.g. src)\">" &
    "<input type=\"hidden\" name=\"ref\" value=\"" & escapeHtml(currentRef) & "\">" &
    "<button type=\"submit\" class=\"btn btn-primary\">Search</button></div>" &
    "<div class=\"search-opts\">" &
    "<label class=\"checkbox-inline\"><input type=\"checkbox\" name=\"ignore_case\" value=\"1\"" & icChk & "> Ignore case</label>" &
    "<label class=\"checkbox-inline\"><input type=\"checkbox\" name=\"literal\" value=\"1\"" & litChk & "> Literal match</label>" &
    "<span class=\"muted\">Ref: <code>" & escapeHtml(currentRef) & "</code></span></div></form></section>")

  if hasResults:
    if results.matches.len == 0 and results.binary_paths.len == 0:
      h.add("<section class=\"card empty-state\"><p class=\"muted\">No matches for <code>" &
        escapeHtml(query) & "</code>.</p></section>")
    else:
      var grouped = initOrderedTable[string, seq[GrepMatchDto]]()
      for m in results.matches:
        if not grouped.hasKey(m.path):
          grouped[m.path] = @[]
        grouped[m.path].add(m)
      h.add("<p class=\"muted\">" & $results.matches.len &
        (if results.truncated: "+ (truncated)" else: "") & " matching lines across " &
        $grouped.len & " files.</p>")
      for path, hits in grouped.pairs:
        let fileHref = escapeHtml(base & "/blob" & buildQuery([("ref", results.ref_name), ("path", path)]))
        h.add("<section class=\"card grep-file-card\"><div class=\"diff-file-head\">" &
          "<a href=\"" & fileHref & "\"><code>" & escapeHtml(path) & "</code></a>" &
          "<span class=\"muted\">" & $hits.len & " hits</span></div>" &
          "<div class=\"table-scroll\"><table class=\"code-table\"><tbody>")
        for m in hits:
          let lineHref = escapeHtml(base & "/blob" & buildQuery([("ref", results.ref_name), ("path", path)]) & "#L" & $m.line_no)
          h.add("<tr><td class=\"code-num\"><a href=\"" & lineHref & "\">" & $m.line_no & "</a></td>" &
            "<td class=\"code-line\">" & escapeHtml(m.text) & "</td></tr>")
        h.add("</tbody></table></div></section>")
      if results.binary_paths.len > 0:
        h.add("<section class=\"card\"><h3>Binary matches</h3><ul>")
        for bp in results.binary_paths:
          let bHref = escapeHtml(base & "/blob" & buildQuery([("ref", results.ref_name), ("path", bp)]))
          h.add("<li><a href=\"" & bHref & "\"><code>" & escapeHtml(bp) & "</code></a></li>")
        h.add("</ul></section>")

  renderLayout("Search - " & repo.ownerName & "/" & repo.name, ctx, h,
    flashErr = errorMsg, extraScripts = @["/assets/js/repo.js"])
