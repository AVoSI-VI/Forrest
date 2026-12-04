import std/[strutils, uri]

import vcs_service, views_layout

type
  ParsedDiffLine = object
    kind: char # ' ', '+', '-', '@', '\'
    oldNo: int
    newNo: int
    text: string

  ParsedHunk = object
    header: string
    lines: seq[ParsedDiffLine]

proc encodeQueryPair(k, v: string): string {.gcsafe.} =
  k & "=" & encodeUrl(v, usePlus = false)

proc buildQuery*(pairs: openArray[(string, string)]): string {.gcsafe.} =
  var parts: seq[string] = @[]
  for (k, v) in pairs:
    if v.len > 0:
      parts.add(encodeQueryPair(k, v))
  if parts.len == 0: "" else: "?" & parts.join("&")

proc formatBytes*(n: int): string {.gcsafe.} =
  if n < 1024:
    return $n & " B"
  if n < 1024 * 1024:
    let kb = (n * 10) div 1024
    return $(kb div 10) & "." & $(kb mod 10) & " KiB"
  let mb = (n * 10) div (1024 * 1024)
  $(mb div 10) & "." & $(mb mod 10) & " MiB"

proc parseHunkHeader(line: string): tuple[oldStart, newStart: int] {.gcsafe.} =
  # Parses "@@ -oldStart[,oldCount] +newStart[,newCount] @@"
  result = (1, 1)
  let parts = line.split(' ')
  for p in parts:
    if p.startsWith("-") and p.len > 1:
      let numStr = p[1 .. ^1].split(',')[0]
      try:
        result.oldStart = parseInt(numStr)
      except ValueError:
        discard
    elif p.startsWith("+") and p.len > 1:
      let numStr = p[1 .. ^1].split(',')[0]
      try:
        result.newStart = parseInt(numStr)
      except ValueError:
        discard

proc parseUnifiedPatch(patch: string): seq[ParsedHunk] {.gcsafe.} =
  var cur: ParsedHunk
  var inHunk = false
  var oldLine = 0
  var newLine = 0
  for rawLine in patch.splitLines():
    if rawLine.startsWith("diff --forrest ") or rawLine.startsWith("--- ") or
        rawLine.startsWith("+++ ") or rawLine == "new file" or rawLine == "deleted file":
      continue
    if rawLine.startsWith("@@ "):
      if inHunk:
        result.add(cur)
      let starts = parseHunkHeader(rawLine)
      oldLine = starts.oldStart
      newLine = starts.newStart
      cur = ParsedHunk(header: rawLine, lines: @[])
      inHunk = true
      continue
    if not inHunk:
      continue
    if rawLine.len == 0:
      continue
    let ch = rawLine[0]
    let content = if rawLine.len > 1: rawLine[1 .. ^1] else: ""
    case ch
    of ' ':
      cur.lines.add(ParsedDiffLine(kind: ' ', oldNo: oldLine, newNo: newLine, text: content))
      inc oldLine
      inc newLine
    of '-':
      cur.lines.add(ParsedDiffLine(kind: '-', oldNo: oldLine, newNo: 0, text: content))
      inc oldLine
    of '+':
      cur.lines.add(ParsedDiffLine(kind: '+', oldNo: 0, newNo: newLine, text: content))
      inc newLine
    of '\\':
      cur.lines.add(ParsedDiffLine(kind: '\\', oldNo: 0, newNo: 0, text: rawLine))
    else:
      discard
  if inHunk:
    result.add(cur)

proc renderUnifiedTable(hunks: seq[ParsedHunk]): string {.gcsafe.} =
  result = "<div class=\"table-scroll\"><table class=\"diff-table diff-unified\"><tbody>"
  for h in hunks:
    result.add("<tr class=\"diff-hunk\"><td class=\"diff-num\"></td><td class=\"diff-num\"></td>" &
      "<td class=\"diff-sign\">@@</td><td class=\"diff-code\">" & escapeHtml(h.header) & "</td></tr>")
    for ln in h.lines:
      let (cls, sign, oStr, nStr) =
        case ln.kind
        of '+': ("diff-add", "+", "", $ln.newNo)
        of '-': ("diff-del", "-", $ln.oldNo, "")
        of ' ': ("diff-ctx", " ", $ln.oldNo, $ln.newNo)
        else: ("diff-meta", "", "", "")
      result.add("<tr class=\"" & cls & "\"><td class=\"diff-num\">" & oStr &
        "</td><td class=\"diff-num\">" & nStr & "</td><td class=\"diff-sign\">" & sign &
        "</td><td class=\"diff-code\">" & escapeHtml(ln.text) & "</td></tr>")
  result.add("</tbody></table></div>")

proc renderSplitTable(hunks: seq[ParsedHunk]): string {.gcsafe.} =
  result = "<div class=\"table-scroll\"><table class=\"diff-table diff-split\"><tbody>"
  for h in hunks:
    result.add("<tr class=\"diff-hunk\"><td colspan=\"4\" class=\"diff-code\">" &
      escapeHtml(h.header) & "</td></tr>")
    var i = 0
    while i < h.lines.len:
      let ln = h.lines[i]
      if ln.kind == ' ':
        let esc = escapeHtml(ln.text)
        result.add("<tr class=\"diff-ctx\"><td class=\"diff-num\">" & $ln.oldNo &
          "</td><td class=\"diff-code\">" & esc & "</td><td class=\"diff-num\">" & $ln.newNo &
          "</td><td class=\"diff-code\">" & esc & "</td></tr>")
        inc i
      elif ln.kind == '-' or ln.kind == '+':
        var dels: seq[ParsedDiffLine] = @[]
        var adds: seq[ParsedDiffLine] = @[]
        while i < h.lines.len and h.lines[i].kind == '-':
          dels.add(h.lines[i])
          inc i
        while i < h.lines.len and h.lines[i].kind == '+':
          adds.add(h.lines[i])
          inc i
        let rows = max(dels.len, adds.len)
        for r in 0 ..< rows:
          result.add("<tr>")
          if r < dels.len:
            result.add("<td class=\"diff-num diff-del\">" & $dels[r].oldNo &
              "</td><td class=\"diff-code diff-del\">" & escapeHtml(dels[r].text) & "</td>")
          else:
            result.add("<td class=\"diff-num diff-empty\"></td><td class=\"diff-code diff-empty\"></td>")
          if r < adds.len:
            result.add("<td class=\"diff-num diff-add\">" & $adds[r].newNo &
              "</td><td class=\"diff-code diff-add\">" & escapeHtml(adds[r].text) & "</td>")
          else:
            result.add("<td class=\"diff-num diff-empty\"></td><td class=\"diff-code diff-empty\"></td>")
          result.add("</tr>")
      else:
        result.add("<tr class=\"diff-meta\"><td colspan=\"4\" class=\"diff-code\">" &
          escapeHtml(ln.text) & "</td></tr>")
        inc i
  result.add("</tbody></table></div>")

proc renderCommitsSection*(repoBase: string, view: CommitListView,
    limit, offset: int): string {.gcsafe.} =
  var h = ""
  if view.path.len > 0:
    let clearHref = escapeHtml(repoBase & "/commits" & buildQuery([("ref", view.ref_name)]))
    h.add("<div class=\"filter-bar\"><span>History for <code>" & escapeHtml(view.path) &
      "</code></span> <a href=\"" & clearHref & "\" class=\"btn btn-sm\">Show all commits</a></div>")
  if view.empty or view.items.len == 0:
    h.add("<section class=\"card empty-state\"><p class=\"muted\">No commits found for this ref.</p></section>")
    return h
  h.add("<section class=\"card commit-list-card\"><ul class=\"commit-list\">")
  for c in view.items:
    let cHref = escapeHtml(repoBase & "/commits/" & encodeUrl(c.oid, usePlus = false))
    let treeHref = escapeHtml(repoBase & "/tree" & buildQuery([("ref", c.oid)]))
    let subj = if c.subject.len > 0: escapeHtml(c.subject) else: "(no commit message)"
    let author = if c.author_name.len > 0: escapeHtml(c.author_name) else: "unknown"
    h.add("<li class=\"commit-row\"><div class=\"commit-main\">" &
      "<a href=\"" & cHref & "\" class=\"commit-subject\">" & subj & "</a>" &
      "<div class=\"commit-meta\"><span>" & author & "</span>" &
      (if c.timestamp.len > 0: "<span>" & escapeHtml(c.timestamp) & "</span>" else: "") &
      "<span>" & $c.changed_files & (if c.changed_files == 1: " file" else: " files") & "</span>" &
      "</div></div><div class=\"commit-actions\">" &
      "<a href=\"" & cHref & "\" class=\"oid-pill\"><code>" & escapeHtml(c.short_oid) & "</code></a>" &
      "<a href=\"" & treeHref & "\" class=\"btn btn-sm\" title=\"Browse tree at this commit\">Tree</a>" &
      "</div></li>")
  h.add("</ul></section>")
  if offset > 0 or view.has_more:
    h.add("<nav class=\"pagination\">")
    if offset > 0:
      let prevOff = max(0, offset - limit)
      let prevHref = escapeHtml(repoBase & "/commits" & buildQuery([
        ("ref", view.ref_name), ("path", view.path),
        ("limit", $limit), ("offset", $prevOff)
      ]))
      h.add("<a class=\"btn btn-sm\" href=\"" & prevHref & "\">Newer</a>")
    if view.has_more:
      let nextOff = offset + limit
      let nextHref = escapeHtml(repoBase & "/commits" & buildQuery([
        ("ref", view.ref_name), ("path", view.path),
        ("limit", $limit), ("offset", $nextOff)
      ]))
      h.add("<a class=\"btn btn-sm\" href=\"" & nextHref & "\">Older</a>")
    h.add("</nav>")
  h

proc statusBadge(status: string): string {.gcsafe.} =
  case status
  of "added": "<span class=\"badge badge-add\">Added</span>"
  of "deleted": "<span class=\"badge badge-del\">Deleted</span>"
  else: "<span class=\"badge badge-mod\">Modified</span>"

proc renderFileDiffList*(repoBase, refForBlob: string,
    files: seq[CommitFileDiffDto], totalAdd, totalDel: int,
    diffMode, unifiedHref, splitHref: string,
    emptyText: string = "No file changes."): string {.gcsafe.} =
  let isSplit = diffMode == "split"
  var h = "<div class=\"diff-toolbar\"><div class=\"diff-summary\">" &
    "<strong>" & $files.len & (if files.len == 1: " file changed" else: " files changed") & "</strong> " &
    "<span class=\"stat-add\">+" & $totalAdd & "</span> " &
    "<span class=\"stat-del\">-" & $totalDel & "</span></div>" &
    "<div class=\"segmented\" role=\"group\" aria-label=\"Diff layout\">" &
    "<a href=\"" & escapeHtml(unifiedHref) & "\" data-diff-toggle=\"unified\" class=\"btn btn-sm" &
    (if not isSplit: " btn-primary" else: "") & "\">Unified</a>" &
    "<a href=\"" & escapeHtml(splitHref) & "\" data-diff-toggle=\"split\" class=\"btn btn-sm" &
    (if isSplit: " btn-primary" else: "") & "\">Split</a></div></div>"

  if files.len == 0:
    h.add("<section class=\"card empty-state\"><p class=\"muted\">" & escapeHtml(emptyText) & "</p></section>")
    return h

  h.add("<section class=\"card diff-toc\"><ul class=\"diff-toc-list\">")
  for idx, f in files:
    h.add("<li>" & statusBadge(f.status) & " <a href=\"#diff-file-" & $idx & "\"><code>" &
      escapeHtml(f.path) & "</code></a> " &
      (if f.binary: "<span class=\"muted\">Binary</span>"
       else: "<span class=\"stat-add\">+" & $f.additions & "</span> <span class=\"stat-del\">-" & $f.deletions & "</span>") &
      "</li>")
  h.add("</ul></section>")

  h.add("<div id=\"diff-container\" data-diff-mode=\"" & (if isSplit: "split" else: "unified") & "\">")
  for idx, f in files:
    h.add("<section class=\"card diff-file-card\" id=\"diff-file-" & $idx & "\">")
    h.add("<div class=\"diff-file-head\"><div class=\"diff-file-title\">" & statusBadge(f.status) &
      " <code>" & escapeHtml(f.path) & "</code></div><div class=\"diff-file-stats\">")
    if f.binary:
      h.add("<span class=\"muted\">Binary</span>")
    else:
      h.add("<span class=\"stat-add\">+" & $f.additions & "</span> <span class=\"stat-del\">-" & $f.deletions & "</span>")
    if f.status != "deleted" and refForBlob.len > 0:
      let blobHref = escapeHtml(repoBase & "/blob" & buildQuery([("ref", refForBlob), ("path", f.path)]))
      h.add(" <a href=\"" & blobHref & "\" class=\"btn btn-sm\">View file</a>")
    h.add("</div></div>")
    if f.binary:
      h.add("<p class=\"muted diff-binary-note\">Binary file changed; diff preview unavailable.</p>")
    else:
      let hunks = parseUnifiedPatch(f.patch)
      if hunks.len == 0:
        h.add("<p class=\"muted diff-binary-note\">No line differences.</p>")
      else:
        let uCls = if isSplit: "diff-view-unified hidden" else: "diff-view-unified"
        let sCls = if isSplit: "diff-view-split" else: "diff-view-split hidden"
        h.add("<div class=\"" & uCls & "\">" & renderUnifiedTable(hunks) & "</div>")
        h.add("<div class=\"" & sCls & "\">" & renderSplitTable(hunks) & "</div>")
    h.add("</section>")
  h.add("</div>")
  h

proc renderCommitDetailSection*(repoBase: string, detail: CommitDetailView,
    diffMode: string): string {.gcsafe.} =
  let commitUrl = repoBase & "/commits/" & encodeUrl(detail.oid, usePlus = false)
  let unifiedHref = commitUrl & "?diff=unified"
  let splitHref = commitUrl & "?diff=split"
  let treeHref = escapeHtml(repoBase & "/tree" & buildQuery([("ref", detail.oid)]))
  let author = if detail.author_name.len > 0: escapeHtml(detail.author_name) else: "unknown"
  let emailPart = if detail.author_email.len > 0: " &lt;" & escapeHtml(detail.author_email) & "&gt;" else: ""

  var h = "<section class=\"card commit-detail-head\"><div class=\"commit-head-top\">" &
    "<div><h1>" & escapeHtml(if detail.subject.len > 0: detail.subject else: "(no message)") & "</h1>"
  if '\n' in detail.message.strip():
    h.add("<pre class=\"commit-body\">" & escapeHtml(detail.message) & "</pre>")
  h.add("</div><a href=\"" & treeHref & "\" class=\"btn btn-sm\">Browse files at commit</a></div>")
  h.add("<div class=\"commit-detail-meta\">" &
    "<span><strong>Author:</strong> " & author & emailPart & "</span>" &
    (if detail.timestamp.len > 0: "<span><strong>Date:</strong> " & escapeHtml(detail.timestamp) & "</span>" else: "") &
    "<span><strong>Commit:</strong> <code id=\"commit-full-oid\">" & escapeHtml(detail.oid) &
    "</code> <button type=\"button\" class=\"btn btn-sm\" data-copy-target=\"commit-full-oid\">Copy</button></span>")
  if detail.parents.len > 0:
    h.add("<span><strong>Parents:</strong> ")
    for idx, p in detail.parents:
      if idx > 0: h.add(" ")
      let pHref = escapeHtml(repoBase & "/commits/" & encodeUrl(p, usePlus = false))
      h.add("<a href=\"" & pHref & "\"><code>" & escapeHtml(shortOid(p)) & "</code></a>")
    h.add("</span>")
  h.add("</div></section>")

  h.add(renderFileDiffList(repoBase, detail.oid, detail.files, detail.additions,
    detail.deletions, diffMode, unifiedHref, splitHref,
    emptyText = "No file changes in this commit."))
  h
