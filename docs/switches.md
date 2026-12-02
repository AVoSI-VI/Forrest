# Switches

Admin contract for `/admin/switches` and the switch API. Keys match `^[a-z0-9_]+\.[a-z0-9_]+$`. Strings are at most 500 characters and reject control characters. Colors match `#RRGGBB` or `rgb(...)`. Integers enforce their `[min, max]`. Font families reject `;`, `{`, `}`, `\`, and `url(`. A failed check is `400 switch.invalid_value`.

`GET /api/v1/switches` returns the public subset with no auth. Admin routes (`docs/api.md`): `GET /api/v1/admin/switches`, `PATCH /api/v1/admin/switches` with `{updates: {key: value}}`, and `POST /api/v1/admin/switches/reset` with `{keys: [...]}` (`keys` empty resets all). Changes apply from the saved rows without a process restart. `GET /assets/switches.css` serves `:root` custom properties for the theme keys, with an `ETag` tied to the revision.

A `features.*` switch that is off hides the matching controls and the API returns `403 feature.disabled`.

## `branding.*`

| key | type | purpose |
| --- | --- | --- |
| `branding.site_title` | string | Site title |
| `branding.navbar_badge` | string | Navbar badge |
| `branding.hero_heading` | string | Hero heading |
| `branding.hero_subtitle` | string | Hero subtitle |
| `branding.announcement_enabled` | bool | Announcement banner visibility |
| `branding.announcement_level` | string | Banner severity label |
| `branding.announcement_text` | string | Banner text |
| `branding.footer_text` | string | Footer text |
| `branding.help_url` | string | Custom help URL |

## `theme.*`

`theme.color_scheme` is `dark` or `light`. `theme.density` is `comfortable` or `compact`. Color keys accept `#RRGGBB` or `rgb(...)`. `theme.font_sans` and `theme.font_mono` use the font allowlist. `theme.radius_px` and `theme.container_max_px` are integers.

| key | CSS property |
| --- | --- |
| `theme.bg_primary` | `--bg-primary` |
| `theme.bg_surface` | `--bg-surface` |
| `theme.text_primary` | `--text-primary` |
| `theme.text_muted` | `--text-muted` |
| `theme.accent_color` | `--accent-color` |
| `theme.border_color` | `--border-color` |
| `theme.danger_color` | `--danger-color` |
| `theme.success_color` | `--success-color` |
| `theme.font_sans` | `--font-sans` |
| `theme.font_mono` | `--font-mono` |
| `theme.radius_px` | `--radius-px` |
| `theme.container_max_px` | `--container-max-px` |

## `features.*`

| key | when off |
| --- | --- |
| `features.allow_registration` | `POST /api/v1/auth/register` returns `403 feature.disabled` |
| `features.allow_anonymous_read` | anonymous reads are rejected |
| `features.allow_user_repo_creation` | users cannot create repositories |
| `features.allow_private_repos` | private repositories cannot be created |
| `features.explore_enabled` | explore is hidden |
| `features.issues_enabled` | issue routes return `403 feature.disabled` |
| `features.pulls_enabled` | pull request routes return `403 feature.disabled` |
| `features.enable_code_search` | `GET .../grep` returns `403 feature.disabled` |
| `features.allow_raw_download` | `GET .../raw` returns `403 feature.disabled` |
| `features.show_oid_timeline` | per-file OID timeline is hidden |
| `features.show_commit_emails` | commit emails are hidden |

## `ui.*`

| key | type | purpose |
| --- | --- | --- |
| `ui.diff_style` | `unified` or `split` | Default diff layout |
| `ui.repo_page_size` | int | Repository list page size |
| `ui.commit_page_size` | int | Commit log page size |
| `ui.readme_auto_render` | bool | Render a repository README |
| `ui.show_clone_helper` | bool | Clone command box |
