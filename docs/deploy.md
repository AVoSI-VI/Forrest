# Deploy

## Binaries

| binary | command | contains |
| --- | --- | --- |
| `Forrest` | `nimble buildCli` | CLI only. `nim c -o:Forrest Forrest.nim`. No `server/`, no `serve`. |
| `Forrest-web` | `nimble buildWeb` | CLI plus `serve`. `nim c -d:forrestWeb --threads:on -o:Forrest-web Forrest.nim`. |

Requires Nim `>= 2.2.4`. `nimble test` builds both and runs `tests/test_all.nim` and `tests/test_storage_config.nim`.

`Forrest` is the workstation and CI client, including later HTTP `clone`, `fetch`, `pull`, and `push` via `std/httpclient`. `Forrest-web` is the process that also listens for browsers and that client.

## Release packages

`scripts/package-release.sh <platform-slug>` writes a release pair into `dist/` and replaces that directory. Slugs are `linux-amd64`, `macos-arm64`, and `windows-amd64`. Windows names end in `.exe`.

| file | build |
| --- | --- |
| `dist/Forrest-cli-<slug>[.exe]` | `nim c -d:release --opt:speed`. No `serve`. |
| `dist/Forrest-web-<slug>[.exe]` | `nim c -d:release --opt:speed -d:forrestWeb --threads:on`. Includes `serve`. |
| `dist/SHA256SUMS.txt` | SHA-256 of those two files, GNU `sha256sum` format (`hash  filename`). |

The script checks `--help` (`serve` absent on the CLI binary, present on the web binary), checks that the serve stub string is only in the web binary, runs `init` and `status` with each binary in a temp directory, and checks the checksum file. `nim c -r tests/test_package.nim` runs that script for the host slug and checks the same outputs again.

```sh
./scripts/package-release.sh linux-amd64
(cd dist && sha256sum -c SHA256SUMS.txt)
./dist/Forrest-cli-linux-amd64 --help
./dist/Forrest-web-linux-amd64 --help
```

On macOS, `shasum -a 256 -c SHA256SUMS.txt` checks the same file.

## GitHub Actions

`.github/workflows/build-binaries.yml` runs on `push` and `pull_request` targeting `main` or `testing`.

The `build` job uses Nim `2.2.4` on `ubuntu-latest` (`linux-amd64`), `macos-latest` (`macos-arm64`), and `windows-latest` (`windows-amd64`). Each runner runs `scripts/check-lines.sh`, `scripts/check-git-guards.sh`, and `nimble test`, then `scripts/package-release.sh`, and uploads `forrest-<slug>` (`Forrest-cli-*`, `Forrest-web-*`, and that runner's `SHA256SUMS.txt`).

The `bundle` job runs on every workflow run, including pull requests. It collects the six binaries and uploads `forrest-binaries` with one `SHA256SUMS.txt` covering all of them.

The `publish-binaries` job runs only on `push` to `main` or `testing`. It deletes and recreates the rolling release so the tag points at that commit:

| branch | tag | GitHub release |
| --- | --- | --- |
| `main` | `latest-main` | marked Latest |
| `testing` | `latest-testing` | pre-release |

Assets are the six binaries plus `SHA256SUMS.txt`. After downloading a release, `sha256sum -c SHA256SUMS.txt` checks every file.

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

`FORREST_GLOBAL_CONFIG` is a CLI override, not a server setting. When it is set, `Forrest config --global` uses that file instead of `~/.forrestconfig.json`. Tests point it at a temporary file.

Do not commit `.Forrest/` directories, `forrest-data/`, `*.db`, secrets, or compiled binaries. `scripts/check-git-guards.sh` rejects a tracked or staged `PLAN.md`, `EXTMPLT.md`, or `history/`.
