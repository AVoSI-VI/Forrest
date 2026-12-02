# Deploy

## Binaries

| binary | command | contains |
| --- | --- | --- |
| `Forrest` | `nimble buildCli` | CLI only. `nim c -o:Forrest Forrest.nim`. No `server/`, no `serve`. |
| `Forrest-web` | `nimble buildWeb` | CLI plus `serve`. `nim c -d:forrestWeb --threads:on -o:Forrest-web Forrest.nim`. |

Requires Nim `>= 2.2.4`. `nimble test` builds both and runs `tests/test_all.nim`.

`Forrest` is the workstation and CI client, including later HTTP `clone`, `fetch`, `pull`, and `push` via `std/httpclient`. `Forrest-web` is the process that also listens for browsers and that client.

Published names, when release packaging is wired, are `Forrest-cli-<os>-<arch>` and `Forrest-web-<os>-<arch>` (`.exe` on Windows) for Linux `x86_64`, macOS `arm64`, and Windows `x86_64`.

## `Forrest serve`

`Forrest-web serve` listens on `127.0.0.1:7070` by default. Put a TLS reverse proxy in front when exposing it. Static files come from `FORREST_WEB_DIR`. Repository data lives at `<FORREST_DATA_DIR>/repos/<owner>/<repo>.Forrest`. The SQLite file is `<FORREST_DATA_DIR>/forrest.db`.

This revision registers `serve` and exits 1 with `Forrest serve is not implemented yet`. The variables below are the host contract for the server implementation.

| variable | default | meaning |
| --- | --- | --- |
| `FORREST_LISTEN_ADDR` | `127.0.0.1` | Bind address |
| `FORREST_LISTEN_PORT` | `7070` | TCP port |
| `FORREST_DATA_DIR` | `./forrest-data` | `forrest.db` and `repos/<owner>/<repo>.Forrest` |
| `FORREST_STORE` | `sqlite` | `sqlite` or `mem` |
| `FORREST_WEB_DIR` | `./web` | Static CSS and JavaScript |
| `FORREST_SECRET_KEY` | none; required when `FORREST_STORE=sqlite` | 32+ byte token and cookie secret |
| `FORREST_ADMIN_BOOTSTRAP_TOKEN` | empty (disabled) | One-time token that promotes an account to `admin` |
| `FORREST_TLS_EXTERNAL` | `false` | When `true`, session cookies set `Secure` |
| `FORREST_MAX_BODY_BYTES` | `67108864` | Maximum request body (64 MiB) |
| `FORREST_SESSION_TTL_HOURS` | `168` | Session lifetime (7 days) |
| `FORREST_RATE_LIMIT_RPM` | `180` | Per-IP mutating and auth requests per minute |

Do not commit `.Forrest/` directories, `forrest-data/`, `*.db`, secrets, or compiled binaries. `scripts/check-git-guards.sh` rejects a tracked or staged `PLAN.md`, `EXTMPLT.md`, or `history/`.
