import std/[json, strutils, tables]

type
  SwitchKind* = enum
    swString = "string"
    swBool = "bool"
    swInt = "int"
    swColor = "color"
    swFont = "font"
    swEnum = "enum"

  SwitchDef* = object
    key*: string
    category*: string
    label*: string
    description*: string
    kind*: SwitchKind
    defaultStr*: string
    defaultBool*: bool
    defaultInt*: int
    cssVar*: string
    options*: seq[string]
    minVal*: int
    maxVal*: int
    maxLen*: int
    isUrl*: bool
    nonEmpty*: bool

  SwitchesSnapshot* = object
    revision*: uint64
    # branding.*
    siteTitle*: string
    navbarBadge*: string
    heroHeading*: string
    heroSubtitle*: string
    announcementEnabled*: bool
    announcementLevel*: string
    announcementText*: string
    footerText*: string
    helpUrl*: string
    # theme.*
    colorScheme*: string
    bgPrimary*: string
    bgSurface*: string
    textPrimary*: string
    textMuted*: string
    accentColor*: string
    borderColor*: string
    dangerColor*: string
    successColor*: string
    fontSans*: string
    fontMono*: string
    radiusPx*: int
    containerMaxPx*: int
    density*: string
    # features.*
    allowRegistration*: bool
    allowAnonymousRead*: bool
    allowUserRepoCreation*: bool
    allowPrivateRepos*: bool
    exploreEnabled*: bool
    issuesEnabled*: bool
    pullsEnabled*: bool
    enableCodeSearch*: bool
    allowRawDownload*: bool
    showOidTimeline*: bool
    showCommitEmails*: bool
    # ui.*
    diffStyle*: string
    repoPageSize*: int
    commitPageSize*: int
    readmeAutoRender*: bool
    showCloneHelper*: bool

const
  SwitchCategories* = ["branding", "theme", "features", "ui"]
  MaxSwitchStringLen* = 500
  DefaultFontSans* = "system-ui, -apple-system, BlinkMacSystemFont, \"Segoe UI\", Roboto, sans-serif"
  DefaultFontMono* = "ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace"

proc allSwitchDefs*(): seq[SwitchDef] {.gcsafe.} =
  @[
    # branding.*
    SwitchDef(key: "branding.site_title", category: "branding", label: "Site title",
      description: "Primary site title shown in the navbar and browser title.",
      kind: swString, defaultStr: "Forrest", maxLen: 100, nonEmpty: true),
    SwitchDef(key: "branding.navbar_badge", category: "branding", label: "Navbar badge",
      description: "Optional short badge displayed beside the brand title (e.g. BETA, INTERNAL).",
      kind: swString, defaultStr: "", maxLen: 40),
    SwitchDef(key: "branding.hero_heading", category: "branding", label: "Hero heading",
      description: "Heading shown at the top of the home and explore pages.",
      kind: swString, defaultStr: "Repositories", maxLen: 120),
    SwitchDef(key: "branding.hero_subtitle", category: "branding", label: "Hero subtitle",
      description: "Optional subtitle shown beneath the hero heading.",
      kind: swString, defaultStr: "Per-file object version control and collaboration hub.", maxLen: 300),
    SwitchDef(key: "branding.announcement_enabled", category: "branding", label: "Announcement banner",
      description: "Show a site-wide announcement banner below the header.",
      kind: swBool, defaultBool: false),
    SwitchDef(key: "branding.announcement_level", category: "branding", label: "Announcement level",
      description: "Visual severity style for the site-wide announcement banner.",
      kind: swEnum, defaultStr: "info", options: @["info", "warning", "danger", "success"]),
    SwitchDef(key: "branding.announcement_text", category: "branding", label: "Announcement text",
      description: "Plain text message displayed inside the announcement banner.",
      kind: swString, defaultStr: "", maxLen: 500),
    SwitchDef(key: "branding.footer_text", category: "branding", label: "Footer text",
      description: "Text rendered in the site footer across all pages.",
      kind: swString, defaultStr: "Forrest — Per-file object version control", maxLen: 300),
    SwitchDef(key: "branding.help_url", category: "branding", label: "Help URL",
      description: "Optional documentation or support URL (http://, https://, or /path).",
      kind: swString, defaultStr: "", maxLen: 500, isUrl: true),

    # theme.*
    SwitchDef(key: "theme.color_scheme", category: "theme", label: "Color scheme",
      description: "Base light or dark color scheme for the interface.",
      kind: swEnum, defaultStr: "dark", options: @["dark", "light"]),
    SwitchDef(key: "theme.bg_primary", category: "theme", label: "Primary background",
      description: "Page background color (--bg-primary).",
      kind: swColor, defaultStr: "#0f1419", cssVar: "--bg-primary"),
    SwitchDef(key: "theme.bg_surface", category: "theme", label: "Surface background",
      description: "Card, header, and panel background color (--bg-surface).",
      kind: swColor, defaultStr: "#171f27", cssVar: "--bg-surface"),
    SwitchDef(key: "theme.text_primary", category: "theme", label: "Primary text",
      description: "Main body and heading text color (--text-primary).",
      kind: swColor, defaultStr: "#e6edf3", cssVar: "--text-primary"),
    SwitchDef(key: "theme.text_muted", category: "theme", label: "Muted text",
      description: "Secondary metadata and caption color (--text-muted).",
      kind: swColor, defaultStr: "#8b98a5", cssVar: "--text-muted"),
    SwitchDef(key: "theme.accent_color", category: "theme", label: "Accent color",
      description: "Links, active tabs, and primary button fill (--accent-color).",
      kind: swColor, defaultStr: "#3fb950", cssVar: "--accent-color"),
    SwitchDef(key: "theme.border_color", category: "theme", label: "Border color",
      description: "Card, table, and divider border color (--border-color).",
      kind: swColor, defaultStr: "#2d3845", cssVar: "--border-color"),
    SwitchDef(key: "theme.danger_color", category: "theme", label: "Danger color",
      description: "Destructive action and error indicator color (--danger-color).",
      kind: swColor, defaultStr: "#f85149", cssVar: "--danger-color"),
    SwitchDef(key: "theme.success_color", category: "theme", label: "Success color",
      description: "Positive status and diff addition color (--success-color).",
      kind: swColor, defaultStr: "#3fb950", cssVar: "--success-color"),
    SwitchDef(key: "theme.font_sans", category: "theme", label: "Sans-serif font stack",
      description: "UI body font-family stack (--font-sans).",
      kind: swFont, defaultStr: DefaultFontSans, cssVar: "--font-sans", maxLen: 200),
    SwitchDef(key: "theme.font_mono", category: "theme", label: "Monospace font stack",
      description: "Code, OID, and diff font-family stack (--font-mono).",
      kind: swFont, defaultStr: DefaultFontMono, cssVar: "--font-mono", maxLen: 200),
    SwitchDef(key: "theme.radius_px", category: "theme", label: "Border radius (px)",
      description: "Corner radius for cards and panels in pixels (--radius-px).",
      kind: swInt, defaultInt: 8, cssVar: "--radius-px", minVal: 0, maxVal: 24),
    SwitchDef(key: "theme.container_max_px", category: "theme", label: "Max container width (px)",
      description: "Maximum content container width in pixels (--container-max-px).",
      kind: swInt, defaultInt: 1080, cssVar: "--container-max-px", minVal: 720, maxVal: 1920),
    SwitchDef(key: "theme.density", category: "theme", label: "Layout density",
      description: "Comfortable spacing or compact high-density layout.",
      kind: swEnum, defaultStr: "comfortable", options: @["comfortable", "compact"]),

    # features.*
    SwitchDef(key: "features.allow_registration", category: "features", label: "Allow registration",
      description: "Allow new users to create accounts via /register and /api/v1/auth/register.",
      kind: swBool, defaultBool: true),
    SwitchDef(key: "features.allow_anonymous_read", category: "features", label: "Allow anonymous read",
      description: "Allow unauthenticated visitors to browse public repositories and APIs.",
      kind: swBool, defaultBool: true),
    SwitchDef(key: "features.allow_user_repo_creation", category: "features", label: "Allow user repo creation",
      description: "Allow non-admin users to create new repositories.",
      kind: swBool, defaultBool: true),
    SwitchDef(key: "features.allow_private_repos", category: "features", label: "Allow private repositories",
      description: "Allow creating private repositories or changing a public repo to private.",
      kind: swBool, defaultBool: true),
    SwitchDef(key: "features.explore_enabled", category: "features", label: "Enable Explore page",
      description: "Expose the /explore directory and navbar link.",
      kind: swBool, defaultBool: true),
    SwitchDef(key: "features.issues_enabled", category: "features", label: "Enable Issues",
      description: "Show repository Issues tabs and enable /issues routes.",
      kind: swBool, defaultBool: true),
    SwitchDef(key: "features.pulls_enabled", category: "features", label: "Enable Pull Requests",
      description: "Show Pull Requests tabs and enable /pulls and /compare routes.",
      kind: swBool, defaultBool: true),
    SwitchDef(key: "features.enable_code_search", category: "features", label: "Enable code search",
      description: "Show repository search controls and enable /search and /grep endpoints.",
      kind: swBool, defaultBool: true),
    SwitchDef(key: "features.allow_raw_download", category: "features", label: "Allow raw downloads",
      description: "Show Raw links and enable /raw blob download endpoints.",
      kind: swBool, defaultBool: true),
    SwitchDef(key: "features.show_oid_timeline", category: "features", label: "Show per-file OID timeline",
      description: "Display Forrest's per-file OID revision counts and history tab.",
      kind: swBool, defaultBool: true),
    SwitchDef(key: "features.show_commit_emails", category: "features", label: "Show commit author emails",
      description: "Display commit author email addresses in web views and commit/blame APIs.",
      kind: swBool, defaultBool: true),

    # ui.*
    SwitchDef(key: "ui.diff_style", category: "ui", label: "Default diff layout",
      description: "Default diff rendering mode on commits and pull requests.",
      kind: swEnum, defaultStr: "unified", options: @["unified", "split"]),
    SwitchDef(key: "ui.repo_page_size", category: "ui", label: "Repositories per page",
      description: "Default page size for Explore and repository list API.",
      kind: swInt, defaultInt: 20, minVal: 5, maxVal: 100),
    SwitchDef(key: "ui.commit_page_size", category: "ui", label: "Commits per page",
      description: "Default commit history page size.",
      kind: swInt, defaultInt: 30, minVal: 5, maxVal: 100),
    SwitchDef(key: "ui.readme_auto_render", category: "ui", label: "Auto-render README",
      description: "Render README files automatically beneath repository file trees.",
      kind: swBool, defaultBool: true),
    SwitchDef(key: "ui.show_clone_helper", category: "ui", label: "Show clone URL helper",
      description: "Display the clone URL copy box and CLI push hints on repository pages.",
      kind: swBool, defaultBool: true)
  ]

proc findSwitchDef*(key: string): tuple[found: bool, def: SwitchDef] {.gcsafe.} =
  for d in allSwitchDefs():
    if d.key == key:
      return (true, d)
  (false, SwitchDef())

proc defaultJsonNode*(def: SwitchDef): JsonNode {.gcsafe.} =
  case def.kind
  of swBool: newJBool(def.defaultBool)
  of swInt: newJInt(def.defaultInt)
  of swString, swColor, swFont, swEnum: newJString(def.defaultStr)

proc isValidSwitchKey*(key: string): bool {.gcsafe.} =
  let dot = key.find('.')
  if dot <= 0 or dot >= key.len - 1:
    return false
  if key.find('.', dot + 1) >= 0:
    return false
  for i, ch in key:
    if i == dot: continue
    if ch notin {'a' .. 'z', '0' .. '9', '_'}:
      return false
  true

proc hasControlChar(s: string): bool {.gcsafe.} =
  for ch in s:
    if ord(ch) < 32 or ord(ch) == 127:
      return true
  false

proc isValidCssColor*(raw: string): bool {.gcsafe.} =
  let s = raw.strip()
  if s.len == 7 and s[0] == '#':
    for i in 1 .. 6:
      if s[i] notin HexDigits:
        return false
    return true
  let low = s.toLowerAscii
  if low.startsWith("rgb(") and low.endsWith(")"):
    let inner = s[4 .. ^2]
    let parts = inner.split(',')
    if parts.len != 3:
      return false
    for p in parts:
      let t = p.strip()
      if t.len == 0 or t.len > 3:
        return false
      for ch in t:
        if ch notin {'0' .. '9'}:
          return false
      try:
        let v = parseInt(t)
        if v < 0 or v > 255:
          return false
      except ValueError:
        return false
    return true
  false

proc isValidFontFamily*(raw: string): bool {.gcsafe.} =
  let s = raw.strip()
  if s.len == 0 or s.len > 200 or hasControlChar(s):
    return false
  let low = s.toLowerAscii
  if "url(" in low or "expression(" in low or "/*" in low or "*/" in low:
    return false
  for ch in s:
    if ch in {';', '{', '}', '\\', '<', '>', '@'}:
      return false
    if ch notin {'a' .. 'z', 'A' .. 'Z', '0' .. '9', ' ', ',', '-', '_', '"', '\''}:
      return false
  true

proc isValidHelpUrl*(raw: string): bool {.gcsafe.} =
  let s = raw.strip()
  if s.len == 0:
    return true
  if s.len > MaxSwitchStringLen or hasControlChar(s):
    return false
  for ch in s:
    if ch in {' ', '\t', '\r', '\n', '"', '\'', '<', '>'}:
      return false
  let low = s.toLowerAscii
  if low.startsWith("https://") or low.startsWith("http://"):
    return true
  s.startsWith("/") and not s.startsWith("//")

proc validateSwitchValue*(def: SwitchDef,
    val: JsonNode): tuple[ok: bool, normalized: JsonNode, errMsg: string] {.gcsafe.} =
  if val.isNil:
    return (false, newJNull(), "missing value for " & def.key)
  case def.kind
  of swBool:
    if val.kind != JBool:
      return (false, newJNull(), def.key & " must be a boolean")
    return (true, newJBool(val.getBool()), "")
  of swInt:
    if val.kind != JInt:
      return (false, newJNull(), def.key & " must be an integer")
    let n = val.getBiggestInt()
    if n < def.minVal.int64 or n > def.maxVal.int64:
      return (false, newJNull(), def.key & " must be between " & $def.minVal & " and " & $def.maxVal)
    return (true, newJInt(n), "")
  of swEnum:
    if val.kind != JString:
      return (false, newJNull(), def.key & " must be a string")
    let s = val.getStr().strip()
    if s notin def.options:
      return (false, newJNull(), def.key & " must be one of: " & def.options.join(", "))
    return (true, newJString(s), "")
  of swColor:
    if val.kind != JString:
      return (false, newJNull(), def.key & " must be a CSS color string")
    let s = val.getStr().strip()
    if not isValidCssColor(s):
      return (false, newJNull(), def.key & " must be #RRGGBB or rgb(r, g, b)")
    return (true, newJString(s), "")
  of swFont:
    if val.kind != JString:
      return (false, newJNull(), def.key & " must be a font-family string")
    let s = val.getStr().strip()
    if not isValidFontFamily(s):
      return (false, newJNull(), def.key & " contains disallowed font-family syntax")
    return (true, newJString(s), "")
  of swString:
    if val.kind != JString:
      return (false, newJNull(), def.key & " must be a string")
    let s = val.getStr()
    let maxCap = if def.maxLen > 0: min(def.maxLen, MaxSwitchStringLen) else: MaxSwitchStringLen
    if s.len > maxCap:
      return (false, newJNull(), def.key & " must be <= " & $maxCap & " characters")
    if hasControlChar(s):
      return (false, newJNull(), def.key & " cannot contain control characters")
    if def.nonEmpty and s.strip().len == 0:
      return (false, newJNull(), def.key & " cannot be empty")
    if def.isUrl and not isValidHelpUrl(s):
      return (false, newJNull(), def.key & " must be empty or a valid http(s):// or / URL")
    return (true, newJString(s), "")

proc defaultSwitchesSnapshot*(): SwitchesSnapshot {.gcsafe.} =
  SwitchesSnapshot(
    revision: 1,
    siteTitle: "Forrest",
    navbarBadge: "",
    heroHeading: "Repositories",
    heroSubtitle: "Per-file object version control and collaboration hub.",
    announcementEnabled: false,
    announcementLevel: "info",
    announcementText: "",
    footerText: "Forrest — Per-file object version control",
    helpUrl: "",
    colorScheme: "dark",
    bgPrimary: "#0f1419",
    bgSurface: "#171f27",
    textPrimary: "#e6edf3",
    textMuted: "#8b98a5",
    accentColor: "#3fb950",
    borderColor: "#2d3845",
    dangerColor: "#f85149",
    successColor: "#3fb950",
    fontSans: DefaultFontSans,
    fontMono: DefaultFontMono,
    radiusPx: 8,
    containerMaxPx: 1080,
    density: "comfortable",
    allowRegistration: true,
    allowAnonymousRead: true,
    allowUserRepoCreation: true,
    allowPrivateRepos: true,
    exploreEnabled: true,
    issuesEnabled: true,
    pullsEnabled: true,
    enableCodeSearch: true,
    allowRawDownload: true,
    showOidTimeline: true,
    showCommitEmails: true,
    diffStyle: "unified",
    repoPageSize: 20,
    commitPageSize: 30,
    readmeAutoRender: true,
    showCloneHelper: true
  )

proc applyParsedSwitch*(snap: var SwitchesSnapshot, key: string, node: JsonNode) {.gcsafe.} =
  case key
  of "branding.site_title": snap.siteTitle = node.getStr()
  of "branding.navbar_badge": snap.navbarBadge = node.getStr()
  of "branding.hero_heading": snap.heroHeading = node.getStr()
  of "branding.hero_subtitle": snap.heroSubtitle = node.getStr()
  of "branding.announcement_enabled": snap.announcementEnabled = node.getBool()
  of "branding.announcement_level": snap.announcementLevel = node.getStr()
  of "branding.announcement_text": snap.announcementText = node.getStr()
  of "branding.footer_text": snap.footerText = node.getStr()
  of "branding.help_url": snap.helpUrl = node.getStr()
  of "theme.color_scheme": snap.colorScheme = node.getStr()
  of "theme.bg_primary": snap.bgPrimary = node.getStr()
  of "theme.bg_surface": snap.bgSurface = node.getStr()
  of "theme.text_primary": snap.textPrimary = node.getStr()
  of "theme.text_muted": snap.textMuted = node.getStr()
  of "theme.accent_color": snap.accentColor = node.getStr()
  of "theme.border_color": snap.borderColor = node.getStr()
  of "theme.danger_color": snap.dangerColor = node.getStr()
  of "theme.success_color": snap.successColor = node.getStr()
  of "theme.font_sans": snap.fontSans = node.getStr()
  of "theme.font_mono": snap.fontMono = node.getStr()
  of "theme.radius_px": snap.radiusPx = node.getInt()
  of "theme.container_max_px": snap.containerMaxPx = node.getInt()
  of "theme.density": snap.density = node.getStr()
  of "features.allow_registration": snap.allowRegistration = node.getBool()
  of "features.allow_anonymous_read": snap.allowAnonymousRead = node.getBool()
  of "features.allow_user_repo_creation": snap.allowUserRepoCreation = node.getBool()
  of "features.allow_private_repos": snap.allowPrivateRepos = node.getBool()
  of "features.explore_enabled": snap.exploreEnabled = node.getBool()
  of "features.issues_enabled": snap.issuesEnabled = node.getBool()
  of "features.pulls_enabled": snap.pullsEnabled = node.getBool()
  of "features.enable_code_search": snap.enableCodeSearch = node.getBool()
  of "features.allow_raw_download": snap.allowRawDownload = node.getBool()
  of "features.show_oid_timeline": snap.showOidTimeline = node.getBool()
  of "features.show_commit_emails": snap.showCommitEmails = node.getBool()
  of "ui.diff_style": snap.diffStyle = node.getStr()
  of "ui.repo_page_size": snap.repoPageSize = node.getInt()
  of "ui.commit_page_size": snap.commitPageSize = node.getInt()
  of "ui.readme_auto_render": snap.readmeAutoRender = node.getBool()
  of "ui.show_clone_helper": snap.showCloneHelper = node.getBool()
  else: discard

proc renderSwitchesCss*(snap: SwitchesSnapshot,
    modifiedKeys: Table[string, bool]): string {.gcsafe.} =
  let isLight = snap.colorScheme == "light"
  proc pickColor(key, cur, lightFallback: string): string =
    if isLight and not modifiedKeys.getOrDefault(key, false): lightFallback else: cur

  let bgPrimary = pickColor("theme.bg_primary", snap.bgPrimary, "#f6f8fa")
  let bgSurface = pickColor("theme.bg_surface", snap.bgSurface, "#ffffff")
  let bgElevated = if isLight: "#eef1f4" else: "#1f2a35"
  let textPrimary = pickColor("theme.text_primary", snap.textPrimary, "#1f2328")
  let textMuted = pickColor("theme.text_muted", snap.textMuted, "#59636e")
  let borderColor = pickColor("theme.border_color", snap.borderColor, "#d0d7de")
  let accentColor = snap.accentColor
  let dangerColor = snap.dangerColor
  let successColor = snap.successColor
  let scheme = if isLight: "light" else: "dark"
  let densityVal = if snap.density == "compact": "compact" else: "comfortable"

  result = ":root {\n" &
    "  color-scheme: " & scheme & ";\n" &
    "  --bg-primary: " & bgPrimary & ";\n" &
    "  --bg-surface: " & bgSurface & ";\n" &
    "  --bg-elevated: " & bgElevated & ";\n" &
    "  --text-primary: " & textPrimary & ";\n" &
    "  --text-muted: " & textMuted & ";\n" &
    "  --accent-color: " & accentColor & ";\n" &
    "  --accent-hover: " & accentColor & ";\n" &
    "  --border-color: " & borderColor & ";\n" &
    "  --danger-color: " & dangerColor & ";\n" &
    "  --success-color: " & successColor & ";\n" &
    "  --font-sans: " & snap.fontSans & ";\n" &
    "  --font-mono: " & snap.fontMono & ";\n" &
    "  --radius-px: " & $snap.radiusPx & "px;\n" &
    "  --container-max-px: " & $snap.containerMaxPx & "px;\n" &
    "  --density: " & densityVal & ";\n" &
    "}\n"

  if isLight:
    result.add(".btn-primary { color: #ffffff; }\n")

  if densityVal == "compact":
    result.add("""
body { font-size: 14px; line-height: 1.4; }
.header-inner { min-height: 46px; padding-top: 0.2rem; padding-bottom: 0.2rem; }
.main-content { padding-top: 0.85rem; padding-bottom: 1.4rem; }
.page-head { margin-bottom: 0.75rem; }
.card { padding: 0.75rem 0.9rem; margin-bottom: 0.65rem; }
.data-table th, .data-table td { padding: 0.34rem 0.5rem; }
.commit-row, .collab-row { padding: 0.5rem 0.75rem; }
.btn { padding: 0.34rem 0.7rem; font-size: 0.86rem; }
.btn-sm { padding: 0.2rem 0.48rem; font-size: 0.8rem; }
""")
