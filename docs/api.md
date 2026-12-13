# Forrest HTTP API

Normative contract for `Forrest serve` (`-d:forrestWeb`). Paths below are the shapes handlers implement. Bodies are UTF-8 JSON except raw blob downloads. Timestamps are RFC 3339 UTC (`YYYY-MM-DDTHH:MM:SSZ`).

Errors:

```json
{"error": {"code": "input.invalid", "message": "..."}}
```

Browser mutations send the session cookie plus `X-CSRF-Token` or a `_csrf` form field. `Authorization: Bearer fpat_<token>` skips cookie CSRF. Personal access tokens are shown once at creation and stored as a SHA3-256 hash.

## Public and repository routes

| method and path | auth | request | success |
| --- | --- | --- | --- |
| `GET /healthz` | none | | `200 {"ok": true, "version": "..."}` |
| `GET /api/v1/switches` | none | | `200 {"switches": {...}}` public subset |
| `POST /api/v1/auth/register` | none, gated by `features.allow_registration` | `{username, email, password, bootstrap_token?}` (or `X-Admin-Bootstrap-Token`) | `201 {user, csrf_token}` and session cookie (first user or valid one-time bootstrap token becomes `admin`) |
| `POST /api/v1/auth/login` | none | `{username_or_email, password}` | `200 {user, csrf_token}` and session cookie |
| `POST /api/v1/auth/logout` | session | CSRF token | `204` |
| `GET /api/v1/auth/me` | required | | `200 {user, csrf_token}` |
| `GET /api/v1/auth/tokens` | required | | `200 {items: [TokenMeta]}` |
| `POST /api/v1/auth/tokens` | session or token | `{name, scopes, expires_days}` | `201 {id, name, token, scopes, expires_at, created_at}` |
| `DELETE /api/v1/auth/tokens/:id` | session or token | | `204` |
| `GET /api/v1/repos` | optional | `?q=&owner=&page=&per_page=` | `200 {items: [Repo], total}` |
| `POST /api/v1/repos` | required | `{name, description, is_private}` | `201 Repo` (initializes bare `.Forrest` storage) |
| `GET /api/v1/repos/:owner/:repo` | repo-read (private returns `404` to non-collaborators) | | `200 RepoDetail` (`head_oid`, `branches`, `tags`) |
| `PATCH /api/v1/repos/:owner/:repo` | repo-owner or admin | `{description, is_private, default_branch}` | `200 Repo` |
| `DELETE /api/v1/repos/:owner/:repo` | repo-owner or admin | | `204` (removes DB row and bare `.Forrest`) |
| `GET /api/v1/repos/:owner/:repo/collaborators` | repo-owner or admin | | `200 {items: [{username, permission, added_at}]}` |
| `PUT /api/v1/repos/:owner/:repo/collaborators/:username` | repo-owner or admin | `{permission}` (`read`, `write`, `admin`) | `200 {username, permission, added_at}` |
| `DELETE /api/v1/repos/:owner/:repo/collaborators/:username` | repo-owner or admin | | `204` |
| `GET /api/v1/repos/:owner/:repo/tree` | repo-read | `?ref=&path=` | `200 {ref, commit_oid, path, empty, entries, readme_name}` |
| `GET /api/v1/repos/:owner/:repo/blob` | repo-read | `?ref=&path=&oid=` | `200 {ref, commit_oid, oid, path, kind, mode, symlink_target, size, is_binary, truncated, content, history}` |
| `GET /api/v1/repos/:owner/:repo/raw` | repo-read, gated by `features.allow_raw_download` | `?ref=&path=&oid=` | `200` raw bytes, `Content-Disposition: inline`, `Content-Security-Policy: default-src 'none'; sandbox` |
| `GET /api/v1/repos/:owner/:repo/commits` | repo-read | `?ref=&path=&limit=&offset=` | `200 {ref, commit_oid, path, items: [CommitSummary], has_more}` |
| `GET /api/v1/repos/:owner/:repo/commits/:oid` | repo-read | | `200 CommitDetail` with stats and per-file unified diffs |
| `GET /api/v1/repos/:owner/:repo/blame` | repo-read | `?ref=&path=` | `200 {ref, commit_oid, path, is_binary, lines: [BlameLine]}` |
| `GET /api/v1/repos/:owner/:repo/grep` | repo-read, gated by `features.enable_code_search` | `?ref=&q=&path=&ignore_case=&literal=` | `200 {ref, commit_oid, query, matches: [GrepMatch], binary_paths, truncated}` |
| `GET /api/v1/repos/:owner/:repo/sync/refs` | repo-read | `?paths=&ref=` optional sparse filter | `200 {head, head_oid, branches, tags, sparse_oids, sparse_modes}` |
| `POST /api/v1/repos/:owner/:repo/sync/missing` | repo-read | `{want_commits, want_trees?, want_blobs}` | `200 {commits, trees, blobs}` base64 plus `FRZ1` zlib |
| `POST /api/v1/repos/:owner/:repo/sync/push` | repo-write | `{branch, old_oid, new_oid, force?, stage_only?, commits, trees?, blobs, tags?}` | `200 {updated_ref, new_oid}` |
| `GET /api/v1/repos/:owner/:repo/issues` | repo-read, gated by `features.issues_enabled` | `?state=&label=&q=&page=&per_page=` | `200 {items: [Issue], total}` |
| `POST /api/v1/repos/:owner/:repo/issues` | required | `{title, body, labels}` | `201 Issue` |
| `GET /api/v1/repos/:owner/:repo/issues/:num` | repo-read | | `200 IssueDetail` (issue + `comments`) |
| `PATCH /api/v1/repos/:owner/:repo/issues/:num` | author, repo-write, or mod | `{title?, body?, labels?, state?, is_locked?}` | `200 Issue` |
| `POST /api/v1/repos/:owner/:repo/issues/:num/comments` | required | `{body}` | `201 IssueComment` |
| `GET /api/v1/repos/:owner/:repo/compare` | repo-read | `?source=&target=` | `200 PrPreview` (mergeability, commits, diffs) |
| `GET /api/v1/repos/:owner/:repo/pulls` | repo-read, gated by `features.pulls_enabled` | `?state=&page=&per_page=` | `200 {items: [PullRequest], total}` |
| `POST /api/v1/repos/:owner/:repo/pulls` | required | `{title, body, source_branch, target_branch}` | `201 PullRequest` |
| `GET /api/v1/repos/:owner/:repo/pulls/:num` | repo-read | | `200 PullRequestDetail` (PR + merge preview + `comments`) |
| `PATCH /api/v1/repos/:owner/:repo/pulls/:num` | author, repo-write, or mod | `{title?, body?, state?, is_locked?}` | `200 PullRequest` |
| `POST /api/v1/repos/:owner/:repo/pulls/:num/comments` | required | `{body, file_path?, line_num?}` | `201 PrComment` |
| `POST /api/v1/repos/:owner/:repo/pulls/:num/merge` | repo-write | `{message?}` | `200 {merged: true, strategy, merge_commit_oid, pull}` |
| `POST /api/v1/reports` | required | `{target_type, target_id, reason}` | `201 ModerationReport` |

HTML pages: `/`, `/explore`, `/login`, `/register`, `/settings/tokens`, `/new`, `/:owner/:repo`, `/:owner/:repo/tree`, `/:owner/:repo/blob`, `/:owner/:repo/raw`, `/:owner/:repo/blame`, `/:owner/:repo/commits`, `/:owner/:repo/commits/:oid`, `/:owner/:repo/branches`, `/:owner/:repo/issues`, `/:owner/:repo/issues/new`, `/:owner/:repo/issues/:num`, `/:owner/:repo/pulls`, `/:owner/:repo/pulls/new`, `/:owner/:repo/pulls/:num`, `/:owner/:repo/search`, `/:owner/:repo/settings`, `/admin`, `/admin/users`, `/admin/repos`, `/admin/reports`, `/admin/audit`, `/admin/switches` (and `POST /reports` progressive HTML fallback). Static assets: `GET /assets/css/*`, `GET /assets/js/*`. Theme stylesheet: `GET /assets/switches.css`.

## Repository code browsing response shapes

All code browsing endpoints accept `ref` (branch name, tag name, full commit OID, or 8+ char OID prefix; defaults to the repository default branch) and return `404 repo.not_found` for private repositories when the caller lacks read access (or `403 auth.forbidden` when a PAT lacks `repo:read`). Invalid paths (`..`, leading `/`, drive letters, `\0`, `.Forrest`, `.git`) return `400 path.invalid`.

`GET /api/v1/repos/:owner/:repo/tree?ref=main&path=src`

```json
{
  "ref": "main",
  "commit_oid": "9a3f...64hex",
  "path": "src",
  "empty": false,
  "entries": [
    {"name": "app.nim", "path": "src/app.nim", "kind": "file", "oid": "4b1c...64hex", "size": 48, "oid_count": 2, "symlink_target": ""},
    {"name": "link", "path": "src/link", "kind": "symlink", "oid": "9e1a...64hex", "size": 7, "oid_count": 1, "symlink_target": "app.nim"}
  ],
  "readme_name": ""
}
```

`GET /api/v1/repos/:owner/:repo/blob?ref=main&path=src/app.nim` (optional `&oid=<oid>` selects a historical revision from the file's OID timeline; binary blobs return `is_binary: true` and `content: ""`; symlinks return `kind: "symlink"`, `mode: "120000"`, and `symlink_target`):

```json
{
  "ref": "main",
  "commit_oid": "9a3f...64hex",
  "oid": "4b1c...64hex",
  "path": "src/app.nim",
  "kind": "file",
  "mode": "100644",
  "symlink_target": "",
  "size": 48,
  "is_binary": false,
  "truncated": false,
  "content": "echo \"hello\"\n",
  "history": [
    {"revision": 2, "oid": "4b1c...64hex", "size": 48, "is_binary": false, "commit_oid": "9a3f...64hex", "commit_subject": "Update app", "author_name": "Bea", "timestamp": "2026-12-03T15:00:00Z"},
    {"revision": 1, "oid": "1d8e...64hex", "size": 28, "is_binary": false, "commit_oid": "7c2a...64hex", "commit_subject": "Initial commit", "author_name": "Ada", "timestamp": "2026-12-03T14:55:00Z"}
  ]
}
```

`GET /api/v1/repos/:owner/:repo/raw?ref=main&path=src/app.nim` returns raw bytes with `Content-Type: text/plain; charset=utf-8` (for text) or `application/octet-stream` (for binary), `Content-Disposition: inline; filename="..."`, `X-Content-Type-Options: nosniff`, and `Content-Security-Policy: default-src 'none'; sandbox`.

`GET /api/v1/repos/:owner/:repo/commits?ref=main&path=&limit=30&offset=0`

```json
{
  "ref": "main",
  "commit_oid": "9a3f...64hex",
  "path": "",
  "items": [
    {"oid": "9a3f...64hex", "short_oid": "9a3f1234", "subject": "Update app", "message": "Update app", "author_name": "Bea", "author_email": "bea@example.com", "timestamp": "2026-12-03T15:00:00Z", "parents": ["7c2a...64hex"], "changed_files": 2}
  ],
  "has_more": false
}
```

`GET /api/v1/repos/:owner/:repo/commits/:oid`

```json
{
  "oid": "9a3f...64hex",
  "short_oid": "9a3f1234",
  "subject": "Update app",
  "message": "Update app",
  "author_name": "Bea",
  "author_email": "bea@example.com",
  "timestamp": "2026-12-03T15:00:00Z",
  "parents": ["7c2a...64hex"],
  "files_changed": 1,
  "additions": 2,
  "deletions": 1,
  "files": [
    {"path": "src/app.nim", "status": "modified", "old_oid": "1d8e...64hex", "new_oid": "4b1c...64hex", "additions": 2, "deletions": 1, "binary": false, "patch": "diff --forrest a/./src/app.nim b/./src/app.nim\n..."}
  ]
}
```

`GET /api/v1/repos/:owner/:repo/blame?ref=main&path=src/app.nim`

```json
{
  "ref": "main",
  "commit_oid": "9a3f...64hex",
  "path": "src/app.nim",
  "is_binary": false,
  "lines": [
    {"commit_oid": "7c2a...64hex", "short_oid": "7c2a1234", "author_name": "Ada", "author_email": "ada@example.com", "timestamp": "2026-12-03T14:55:00Z", "line_no": 1, "text": "echo \"hello\""}
  ]
}
```

`GET /api/v1/repos/:owner/:repo/grep?ref=main&q=hello&path=src&ignore_case=0&literal=0`

```json
{
  "ref": "main",
  "commit_oid": "9a3f...64hex",
  "query": "hello",
  "matches": [
    {"path": "src/app.nim", "line_no": 1, "text": "echo \"hello\""}
  ],
  "binary_paths": [],
  "truncated": false
}
```

## Repository HTTP sync shapes

HTTP sync endpoints enforce repository visibility (`404 repo.not_found` for unauthorized private repositories), PAT scopes (`repo:read` for private reads, `repo:write` for pushes), quarantined repository locks (`423 repo.quarantined` for non-admins), and archived repository guards (`403 repo.archived` on push). Every uploaded blob and commit is verified against its SHA3-256 salted OID (`400 input.invalid` on mismatch) and commit paths are validated against path traversal (`400 path.invalid`). Concurrent pushes to the same repository are serialized by a striped per-repository write lock.

Hosted repositories are fresh v2 stores (`FORMAT` schema revision 5 and one LMDB environment). Sync bodies identify commits, trees, and blobs by those OIDs. Clients check the OIDs and the logical file bytes. The on-disk LMDB map is not part of this contract and is not byte-identical across clone or backup.

`GET /api/v1/repos/:owner/:repo/sync/refs` (optional `?paths=a,b&ref=main` for sparse single/multi-file clone)

```json
{
  "head": "main",
  "head_oid": "9a3f...64hex",
  "branches": {"main": "9a3f...64hex"},
  "tags": {"v1.0": {"oid": "9a3f...64hex", "annotated": true, "message": "Release 1.0", "tagger": "Alice <alice@example.com>", "timestamp": "2026-12-03T15:00:00Z"}},
  "sparse_oids": {"./src/app.nim": ["1d8e...64hex", "4b1c...64hex"]},
  "sparse_modes": {"./src/link": "120000"}
}
```

`POST /api/v1/repos/:owner/:repo/sync/missing`

Request: `{"want_commits": ["9a3f...64hex"], "want_trees": ["2e4a...64hex"], "want_blobs": ["4b1c...64hex"]}`

Response (`data` is `base64("FRZ1" || zlib(rawBytes))`):

```json
{
  "commits": [{"oid": "9a3f...64hex", "data": "RlJaMXja..."}],
  "trees": [{"oid": "2e4a...64hex", "data": "RlJaMXja..."}],
  "blobs": [{"oid": "4b1c...64hex", "data": "RlJaMXja..."}]
}
```

`POST /api/v1/repos/:owner/:repo/sync/push`

Request:

```json
{
  "branch": "main",
  "old_oid": "7c2a...64hex",
  "new_oid": "9a3f...64hex",
  "force": false,
  "stage_only": false,
  "commits": [{"oid": "9a3f...64hex", "data": "RlJaMXja..."}],
  "trees": [{"oid": "2e4a...64hex", "data": "RlJaMXja..."}],
  "blobs": [{"oid": "4b1c...64hex", "data": "RlJaMXja..."}],
  "tags": {}
}
```

Response (`200`): `{"updated_ref": "main", "new_oid": "9a3f...64hex"}` (or empty strings when `stage_only: true` uploads an intermediate object chunk for large pushes within `FORREST_MAX_BODY_BYTES`).

Non-fast-forward updates return `409 push.non_fast_forward` unless `force: true` is set. Force-pushing the repository's `default_branch` requires repository owner, `admin` collaborator, or site `admin` permission (`403 auth.forbidden` otherwise). After persisting verified objects and updating the branch pointer, the server executes `.Forrest/hooks/post-receive` if present and executable.

## Issues and Pull Requests shapes

All issue and pull request endpoints enforce repository visibility (`404 repo.not_found` for unauthorized private repositories), quarantined locks (`423 repo.quarantined` for non-admins), and archived read-only guards (`403 repo.archived` on any create, comment, patch, or merge). Posting comments on a locked issue or PR returns `423 thread.locked`; toggling `is_locked` requires `repo:write` or site `moderator`/`admin` permission (`403 auth.forbidden` otherwise).

`POST /api/v1/repos/:owner/:repo/issues` (`201`) / `GET /api/v1/repos/:owner/:repo/issues/:num` (`200`, adds `comments`):

```json
{
  "id": 1,
  "number": 1,
  "author": "Bob",
  "title": "Fix parser crash",
  "body": "Repro steps...",
  "labels": ["bug", "urgent"],
  "state": "open",
  "is_locked": false,
  "comment_count": 1,
  "created_at": "2026-12-03T18:00:00Z",
  "updated_at": "2026-12-03T18:05:00Z",
  "comments": [
    {"id": 1, "author": "Alice", "body": "Looking into it.", "is_redacted": false, "created_at": "2026-12-03T18:05:00Z", "updated_at": "2026-12-03T18:05:00Z"}
  ]
}
```

`GET /api/v1/repos/:owner/:repo/pulls/:num` (`200`) includes PR metadata, live merge preview (`mergeable`, `merge_strategy` in `fast-forward`/`merge-commit`/`up-to-date`/`conflict`/`unrelated`/`missing-ref`/`merged`, `conflicts`, `commits`, `files_changed`, `additions`, `deletions`, `files` with unified patches), and `comments` (optional `file_path` + `line_num` for inline comments). `GET /api/v1/repos/:owner/:repo/compare?source=<branch>&target=<branch>` returns the same preview payload before creating a PR.

`POST /api/v1/repos/:owner/:repo/pulls/:num/merge` (`repo-write`, optional `{"message": "..."}`): executes a fast-forward or 2-parent 3-way merge commit directly on the bare server `.Forrest` repository under the per-repository write lock, runs `.Forrest/hooks/post-receive`, marks the PR `merged`, and returns:

```json
{
  "merged": true,
  "strategy": "merge-commit",
  "merge_commit_oid": "9a3f...64hex",
  "pull": {"id": 1, "number": 1, "state": "merged", "merge_commit_oid": "9a3f...64hex", "...": "..."}
}
```

Merging a non-open, already-up-to-date, unrelated, or conflicting pull request returns `409 pull.conflict` without modifying the target branch.

## Admin routes

| method and path | auth | request | success |
| --- | --- | --- | --- |
| `GET /api/v1/admin/overview` | admin or mod | | `200 AdminOverview` (counts, open reports, `disk_bytes`) |
| `GET /api/v1/admin/users` | admin or mod | `?q=&role=&status=&page=&per_page=` | `200 {items: [AdminUser], total}` |
| `PATCH /api/v1/admin/users/:id` | admin | `{role?, status?, ban_reason?}` | `200 AdminUser` (revokes sessions on suspend/ban) |
| `POST /api/v1/admin/users/:id/reset-password` | admin | | `200 {temporary_password}` (revokes sessions) |
| `POST /api/v1/admin/users/:id/revoke-sessions` | admin | | `204` (revokes all sessions and API tokens) |
| `GET /api/v1/admin/repos` | admin or mod | `?q=&status=&page=&per_page=` | `200 {items: [AdminRepo], total}` (includes `disk_bytes`) |
| `PATCH /api/v1/admin/repos/:id` | admin | `{is_archived?, is_quarantined?, owner_id?, owner_username?}` | `200 AdminRepo` |
| `DELETE /api/v1/admin/repos/:id` | admin | | `204` (removes DB row and bare `.Forrest`) |
| `GET /api/v1/admin/reports` | admin or mod | `?status=&page=&per_page=` | `200 {items: [ModerationReport], total}` |
| `PATCH /api/v1/admin/reports/:id` | admin or mod | `{status?, resolution_note?, action?}` | `200 ModerationReport` |
| `DELETE /api/v1/admin/comments/:kind/:id` | admin or mod | `{reason?}` (`kind`: `issue` or `pr`) | `204` (scrubs body and sets `is_redacted=true`) |
| `GET /api/v1/admin/audit` | admin | `?actor=&action=&page=&per_page=` | `200 {items: [AuditEntry], total}` |
| `GET /api/v1/admin/switches` | admin | | `200 {revision, categories, switches: [SwitchDefWithValue]}` |
| `PATCH /api/v1/admin/switches` | admin | `{updates: {key: value}}` | `200 {revision, updated: [SwitchDefWithValue], switches: [SwitchDefWithValue]}` |
| `POST /api/v1/admin/switches/reset` | admin | `{keys: [...]}` empty resets all | `200 {revision, switches: [SwitchDefWithValue]}` |
| `GET /api/v1/admin/switches/export` | admin | | `200 {format, revision, switches: {key: value}}` (`Content-Disposition: attachment`) |
| `POST /api/v1/admin/switches/import` | admin | `{switches: {key: value}}` | `200 {revision, updated: [SwitchDefWithValue], switches: [SwitchDefWithValue]}` |

`POST /api/v1/reports` accepts `target_type` in `user`, `repo`, `issue`, `pull_request`, `issue_comment`, or `pr_comment`, numeric `target_id`, and `reason` (`1..2000` chars); private repository targets that the caller cannot read return `404 repo.not_found`. `PATCH /api/v1/admin/reports/:id` supports optional `action` values `none`, `lock_thread`, `redact_comment`, `redact_and_lock`, and `suspend_user` (the `suspend_user` action requires `admin` role and returns `403 auth.forbidden` for moderators).

Suspend, ban, and password reset immediately revoke that user's sessions; suspended and banned accounts are rejected by auth middleware with `403 user.suspended`. Quarantined repositories return `423 repo.quarantined` to all non-admin callers across browsing, sync, issues, and pull requests; archived repositories return `403 repo.archived` on pushes, merges, and mutations. PAT access to any `/api/v1/admin/*` route requires the `admin` token scope. Every admin and moderation mutation appends an immutable row to `audit_logs`.

## Limits

| field | rule |
| --- | --- |
| `username`, `repo.name` | `1..39` ASCII `[a-zA-Z0-9._-]`, cannot start with `.` or `-`; uniqueness is case-insensitive |
| `password` | `10..256` bytes |
| issue or pull request `title` | `1..200` chars, trimmed |
| issue or pull request `body` | `0..32768` bytes |
| `Comment.body` | `1..16384` bytes |
| sync push body | `64 MiB` default (`FORREST_MAX_BODY_BYTES`) |
| switch key | `^[a-z0-9_]+\.[a-z0-9_]+$` |
| switch string | `<= 500` chars, no control characters |
| path | reject `\0`, absolute prefixes, drive letters, `..`, and `.Forrest` or `.git` segments (`path.invalid`) |

## Error codes

| status | codes |
| --- | --- |
| 400 | `input.invalid`, `path.invalid`, `switch.invalid_value` |
| 401 | `auth.required`, `auth.invalid`, `auth.session_expired` |
| 403 | `auth.forbidden`, `auth.csrf_invalid`, `user.suspended`, `feature.disabled`, `repo.archived` |
| 404 | `route.not_found`, `repo.not_found`, `ref.not_found`, `blob.not_found`, `issue.not_found`, `pull.not_found`, `user.not_found` |
| 409 | `user.exists`, `repo.exists`, `push.non_fast_forward`, `pull.conflict`, `branch.exists` |
| 413 | `payload.too_large` |
| 423 | `thread.locked`, `repo.quarantined` |
| 429 | `rate.limited` |
| 503 | `store.unavailable` |
