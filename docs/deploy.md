# Deploy

## Binaries

| binary | command | contains |
| --- | --- | --- |
| `Forrest` | `nimble buildCli` | CLI only. `nim c -d:release --opt:speed --threads:on -o:Forrest Forrest.nim`. No `server/`, no `serve`. |
| `Forrest-web` | `nimble buildWeb` | CLI plus `serve`. `nim c -d:release --opt:speed -d:forrestWeb --threads:on -o:Forrest-web Forrest.nim`. |

Requires Nim `>= 2.2.4`. LMDB 0.9.36 (OpenLDAP Public License) is compiled into both binaries from `vendor/lmdb` (`mdb.c`, `midl.c`, `midl.h`, `lmdb.h`). Releases do not ship `liblmdb.so`, `liblmdb.dylib`, or `liblmdb.dll`, and neither binary loads a system LMDB library. `nimble test` builds both binaries and runs every suite named in `Forrest.nimble`, including `tests/test_v2_recovery.nim`.

`Forrest` is the workstation and CI client, including later HTTP `clone`, `fetch`, `pull`, and `push` via `std/httpclient`. `Forrest-web` is the process that also listens for browsers and that client.

## Release packages

`scripts/package-release.sh <platform-slug>` writes a release pair into `dist/` and replaces that directory. Slugs are `linux-amd64`, `macos-arm64`, and `windows-amd64`. Windows names end in `.exe`.

| file | build |
| --- | --- |
| `dist/Forrest-cli-<slug>[.exe]` | `nim c -d:release --opt:speed --threads:on`. No `serve`. |
| `dist/Forrest-web-<slug>[.exe]` | `nim c -d:release --opt:speed -d:forrestWeb --threads:on`. Includes `serve`. |
| `dist/SHA256SUMS.txt` | SHA-256 of those two files, GNU `sha256sum` format (`hash  filename`). |

The script checks `--help` (`serve` absent on the CLI binary, present on the web binary), verifies that web server symbols (`FORREST_LISTEN_ADDR`) are present only in the web binary, checks `Forrest-web serve --help`, runs `init` and `status` with each binary in a temp directory, and checks the checksum file. `nim c -r tests/test_package.nim` runs that script for the host slug and checks the same outputs again.

```sh
./scripts/package-release.sh linux-amd64
(cd dist && sha256sum -c SHA256SUMS.txt)
./dist/Forrest-cli-linux-amd64 --help
./dist/Forrest-web-linux-amd64 --help
```

On macOS, `shasum -a 256 -c SHA256SUMS.txt` checks the same file.

## GitHub Actions

`.github/workflows/build-binaries.yml` runs on `push` and `pull_request` targeting `main` or `testing`.

The `build` job uses Nim `2.2.4` on `ubuntu-latest` (`linux-amd64`), `macos-latest` (`macos-arm64`), and `windows-latest` (`windows-amd64`). On every run (`main`, `testing`, and pull requests), each runner runs `scripts/check-lines.sh`, `scripts/check-git-guards.sh`, and `nimble test`.

Packaging, bundling, and release publishing run only on `push` to `main` (never on `testing` or pull requests):
- `build` runs `scripts/package-release.sh` and uploads `forrest-<slug>` (`Forrest-cli-*`, `Forrest-web-*`, and that runner's `SHA256SUMS.txt`).
- `bundle` collects all six binaries and uploads `forrest-binaries` with one unified `SHA256SUMS.txt`.
- `publish-binaries` deletes and recreates the rolling `latest-main` GitHub Release (marked Latest) pointing at that commit, attaching the six binaries plus `SHA256SUMS.txt`.

After downloading a release, `sha256sum -c SHA256SUMS.txt` checks every file.

## Repository storage

`Forrest init` and `POST /api/v1/repos` create a fresh v2 repository: `FORMAT` (schema revision 5) and `<repo>/.Forrest/storage/data.mdb` (or `<data>/repos/<owner>/<repo>.Forrest/` for a hosted bare repo). They do not upgrade a v1 layout. A missing, unknown, or incomplete format is refused and left unchanged.

The map starts at 8 MiB and grows geometrically when a write returns `MDB_MAP_FULL`. The in-flight transaction is aborted and replayed after the map grows. There is no fixed repository size and no pack file. One large blob increases the map by that stored value. If the disk is full, or the map cannot grow, the command fails and the previous committed batch remains. Copying a live `data.mdb` or `lock.mdb` is not a backup. Take `FORMAT` together with an `mdb_env_copy` snapshot (local clone does this and omits `lock.mdb`). Restore by opening that pair. Compare commit and blob OIDs, not the database bytes. Details of publication and crash recovery are in `docs/cli.md`.

## `Forrest serve`

`Forrest-web serve` starts the embedded `mummy` HTTP server on `127.0.0.1:7070` by default (optional `--listenAddr` and `--port` flags override env values). Put a TLS reverse proxy in front when exposing it. Static files come from `FORREST_WEB_DIR`. Repository data lives at `<FORREST_DATA_DIR>/repos/<owner>/<repo>.Forrest` in bare mode. The SQLite file is `<FORREST_DATA_DIR>/forrest.db` (opened in `WAL` mode with `busy_timeout = 5000` and `foreign_keys = ON`).

For local development, run `./scripts/dev-serve.sh` (which builds `Forrest-web`, supplies a local dev secret key, and starts `Forrest-web serve`).

### Admin bootstrap and roles

- **First-user bootstrap:** The very first account registered on an empty instance is automatically assigned the `admin` role and recorded in `audit_logs` (`admin.bootstrap`).
- **One-time bootstrap token:** Set `FORREST_ADMIN_BOOTSTRAP_TOKEN` before startup to allow one additional registration request (via `bootstrap_token` field or `X-Admin-Bootstrap-Token` header) to claim the `admin` role. Once redeemed, the token cannot be reused.
- **Roles:**
  - `user`: standard account (create repos, issues, PRs, comments, and submit abuse reports).
  - `moderator`: read access to `/admin` overview, users, repos, and moderation queue; can resolve/dismiss abuse reports, lock/unlock issue and PR threads, and redact abusive comments. Cannot change user roles/status, reset passwords, transfer/delete repos, or read `/admin/audit`.
  - `admin`: full access to `/admin` including user role/status changes, session/token revocation, one-time temporary password resets, repository archive/quarantine/transfer/delete, full moderation actions, and the immutable `/admin/audit` log. Self-demotion or self-suspension is rejected to prevent lockout.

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

`FORREST_GLOBAL_CONFIG` is a CLI override, not a server setting. When it is set, `Forrest config --global` uses that file instead of `~/.forrestconfig.json`. Tests point it at a temporary file.

Do not commit `.Forrest/` directories, `forrest-data/`, `*.db`, secrets, or compiled binaries. `scripts/check-git-guards.sh` rejects a tracked or staged `PLAN.md`, `knowledge.md`, `EXTMPLT.md`, `history/`, `bench/`, or `vendorchanges/`.
