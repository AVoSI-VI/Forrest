import std/options

import auth, middleware, switches
import store/store_iface

proc escapeHtml*(s: string): string {.gcsafe.} =
  result = newStringOfCap(s.len + 16)
  for ch in s:
    case ch
    of '&': result.add("&amp;")
    of '<': result.add("&lt;")
    of '>': result.add("&gt;")
    of '"': result.add("&quot;")
    of '\'': result.add("&#39;")
    else: result.add(ch)

proc activeSwitches*(ctx: AuthContext): SwitchesSnapshot {.gcsafe.} =
  if ctx.switches.siteTitle.len == 0:
    return defaultSwitchesSnapshot()
  ctx.switches

proc renderLayout*(title: string, ctx: AuthContext, bodyHtml: string,
    activeNav: string = "", flashMsg: string = "",
    flashErr: string = "", extraScripts: seq[string] = @[],
    extraStyles: seq[string] = @[]): string {.gcsafe.} =
  let sw = activeSwitches(ctx)
  let safeTitle = escapeHtml(title)
  let safeSite = escapeHtml(sw.siteTitle)
  let revStr = if sw.revision > 0: $sw.revision else: "1"
  var csrfMeta = ""
  var navRight = ""
  if ctx.authenticated and ctx.user.isSome:
    let u = ctx.user.get()
    let safeUser = escapeHtml(u.username)
    let safeCsrf = escapeHtml(ctx.csrfToken)
    csrfMeta = "  <meta name=\"csrf-token\" content=\"" & safeCsrf & "\">\n"
    let newCls = if activeNav == "new": " class=\"active\"" else: ""
    let tokCls = if activeNav == "tokens": " class=\"active\"" else: ""
    let admCls = if activeNav == "admin": " class=\"active\"" else: ""
    let admLink =
      if u.role in ["admin", "moderator"]: "<a href=\"/admin\"" & admCls & ">Admin</a>"
      else: ""
    let newRepoLink =
      if sw.allowUserRepoCreation or u.role == "admin":
        "<a href=\"/new\"" & newCls & ">New Repo</a>"
      else: ""
    navRight = admLink & newRepoLink &
      "<a href=\"/settings/tokens\"" & tokCls & ">Tokens</a>" &
      "<span class=\"nav-user\">" & safeUser &
      (if u.role != "user": " <span class=\"badge badge-role\">" & escapeHtml(u.role) & "</span>" else: "") &
      "</span>" &
      "<form method=\"post\" action=\"/logout\" class=\"inline-form\">" &
      "<input type=\"hidden\" name=\"_csrf\" value=\"" & safeCsrf & "\">" &
      "<button type=\"submit\" class=\"btn btn-ghost btn-sm\">Sign out</button></form>"
  else:
    let loginCls = if activeNav == "login": " class=\"active\"" else: ""
    let regCls = if activeNav == "register": " class=\"active\"" else: ""
    let regLink =
      if sw.allowRegistration:
        "<a href=\"/register\"" & regCls & " class=\"btn btn-primary btn-sm\">Register</a>"
      else: ""
    navRight = "<a href=\"/login\"" & loginCls & ">Sign in</a>" & regLink

  let expCls = if activeNav == "explore": " class=\"active\"" else: ""
  var navLinks = ""
  if sw.exploreEnabled:
    navLinks.add("<a href=\"/explore\"" & expCls & ">Explore</a>")
  if sw.helpUrl.len > 0:
    navLinks.add("<a href=\"" & escapeHtml(sw.helpUrl) & "\" rel=\"noopener noreferrer\">Help</a>")

  let brandBadge =
    if sw.navbarBadge.len > 0:
      " <span class=\"badge badge-role brand-badge\">" & escapeHtml(sw.navbarBadge) & "</span>"
    else: ""

  var bannerHtml = ""
  if sw.announcementEnabled and sw.announcementText.len > 0:
    let lvl = escapeHtml(sw.announcementLevel)
    bannerHtml = "  <div class=\"site-banner site-banner-" & lvl &
      "\" role=\"region\" aria-label=\"Announcement\"><div class=\"container\">" &
      escapeHtml(sw.announcementText) & "</div></div>\n"

  var alerts = ""
  if flashMsg.len > 0:
    alerts.add("<div class=\"alert alert-success\" role=\"status\">" & escapeHtml(flashMsg) & "</div>")
  if flashErr.len > 0:
    alerts.add("<div class=\"alert alert-danger\" role=\"alert\">" & escapeHtml(flashErr) & "</div>")

  var styleTags = "  <link rel=\"stylesheet\" href=\"/assets/css/base.css\">\n" &
    "  <link rel=\"stylesheet\" href=\"/assets/switches.css?v=" & revStr & "\">\n"
  for st in extraStyles:
    styleTags.add("  <link rel=\"stylesheet\" href=\"" & escapeHtml(st) & "\">\n")

  var scriptTags = "  <script src=\"/assets/js/app.js\" defer></script>\n"
  for s in extraScripts:
    scriptTags.add("  <script src=\"" & escapeHtml(s) & "\" defer></script>\n")

  let footHelp =
    if sw.helpUrl.len > 0:
      " &middot; <a href=\"" & escapeHtml(sw.helpUrl) & "\" rel=\"noopener noreferrer\">Help</a>"
    else: ""

  "<!DOCTYPE html>\n<html lang=\"en\" data-theme=\"" & escapeHtml(sw.colorScheme) &
  "\" data-density=\"" & escapeHtml(sw.density) & "\">\n<head>\n" &
  "  <meta charset=\"utf-8\">\n" &
  "  <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" &
  csrfMeta &
  "  <title>" & safeTitle & " - " & safeSite & "</title>\n" &
  styleTags &
  "</head>\n<body>\n" &
  "  <header class=\"site-header\">\n" &
  "    <div class=\"container header-inner\">\n" &
  "      <div class=\"header-left\">\n" &
  "        <a href=\"/\" class=\"brand\">" & safeSite & brandBadge & "</a>\n" &
  "        <nav class=\"nav-links\">" & navLinks & "</nav>\n" &
  "      </div>\n" &
  "      <nav class=\"header-right\">" & navRight & "</nav>\n" &
  "    </div>\n" &
  "  </header>\n" &
  bannerHtml &
  "  <main class=\"container main-content\">\n" &
  alerts & bodyHtml &
  "\n  </main>\n" &
  "  <footer class=\"site-footer\"><div class=\"container\">" & escapeHtml(sw.footerText) & footHelp & "</div></footer>\n" &
  scriptTags &
  "</body>\n</html>\n"

proc renderHomeLandingPage*(ctx: AuthContext): string {.gcsafe.} =
  let sw = activeSwitches(ctx)
  let heading = if sw.heroHeading.len > 0: sw.heroHeading else: sw.siteTitle
  var h = "<section class=\"card\"><h1>" & escapeHtml(heading) & "</h1>"
  if sw.heroSubtitle.len > 0:
    h.add("<p class=\"muted\">" & escapeHtml(sw.heroSubtitle) & "</p>")
  if ctx.authenticated:
    if sw.allowUserRepoCreation or isSiteAdmin(ctx.user):
      h.add("<p><a href=\"/new\" class=\"btn btn-primary\">New repository</a></p>")
  else:
    h.add("<p><a href=\"/login\" class=\"btn btn-primary\">Sign in</a></p>")
  h.add("</section>")
  renderLayout("Home", ctx, h)

proc renderExplorePage*(ctx: AuthContext, repos: seq[RepoRecord], total: int64,
    q: string, page: int, perPage: int): string {.gcsafe.} =
  let sw = activeSwitches(ctx)
  let heading = if sw.heroHeading.len > 0: sw.heroHeading else: "Repositories"
  let subHtml =
    if sw.heroSubtitle.len > 0:
      "<p class=\"hero-sub muted\">" & escapeHtml(sw.heroSubtitle) & "</p>"
    else: ""
  var h = "<section class=\"page-head\"><div><h1>" & escapeHtml(heading) & "</h1>" & subHtml &
    "<p class=\"muted\">" & $total & " visible repositories</p></div>"
  if ctx.authenticated and (sw.allowUserRepoCreation or isSiteAdmin(ctx.user)):
    h.add("<a href=\"/new\" class=\"btn btn-primary\">New repository</a>")
  h.add("</section>")
  h.add("<form method=\"get\" action=\"/explore\" class=\"search-bar\">" &
    "<input type=\"search\" name=\"q\" value=\"" & escapeHtml(q) &
    "\" placeholder=\"Filter repositories by name, owner, or description...\">" &
    "<button type=\"submit\" class=\"btn\">Search</button></form>")
  if repos.len == 0:
    h.add("<div class=\"card empty-state\"><p>No repositories match your view yet.</p></div>")
  else:
    h.add("<div class=\"repo-list\">")
    for r in repos:
      let vis = if r.isPrivate: "<span class=\"badge badge-private\">Private</span>"
                else: "<span class=\"badge badge-public\">Public</span>"
      let archBadge = if r.isArchived: " <span class=\"badge badge-locked\">Archived</span>" else: ""
      let quarBadge = if r.isQuarantined: " <span class=\"badge badge-closed\">Quarantined</span>" else: ""
      let path = "/" & escapeHtml(r.ownerName) & "/" & escapeHtml(r.name)
      h.add("<article class=\"card repo-card\"><div class=\"repo-card-head\">" &
        "<a href=\"" & path & "\" class=\"repo-title\">" & escapeHtml(r.ownerName) &
        " / <strong>" & escapeHtml(r.name) & "</strong></a>" & vis & archBadge & quarBadge & "</div>")
      if r.description.len > 0:
        h.add("<p class=\"repo-desc\">" & escapeHtml(r.description) & "</p>")
      h.add("<div class=\"repo-meta\"><span>Branch: <code>" &
        escapeHtml(r.defaultBranch) & "</code></span><span>Updated " &
        escapeHtml(r.updatedAt) & "</span></div></article>")
    h.add("</div>")
  let totalPages = int((total + perPage - 1) div perPage)
  if totalPages > 1:
    h.add("<nav class=\"pagination\">")
    if page > 1:
      h.add("<a class=\"btn btn-sm\" href=\"/explore?q=" & escapeHtml(q) & "&page=" & $(page - 1) & "\">Previous</a>")
    h.add("<span class=\"muted\">Page " & $page & " of " & $totalPages & "</span>")
    if page < totalPages:
      h.add("<a class=\"btn btn-sm\" href=\"/explore?q=" & escapeHtml(q) & "&page=" & $(page + 1) & "\">Next</a>")
    h.add("</nav>")
  renderLayout("Explore", ctx, h, activeNav = "explore")

proc renderLoginPage*(ctx: AuthContext, usernameOrEmail: string = "",
    errorMsg: string = ""): string {.gcsafe.} =
  let sw = activeSwitches(ctx)
  let regFoot =
    if sw.allowRegistration:
      "<p class=\"muted form-foot\">No account yet? <a href=\"/register\">Register</a></p>"
    else: ""
  let h = "<section class=\"auth-card card\"><h1>Sign in to " & escapeHtml(sw.siteTitle) & "</h1>" &
    "<form method=\"post\" action=\"/login\" class=\"stack-form\">" &
    "<label>Username or email<input type=\"text\" name=\"username_or_email\" required autocomplete=\"username\" value=\"" &
    escapeHtml(usernameOrEmail) & "\"></label>" &
    "<label>Password<input type=\"password\" name=\"password\" required autocomplete=\"current-password\"></label>" &
    "<button type=\"submit\" class=\"btn btn-primary\">Sign in</button></form>" &
    regFoot & "</section>"
  renderLayout("Sign in", ctx, h, activeNav = "login", flashErr = errorMsg)

proc renderRegisterPage*(ctx: AuthContext, username: string = "", email: string = "",
    errorMsg: string = ""): string {.gcsafe.} =
  let h = "<section class=\"auth-card card\"><h1>Create an account</h1>" &
    "<form method=\"post\" action=\"/register\" class=\"stack-form\">" &
    "<label>Username<input type=\"text\" name=\"username\" required maxlength=\"39\" autocomplete=\"username\" value=\"" &
    escapeHtml(username) & "\"></label>" &
    "<label>Email<input type=\"email\" name=\"email\" required maxlength=\"254\" autocomplete=\"email\" value=\"" &
    escapeHtml(email) & "\"></label>" &
    "<label>Password (10+ characters)<input type=\"password\" name=\"password\" required minlength=\"10\" maxlength=\"256\" autocomplete=\"new-password\"></label>" &
    "<button type=\"submit\" class=\"btn btn-primary\">Create account</button></form>" &
    "<p class=\"muted form-foot\">Already registered? <a href=\"/login\">Sign in</a></p></section>"
  renderLayout("Register", ctx, h, activeNav = "register", flashErr = errorMsg)

proc renderTokensPage*(ctx: AuthContext, tokens: seq[ApiTokenRecord],
    createdToken: string = "", flashMsg: string = "",
    flashErr: string = ""): string {.gcsafe.} =
  let csrf = escapeHtml(ctx.csrfToken)
  var h = "<section class=\"page-head\"><div><h1>Personal Access Tokens</h1>" &
    "<p class=\"muted\">Use <code>Authorization: Bearer fpat_...</code> for CLI sync and API access.</p></div></section>"
  if createdToken.len > 0:
    h.add("<div class=\"card token-reveal\"><strong>Copy your new token now &mdash; it will not be shown again:</strong>" &
      "<div class=\"copy-row\"><code id=\"new-pat-value\">" & escapeHtml(createdToken) & "</code>" &
      "<button type=\"button\" class=\"btn btn-sm\" data-copy-target=\"new-pat-value\">Copy</button></div></div>")
  h.add("<section class=\"card\"><h2>Generate token</h2>" &
    "<form method=\"post\" action=\"/settings/tokens\" class=\"stack-form\">" &
    "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
    "<label>Token name<input type=\"text\" name=\"name\" required maxlength=\"80\" placeholder=\"e.g. workstation-cli\"></label>" &
    "<label>Scopes (comma-separated: repo:read, repo:write)<input type=\"text\" name=\"scopes\" value=\"repo:read,repo:write\"></label>" &
    "<label>Expires in days (0 for no expiry)<input type=\"number\" name=\"expires_days\" value=\"90\" min=\"0\" max=\"3650\"></label>" &
    "<button type=\"submit\" class=\"btn btn-primary\">Create token</button></form></section>")
  h.add("<section class=\"card\"><h2>Active tokens</h2>")
  if tokens.len == 0:
    h.add("<p class=\"muted\">No personal access tokens created yet.</p>")
  else:
    h.add("<table class=\"data-table\"><thead><tr><th>Name</th><th>Scopes</th><th>Last used</th><th>Expires</th><th></th></tr></thead><tbody>")
    for tok in tokens:
      let lastUsed = if tok.lastUsedAt.len > 0: escapeHtml(tok.lastUsedAt) else: "Never"
      let exp = if tok.expiresAt.len > 0: escapeHtml(tok.expiresAt) else: "Never"
      h.add("<tr><td>" & escapeHtml(tok.name) & "</td><td><code>" & escapeHtml(tok.scopes) &
        "</code></td><td>" & lastUsed & "</td><td>" & exp & "</td><td>" &
        "<form method=\"post\" action=\"/settings/tokens/" & $tok.id & "/delete\" data-confirm=\"Revoke this token?\">" &
        "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
        "<button type=\"submit\" class=\"btn btn-danger btn-sm\">Revoke</button></form></td></tr>")
    h.add("</tbody></table>")
  h.add("</section>")
  renderLayout("Personal Access Tokens", ctx, h, activeNav = "tokens",
    flashMsg = flashMsg, flashErr = flashErr)

proc renderNewRepoPage*(ctx: AuthContext, name: string = "", desc: string = "",
    isPriv: bool = false, errorMsg: string = ""): string {.gcsafe.} =
  let sw = activeSwitches(ctx)
  let csrf = escapeHtml(ctx.csrfToken)
  let checked = if isPriv: " checked" else: ""
  let privRow =
    if sw.allowPrivateRepos:
      "<label class=\"checkbox-row\"><input type=\"checkbox\" name=\"is_private\" value=\"1\"" &
      checked & "> Private repository</label>"
    else: ""
  let h = "<section class=\"card auth-card\"><h1>Create a new repository</h1>" &
    "<form method=\"post\" action=\"/new\" class=\"stack-form\">" &
    "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
    "<label>Repository name<input type=\"text\" name=\"name\" required maxlength=\"39\" value=\"" &
    escapeHtml(name) & "\"></label>" &
    "<label>Description<textarea name=\"description\" rows=\"3\" maxlength=\"500\">" &
    escapeHtml(desc) & "</textarea></label>" & privRow &
    "<button type=\"submit\" class=\"btn btn-primary\">Create repository</button></form></section>"
  renderLayout("New repository", ctx, h, activeNav = "new", flashErr = errorMsg)

proc renderRepoSettingsPage*(ctx: AuthContext, repo: RepoRecord,
    collabs: seq[CollaboratorRecord], flashMsg: string = "",
    flashErr: string = ""): string {.gcsafe.} =
  let sw = activeSwitches(ctx)
  let ownerEsc = escapeHtml(repo.ownerName)
  let nameEsc = escapeHtml(repo.name)
  let baseUrl = "/" & ownerEsc & "/" & nameEsc
  let csrf = escapeHtml(ctx.csrfToken)
  let checked = if repo.isPrivate: " checked" else: ""
  let privRow =
    if sw.allowPrivateRepos or repo.isPrivate:
      "<label class=\"checkbox-row\"><input type=\"checkbox\" name=\"is_private\" value=\"1\"" &
      checked & "> Private repository</label>"
    else:
      "<p class=\"muted\">Private repositories are currently disabled by site switches.</p>"
  var h = "<section class=\"page-head\"><div><h1>Settings &mdash; " & ownerEsc & " / " & nameEsc & "</h1></div>" &
    "<a href=\"" & baseUrl & "\" class=\"btn\">Back to repo</a></section>"
  h.add("<section class=\"card\"><h2>General</h2>" &
    "<form method=\"post\" action=\"" & baseUrl & "/settings\" class=\"stack-form\">" &
    "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
    "<label>Description<textarea name=\"description\" rows=\"3\" maxlength=\"500\">" &
    escapeHtml(repo.description) & "</textarea></label>" &
    "<label>Default branch<input type=\"text\" name=\"default_branch\" required value=\"" &
    escapeHtml(repo.defaultBranch) & "\"></label>" & privRow &
    "<button type=\"submit\" class=\"btn btn-primary\">Save changes</button></form></section>")
  h.add("<section class=\"card\"><h2>Collaborators</h2>" &
    "<form method=\"post\" action=\"" & baseUrl & "/settings/collaborators\" class=\"inline-add-form\">" &
    "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
    "<input type=\"text\" name=\"username\" required placeholder=\"Username\">" &
    "<select name=\"permission\"><option value=\"read\">read</option><option value=\"write\">write</option><option value=\"admin\">admin</option></select>" &
    "<button type=\"submit\" class=\"btn\">Add / update</button></form>")
  if collabs.len == 0:
    h.add("<p class=\"muted\">No collaborators added yet.</p>")
  else:
    h.add("<table class=\"data-table\"><thead><tr><th>User</th><th>Permission</th><th>Added</th><th></th></tr></thead><tbody>")
    for c in collabs:
      h.add("<tr><td>" & escapeHtml(c.username) & "</td><td><code>" & escapeHtml(c.permission) &
        "</code></td><td>" & escapeHtml(c.addedAt) & "</td><td>" &
        "<form method=\"post\" action=\"" & baseUrl & "/settings/collaborators/" & escapeHtml(c.username) & "/delete\">" &
        "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
        "<button type=\"submit\" class=\"btn btn-danger btn-sm\">Remove</button></form></td></tr>")
    h.add("</tbody></table>")
  h.add("</section>")
  h.add("<section class=\"card danger-zone\"><h2>Danger zone</h2>" &
    "<p class=\"muted\">Deleting a repository removes its metadata and bare <code>.Forrest</code> storage permanently.</p>" &
    "<form method=\"post\" action=\"" & baseUrl & "/settings/delete\" data-confirm=\"Permanently delete this repository?\">" &
    "<input type=\"hidden\" name=\"_csrf\" value=\"" & csrf & "\">" &
    "<button type=\"submit\" class=\"btn btn-danger\">Delete repository</button></form></section>")
  renderLayout("Settings - " & repo.ownerName & "/" & repo.name, ctx, h,
    flashMsg = flashMsg, flashErr = flashErr)
