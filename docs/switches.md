# Switches

Admin contract and full switch catalog for `/admin/switches` and the live UI customization engine (`server/switches_schema.nim`, `server/switches.nim`).

## Validation & API

- Switch keys match `^[a-z0-9_]+\.[a-z0-9_]+$` and must exist in the compiled registry.
- Strings enforce their per-switch `max_len` (at most `500` chars) and reject ASCII control characters (`< 0x20` or `0x7F`).
- URL strings (`branding.help_url`) must be empty or begin with `http://`, `https://`, or `/` (never `//`, whitespace, quotes, or `javascript:`).
- Colors match `#RRGGBB` or `rgb(r, g, b)` with each channel in `0..255`.
- Font families allow `1..200` ASCII `[a-zA-Z0-9 ,'"-_]` characters and reject `;`, `{`, `}`, `\`, `<`, `>`, `@`, `/*`, `*/`, `url(`, and `expression(`.
- Integers enforce `[min, max]`; enums enforce their option allowlist; booleans require JSON `true`/`false`.
- Batch updates validate every key before persisting atomically; any invalid key or value returns `400 switch.invalid_value` without mutating state.
- Changes persist to SQLite `ui_switches`, update the thread-safe in-memory snapshot and CSS cache immediately (no server restart), increment the revision counter, and append an `audit_logs` entry (`admin.switches.update`, `admin.switches.reset`, or `admin.switches.import`).

Endpoints (see `docs/api.md`):
- `GET /api/v1/switches` — public (no auth): returns `{"revision": N, "switches": {...}}`.
- `GET /assets/switches.css` — public (no auth): emits `:root` CSS custom properties, color scheme, and density overrides with `ETag: "sw-<revision>"` (`304 Not Modified` on `If-None-Match`).
- `GET /api/v1/admin/switches` — admin only: returns `{"revision": N, "categories": [...], "switches": [SwitchDefWithValue...]}`.
- `PATCH /api/v1/admin/switches` — admin + CSRF: body `{"updates": {"key": value}}`, returns `{"revision": N, "updated": [...], "switches": [...]}`.
- `POST /api/v1/admin/switches/reset` — admin + CSRF: body `{"keys": [...]}` (empty resets all), returns `{"revision": N, "switches": [...]}`.
- `GET /api/v1/admin/switches/export` — admin only: downloads JSON profile `{"format": "forrest-switches-v1", "revision": N, "switches": {...}}`.
- `POST /api/v1/admin/switches/import` — admin + CSRF: imports `{"switches": {...}}` atomically.
- `GET /admin/switches` — admin-only web console with category tabs, search, modified filter, per-switch reset, live client-side preview pane, bulk save, reset all, and JSON export/import.

Disabled `features.*` switches hide matching UI controls and return `403 feature.disabled` on the corresponding routes.

## `branding.*` (9 switches)

| key | type | default | constraints | UI effect |
| --- | --- | --- | --- | --- |
| `branding.site_title` | string | `"Forrest"` | `1..100` chars, non-empty | Brand text in navbar, `<title>` suffix, login heading |
| `branding.navbar_badge` | string | `""` | `0..40` chars | Optional pill badge next to navbar brand |
| `branding.hero_heading` | string | `"Repositories"` | `0..120` chars | Main heading on `/` and `/explore` |
| `branding.hero_subtitle` | string | `"Per-file object version control and collaboration hub."` | `0..300` chars | Subtitle below hero heading |
| `branding.announcement_enabled` | bool | `false` | boolean | Toggles site-wide banner under header |
| `branding.announcement_level` | enum | `"info"` | `info`, `warning`, `danger`, `success` | Visual style class of announcement banner |
| `branding.announcement_text` | string | `""` | `0..500` chars | Escaped plain text rendered inside announcement banner |
| `branding.footer_text` | string | `"Forrest — Per-file object version control"` | `0..300` chars | Footer copy across all pages |
| `branding.help_url` | string (URL) | `""` | `0..500` chars; `http(s)://` or `/path` | Adds `Help` link to header nav and footer when non-empty |

## `theme.*` (14 switches)

| key | type | default | constraints | CSS property / UI effect |
| --- | --- | --- | --- | --- |
| `theme.color_scheme` | enum | `"dark"` | `dark`, `light` | Sets `color-scheme` and light palette defaults for unmodified surface/text colors |
| `theme.bg_primary` | color | `"#0f1419"` | `#RRGGBB` or `rgb(r, g, b)` | `--bg-primary` page background |
| `theme.bg_surface` | color | `"#171f27"` | `#RRGGBB` or `rgb(r, g, b)` | `--bg-surface` cards and header |
| `theme.text_primary` | color | `"#e6edf3"` | `#RRGGBB` or `rgb(r, g, b)` | `--text-primary` body and headings |
| `theme.text_muted` | color | `"#8b98a5"` | `#RRGGBB` or `rgb(r, g, b)` | `--text-muted` captions and metadata |
| `theme.accent_color` | color | `"#3fb950"` | `#RRGGBB` or `rgb(r, g, b)` | `--accent-color` links, active tabs, primary buttons |
| `theme.border_color` | color | `"#2d3845"` | `#RRGGBB` or `rgb(r, g, b)` | `--border-color` card and table borders |
| `theme.danger_color` | color | `"#f85149"` | `#RRGGBB` or `rgb(r, g, b)` | `--danger-color` danger buttons and alerts |
| `theme.success_color` | color | `"#3fb950"` | `#RRGGBB` or `rgb(r, g, b)` | `--success-color` success badges and diff additions |
| `theme.font_sans` | font | `system-ui, -apple-system, ...` | `1..200` chars, font allowlist | `--font-sans` UI body font stack |
| `theme.font_mono` | font | `ui-monospace, SFMono-Regular, ...` | `1..200` chars, font allowlist | `--font-mono` code, OID, and diff font stack |
| `theme.radius_px` | int | `8` | `0..24` | `--radius-px` card and panel corner radius |
| `theme.container_max_px` | int | `1080` | `720..1920` | `--container-max-px` max layout container width |
| `theme.density` | enum | `"comfortable"` | `comfortable`, `compact` | `--density`; `compact` tightens spacing and font size |

## `features.*` (11 switches)

| key | type | default | effect when `false` |
| --- | --- | --- | --- |
| `features.allow_registration` | bool | `true` | Hides Register links; `GET/POST /register` and `POST /api/v1/auth/register` return `403 feature.disabled` |
| `features.allow_anonymous_read` | bool | `true` | Unauthenticated repo/explore API & HTML reads return `403 feature.disabled` (`/healthz`, `/api/v1/switches`, `/assets/*`, `/login` stay accessible) |
| `features.allow_user_repo_creation` | bool | `true` | Hides New Repo links for non-admins; non-admin `POST /api/v1/repos` and `/new` return `403 feature.disabled` |
| `features.allow_private_repos` | bool | `true` | Hides private checkbox on `/new`; creating or switching to a private repo returns `403 feature.disabled` |
| `features.explore_enabled` | bool | `true` | Hides Explore nav link; `GET /explore` returns `403 feature.disabled`; `/` shows home landing card |
| `features.issues_enabled` | bool | `true` | Hides Issues tab; all `/issues` HTML and API routes return `403 feature.disabled` |
| `features.pulls_enabled` | bool | `true` | Hides Pull Requests tab; all `/pulls` and `/compare` HTML and API routes return `403 feature.disabled` |
| `features.enable_code_search` | bool | `true` | Hides Search tab and quick-search bar; `/search` and `/grep` return `403 feature.disabled` |
| `features.allow_raw_download` | bool | `true` | Hides Raw links; `/raw` HTML and API endpoints return `403 feature.disabled` |
| `features.show_oid_timeline` | bool | `true` | Hides Revisions column and OID Timeline tab; `/blob` API returns empty `history` |
| `features.show_commit_emails` | bool | `true` | Hides commit author emails in HTML commit detail and strips `author_email` in commits/blame APIs |

## `ui.*` (5 switches)

| key | type | default | constraints | UI effect |
| --- | --- | --- | --- | --- |
| `ui.diff_style` | enum | `"unified"` | `unified`, `split` | Default diff mode on commits and pull requests when `?diff=` is omitted |
| `ui.repo_page_size` | int | `20` | `5..100` | Default repositories per page on `/explore` and `GET /api/v1/repos` |
| `ui.commit_page_size` | int | `30` | `5..100` | Default commits per page on `/commits` and `GET /api/v1/repos/.../commits` |
| `ui.readme_auto_render` | bool | `true` | boolean | Auto-renders README cards beneath repository file trees |
| `ui.show_clone_helper` | bool | `true` | boolean | Shows clone URL copy box and empty-repo CLI push snippet |
