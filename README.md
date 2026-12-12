# Forrest

**Version 1.0.2**

Forrest is a fast, Git-inspired version control system written in Nim that treats individual files and their histories as first-class objects. It ships both as a standalone CLI and as an optional self-hosted web hub (`Forrest-web`) with repository browsing, diffs, HTTP sync, issues, pull requests, moderation tools, and live UI customization.

> **Can I use Forrest alongside Git?** Yes — Forrest stores its metadata in `.Forrest/`, so you can run both in the same repository by adding `.Forrest/` to your `.gitignore`.

## Why Forrest?

Git is great at what it does, but working with single files inside massive repositories can get painfully slow when the entire repository tree is treated as one giant snapshot. Forrest tracks per-file object IDs (`OID`s) directly, keeping single-file history lookups, file rollbacks, sparse single-file clones, and commits snappy even in repositories with tens of millions of files.

## Benchmarks

Measured on an Intel Core Ultra 5 125H (18 threads), 30 GB RAM, NVMe SSD, comparing **Forrest 1.0.2** vs **Git 2.43.0** with default configuration for both tools (median of 3 runs).

### Linux Kernel (`torvalds/linux` — 97,401 entries, 1.68 GB)

97,295 regular files, 6,336 directories, 94 file symlinks, and 12 directory symlinks:

| Task | Git 2.43.0 (s) | Forrest 1.0.2 (s) | Forrest / Git | Git RSS (MiB) | Forrest RSS (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: |
| `init` | 0.010 | **0.000** | — | 3.90 | 3.36 |
| `add .` (97,401 entries) | 22.990 | **8.790** | **0.38x** | 39.80 | 391.11 |
| `status` (everything staged) | 0.330 | 0.350 | 1.06x | 39.74 | 125.27 |
| `commit` (initial, 97,401 entries) | 8.590 | **0.920** | **0.11x** | 106.88 | 206.83 |
| `status` (clean) | 0.170 | 0.190 | 1.12x | 29.95 | 78.73 |
| `diff` (1 dirty file, `init/main.c`) | 0.010 | **0.000** | **<0.5x** | 29.63 | **4.06** |
| `add` (1 file, `init/main.c`) | 0.250 | **0.140** | **0.56x** | 29.52 | 43.11 |
| `status` (1 file staged) | 0.280 | **0.200** | **0.71x** | 29.89 | 78.79 |
| `commit` (1 file) | 0.360 | **0.020** | **0.06x** | 30.02 | 32.44 |
| `log --oneline -5` | 0.000 | 0.000 | — | 4.77 | **3.59** |
| `diff HEAD~1 HEAD -- init/main.c` | 0.000 | 0.000 | — | 5.16 | **4.07** |

- **Metadata directory size** (2 commits, loose objects): **Forrest `.Forrest`** `335.2 MiB` vs **Git `.git`** `369.8 MiB` (**9.4% smaller**).

### Chromium (`chromium/src` — 524,604 entries, 4.57 GB)

524,584 regular files, 47,531 directories, 19 file symlinks, and 1 directory symlink across `100`, `1,000`, and `10,000` clustered (`c*`) and repo-wide scattered (`s*`) multi-file edits:

| Task | Git 2.43.0 (s) | Forrest 1.0.2 (s) | Forrest / Git | Git RSS (MiB) | Forrest RSS (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: |
| `add .` (524,604 entries) | 169.770 | **61.690** | **0.36x** | 182.24 | 1,858.43 |
| `commit` (initial, + Git `104s` auto-gc) | 32.190 | **7.100** | **0.22x** | 462.81 | 1,293.88 |
| `status` (clean, 524,604 entries) | 1.080 | 1.330 | 1.23x | 183.81 | 516.54 |
| `add .` (`c100` / `s100`, 100 dirty) | 2.450 / 2.530 | **1.450 / 1.430** | **0.59x / 0.57x** | 183.73 | 440.64 |
| `commit` (`c100`, 100 clustered files) | 1.440 | **0.520** | **0.36x** | 185.27 | 217.61 |
| `diff HEAD~1 HEAD` (`c1000`, 1,000 files) | 0.030 | **0.030** | **1.00x** | 18.18 | **6.88** |
| `add .` (`c10000` / `s10000`, 10,000 dirty) | 2.190 / 2.590 | **1.600 / 1.730** | **0.73x / 0.67x** | 183.68 | 457.32 |
| `commit` (`c10000`, 10,000 clustered files) | 1.620 | **0.970** | **0.60x** | 184.46 | 235.16 |
| `commit` (`s10000`, 10,000 scattered files) | 2.290 (+2.69s gc) | 4.540 | 1.98x (**0.91x** w/ gc) | 685.55 | **302.13** |
| `diff HEAD~1 HEAD` (`s10000`, 10,000 files) | 0.820 | 1.050 | 1.28x | 602.29 | **40.06** |

## Quick Start (CLI)

Initialize a repository, set your identity, and make your first commit:

```sh
Forrest init
Forrest config --set user.name "Your Name"
Forrest config --set user.email "you@example.com"

Forrest add .
Forrest status
Forrest commit -m "Initial commit"
```

Common everyday commands:

```sh
# Inspect commit history, diffs, and per-file OID history
Forrest log --oneline
Forrest diff
Forrest show_oid_history -f path/to/file.txt

# Work with branches, tags, and stashes
Forrest checkout -t feature/login --create
Forrest merge -t feature/login
Forrest tag v1.0.0 -m "First release"
Forrest stash push -m "work in progress"

# Sync with a remote Forrest server (full or sparse single-file clone)
Forrest set_remote -r origin --remoteorigin http://127.0.0.1:7070/api/v1/repos/alice/demo
Forrest push origin main
Forrest clone_file_sparse -r http://127.0.0.1:7070/api/v1/repos/alice/demo -f README.md
```

Need to ignore build artifacts or local files? Add a `.clearing` file in your repo root — it supports standard `.gitignore`-style patterns (`dir/`, `**`, globs, and `!` negations), and `.Forrest/` and `.git/` are always ignored automatically.

For the complete command list (including `restore`, `reset`, `revert`, `blame`, `grep`, `cherry_pick`, `rebase`, hooks, and all flags), see the **[CLI Reference](docs/cli.md)**.

## Self-Hosted Web Hub (`Forrest-web`)

When built with web support (`-d:forrestWeb`), Forrest includes `Forrest serve`: a lightweight, self-contained repository hub backed by SQLite with no frontend build step or external runtime required.

Highlights:

- **Repository browser & per-file history** — browse trees, files, blame annotations, code search, unified/split diffs, and Forrest's per-file OID timeline.
- **HTTP remote sync** — push, pull, fetch, full clone, and sparse single-file clones using Personal Access Tokens (`fpat_*`).
- **Issues & Pull Requests** — labels, comments, thread locking, compare views, and server-side 3-way merges.
- **Admin & Moderation console (`/admin`)** — user roles, suspensions, repo archiving/quarantine, abuse report queue, comment redaction, and an append-only audit log.
- **Live Switches (`/admin/switches`)** — customize site branding, announcement banners, theme colors, fonts, layout density, diff defaults, and feature toggles on the fly without restarting the server.

### Default Repository Browser

![Forrest web repository browser with default dark theme](docs/images/web-repo-default.png)

### Live Branding, Theme & Feature Switches

Changes saved in `/admin/switches` apply immediately across the site (here showing custom branding, an announcement banner, a custom purple/orange palette, compact density, and hidden Issues tab):

![Forrest web repository browser after applying live Switches customization](docs/images/web-repo-switches.png)

### Commit View with Default Split Diffs

![Forrest web commit detail view with side-by-side split diff enabled via Switches](docs/images/web-commit-split-diff.png)

### Running the Web Hub Locally

```sh
nimble buildWeb
./scripts/dev-serve.sh
```

Then open `http://127.0.0.1:7070`. The first registered account automatically becomes the site administrator. For production setup, environment variables, and reverse-proxy tips, see **[Deployment & Hosting](docs/deploy.md)**.

## Installation & Building from Source

### Prebuilt Binaries

Prebuilt binaries for **Linux (`x86_64`)**, **macOS (`arm64`)**, and **Windows (`x86_64`)** are published on the GitHub Releases page in two flavors:

- **`Forrest-cli`** — lean, standalone CLI binary with local VCS commands and HTTP sync (no web server or SQLite included).
- **`Forrest-web`** — full CLI plus the built-in `Forrest serve` web hub.

### Building Locally

You'll need **Nim `2.2.4` or newer** with `nimble`:

```sh
# Build the standalone CLI (./Forrest)
nimble buildCli

# Build the CLI + web hub (./Forrest-web)
nimble buildWeb

# Build both flavors and run the test suite
nimble test
```

Check **[Deployment & Hosting](docs/deploy.md)** for release packaging scripts, checksum verification, and server configuration.

## Documentation

- **[CLI Reference](docs/cli.md)** — every command, flag, `.Forrest/` storage layout, `.clearing` rules, and hooks.
- **[HTTP API](docs/api.md)** — REST `/api/v1` endpoints, authentication, Personal Access Tokens, and HTTP sync protocol.
- **[Deployment & Hosting](docs/deploy.md)** — running `Forrest serve`, environment variables, admin bootstrap, and release binaries.
- **[Live UI Switches](docs/switches.md)** — full catalog of all 39 branding, theme, layout, and feature switches.

## Contributing

If you'd like to contribute, please open an issue to discuss what you plan to change before submitting a pull request — even for small typo fixes.
