import std/[json, strutils]

import middleware, switches, views_admin, views_layout

proc safeInlineJson(node: JsonNode): string {.gcsafe.} =
  # Escape '<' so </script> can never close the inline JSON script element.
  ($node).replace("<", "\\u003c")

proc categoryLabel(cat: string): string {.gcsafe.} =
  case cat
  of "branding": "Branding & Copy"
  of "theme": "Theme & Layout"
  of "features": "Feature Gates"
  of "ui": "UI Behavior"
  else: capitalizeAscii(cat)

proc renderSwitchInput(item: JsonNode): string {.gcsafe.} =
  let key = item["key"].getStr()
  let kind = item["kind"].getStr()
  let keyEsc = escapeHtml(key)
  let idAttr = "sw-" & keyEsc.replace(".", "-")
  let val = item["value"]

  case kind
  of "bool":
    let checked = if val.kind == JBool and val.getBool(): " checked" else: ""
    let stateLbl = if checked.len > 0: "Enabled" else: "Disabled"
    result = "<label class=\"sw-toggle\">" &
      "<input type=\"checkbox\" id=\"" & idAttr & "\" data-switch-input=\"" & keyEsc &
      "\" data-switch-kind=\"bool\"" & checked & ">" &
      "<span class=\"sw-toggle-text\" data-toggle-label=\"" & keyEsc & "\">" & stateLbl & "</span></label>"
  of "color":
    let curStr = if val.kind == JString: val.getStr() else: "#000000"
    let pickerVal = if curStr.len == 7 and curStr[0] == '#': curStr else: "#3fb950"
    result = "<div class=\"sw-color-row\">" &
      "<input type=\"color\" class=\"sw-color-picker\" data-color-picker=\"" & keyEsc &
      "\" value=\"" & escapeHtml(pickerVal) & "\" aria-label=\"Color picker for " & keyEsc & "\">" &
      "<input type=\"text\" id=\"" & idAttr & "\" data-switch-input=\"" & keyEsc &
      "\" data-switch-kind=\"color\" value=\"" & escapeHtml(curStr) &
      "\" maxlength=\"32\" placeholder=\"#RRGGBB or rgb(r, g, b)\"></div>"
  of "int":
    let curInt = if val.kind == JInt: val.getInt() else: 0
    let minV = item["min_val"].getInt()
    let maxV = item["max_val"].getInt()
    result = "<div class=\"sw-int-row\">" &
      "<input type=\"range\" class=\"sw-range\" data-range-for=\"" & keyEsc &
      "\" min=\"" & $minV & "\" max=\"" & $maxV & "\" value=\"" & $curInt & "\" aria-label=\"Slider for " & keyEsc & "\">" &
      "<input type=\"number\" id=\"" & idAttr & "\" data-switch-input=\"" & keyEsc &
      "\" data-switch-kind=\"int\" min=\"" & $minV & "\" max=\"" & $maxV & "\" value=\"" & $curInt & "\"></div>"
  of "enum":
    let curStr = if val.kind == JString: val.getStr() else: ""
    result = "<select id=\"" & idAttr & "\" data-switch-input=\"" & keyEsc & "\" data-switch-kind=\"enum\">"
    for opt in item["options"]:
      let oStr = opt.getStr()
      let sel = if oStr == curStr: " selected" else: ""
      result.add("<option value=\"" & escapeHtml(oStr) & "\"" & sel & ">" & escapeHtml(oStr) & "</option>")
    result.add("</select>")
  else:
    let curStr = if val.kind == JString: val.getStr() else: ""
    let maxL = item["max_len"].getInt()
    let maxAttr = if maxL > 0: " maxlength=\"" & $maxL & "\"" else: " maxlength=\"500\""
    result = "<input type=\"text\" id=\"" & idAttr & "\" data-switch-input=\"" & keyEsc &
      "\" data-switch-kind=\"" & escapeHtml(kind) & "\" value=\"" & escapeHtml(curStr) & "\"" & maxAttr & ">"

proc formatDefaultHint(item: JsonNode): string {.gcsafe.} =
  let d = item["default_value"]
  case d.kind
  of JBool: (if d.getBool(): "true" else: "false")
  of JInt: $d.getBiggestInt()
  of JString:
    let s = d.getStr()
    if s.len == 0: "(empty)" else: s
  else: $d

proc renderAdminSwitchesPage*(ctx: AuthContext, payload: JsonNode): string {.gcsafe.} =
  let switchesArr = payload["switches"]
  var modCount = 0
  for item in switchesArr:
    if item["is_modified"].getBool():
      inc modCount

  var h = "<section class=\"card sw-toolbar-card\">" &
    "<div class=\"sw-toolbar-top\">" &
    "<div class=\"sw-cat-tabs\" role=\"tablist\" aria-label=\"Switch categories\">" &
    "<button type=\"button\" class=\"btn btn-sm btn-primary\" data-cat-tab=\"all\">All (" & $switchesArr.len & ")</button>"
  for cat in SwitchCategories:
    var cCount = 0
    for item in switchesArr:
      if item["category"].getStr() == cat:
        inc cCount
    h.add("<button type=\"button\" class=\"btn btn-sm\" data-cat-tab=\"" & cat & "\">" &
      escapeHtml(categoryLabel(cat)) & " (" & $cCount & ")</button>")
  h.add("</div>" &
    "<div class=\"sw-actions-bar\">" &
    "<span id=\"sw-unsaved-pill\" class=\"badge hidden\">Unsaved changes</span>" &
    "<button type=\"button\" id=\"sw-save-btn\" class=\"btn btn-primary btn-sm\">Save changes</button>" &
    "<button type=\"button\" id=\"sw-reset-all-btn\" class=\"btn btn-danger btn-sm\">Reset all</button>" &
    "<button type=\"button\" id=\"sw-export-btn\" class=\"btn btn-sm\">Export JSON</button>" &
    "<button type=\"button\" id=\"sw-import-btn\" class=\"btn btn-sm\">Import JSON</button>" &
    "</div></div>" &
    "<div class=\"sw-filter-row\">" &
    "<input type=\"search\" id=\"sw-search-input\" placeholder=\"Search switches by key, label, CSS var, or description...\">" &
    "<label class=\"checkbox-inline\"><input type=\"checkbox\" id=\"sw-modified-only\"> Modified only (<span id=\"sw-modified-count\">" &
    $modCount & "</span>)</label>" &
    "</div></section>")

  h.add("<div class=\"sw-workspace\">")
  h.add("<section class=\"sw-controls-pane\" id=\"sw-controls-list\">")
  for item in switchesArr:
    let key = item["key"].getStr()
    let cat = item["category"].getStr()
    let lbl = item["label"].getStr()
    let desc = item["description"].getStr()
    let cssVar = item["css_var"].getStr()
    let isMod = item["is_modified"].getBool()
    let keyEsc = escapeHtml(key)
    let modBadgeCls = if isMod: "badge badge-role" else: "badge badge-role hidden"
    let resetBtnCls = if isMod: "btn btn-ghost btn-sm" else: "btn btn-ghost btn-sm hidden"
    let searchBlob = escapeHtml((key & " " & lbl & " " & desc & " " & cssVar).toLowerAscii)
    let cssTag = if cssVar.len > 0: " <code>" & escapeHtml(cssVar) & "</code>" else: ""
    h.add("<article class=\"card sw-card\" data-switch-card=\"" & keyEsc &
      "\" data-category=\"" & escapeHtml(cat) & "\" data-modified=\"" & (if isMod: "1" else: "0") &
      "\" data-search=\"" & searchBlob & "\">" &
      "<div class=\"sw-card-head\"><div>" &
      "<label class=\"sw-card-title\" for=\"sw-" & keyEsc.replace(".", "-") & "\">" &
      escapeHtml(lbl) & "</label> " &
      "<span class=\"" & modBadgeCls & "\" data-mod-badge=\"" & keyEsc & "\">Modified</span>" &
      "<div class=\"sw-card-key\"><code>" & keyEsc & "</code>" & cssTag & "</div>" &
      "</div>" &
      "<button type=\"button\" class=\"" & resetBtnCls & "\" data-reset-key=\"" & keyEsc &
      "\">Reset to default</button></div>" &
      "<p class=\"sw-card-desc muted\">" & escapeHtml(desc) & "</p>" &
      "<div class=\"sw-card-input\">" & renderSwitchInput(item) & "</div>" &
      "<div class=\"sw-card-foot muted\">Default: <code>" & escapeHtml(formatDefaultHint(item)) & "</code></div>" &
      "</article>")
  h.add("</section>")

  # Live preview pane
  h.add("""
<aside class="sw-preview-pane">
  <div class="card sw-preview-shell">
    <div class="sw-preview-bar">
      <strong>Live Preview</strong>
      <span class="muted">Updates before saving</span>
    </div>
    <div id="sw-preview-canvas" class="sw-preview-canvas">
      <div class="sw-prev-header">
        <div class="sw-prev-brand-wrap">
          <strong id="prev-site-title">Forrest</strong>
          <span id="prev-navbar-badge" class="badge hidden"></span>
          <span id="prev-nav-explore" class="sw-prev-nav-item">Explore</span>
          <span id="prev-nav-help" class="sw-prev-nav-item hidden">Help</span>
        </div>
        <div class="sw-prev-nav-right">
          <span class="sw-prev-nav-item">Sign in</span>
          <span id="prev-nav-register" class="sw-prev-btn sw-prev-btn-primary">Register</span>
        </div>
      </div>
      <div id="prev-banner" class="sw-prev-banner hidden"></div>
      <div class="sw-prev-body">
        <div class="sw-prev-hero">
          <h3 id="prev-hero-heading">Repositories</h3>
          <p id="prev-hero-subtitle" class="sw-prev-muted"></p>
        </div>
        <div class="sw-prev-card">
          <div class="sw-prev-card-head">
            <span><strong>alice / demo-repo</strong></span>
            <span id="prev-clone-box" class="sw-prev-code">http://host/api/v1/repos/alice/demo</span>
          </div>
          <div class="sw-prev-tabs">
            <span class="sw-prev-tab active">Code</span>
            <span class="sw-prev-tab">Commits</span>
            <span id="prev-tab-issues" class="sw-prev-tab">Issues</span>
            <span id="prev-tab-pulls" class="sw-prev-tab">Pull Requests</span>
            <span id="prev-tab-search" class="sw-prev-tab">Search</span>
          </div>
          <div class="sw-prev-meta">
            <span id="prev-chip-oid" class="sw-prev-code">OID Timeline: on</span>
            <span id="prev-chip-raw" class="sw-prev-code">Raw: on</span>
            <span id="prev-chip-diff" class="sw-prev-code">Diff: unified</span>
            <span id="prev-chip-readme" class="sw-prev-code">README: auto</span>
          </div>
          <div class="sw-prev-actions">
            <span class="sw-prev-btn sw-prev-btn-primary">Primary</span>
            <span class="sw-prev-btn sw-prev-btn-danger">Danger</span>
            <span class="sw-prev-chip-ok">+12 additions</span>
          </div>
        </div>
      </div>
      <div class="sw-prev-footer">
        <span id="prev-footer-text"></span>
      </div>
    </div>
  </div>
</aside>
</div>

<div id="sw-import-modal" class="admin-modal-backdrop hidden" role="dialog" aria-modal="true" aria-labelledby="sw-import-title">
  <div class="card admin-modal">
    <h2 id="sw-import-title">Import Switches Profile (JSON)</h2>
    <form id="sw-import-form" class="stack-form">
      <label>Choose JSON file
        <input type="file" id="sw-import-file" accept=".json,application/json">
      </label>
      <label>Or paste JSON profile
        <textarea id="sw-import-text" rows="7" placeholder='{"switches": {"branding.site_title": "My Forrest"}}'></textarea>
      </label>
      <div class="form-actions">
        <button type="submit" class="btn btn-primary">Import &amp; apply</button>
        <button type="button" class="btn" id="sw-import-cancel">Cancel</button>
      </div>
    </form>
  </div>
</div>
""")

  h.add("<script type=\"application/json\" id=\"switches-initial-data\">" &
    safeInlineJson(payload) & "</script>")

  renderAdminShell(ctx, "switches", "Switches", h,
    extraScripts = @["/assets/js/switches.js"],
    extraStyles = @["/assets/css/admin.css", "/assets/css/switches.css"])
