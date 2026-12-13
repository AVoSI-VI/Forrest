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
| `init` | 0.000 | 0.000 | — | 3.90 | 3.93 |
| `add .` (97,401 entries) | 18.330 | **8.770** | **0.48x** | 40.29 | 394.34 |
| `status` (everything staged) | 0.160 | 0.340 | 2.12x | 39.84 | 125.90 |
| `commit` (initial, 97,401 entries) | 5.580 | **0.530** | **0.09x** | 106.72 | 295.51 |
| `status` (clean) | 0.120 | 0.190 | 1.58x | 29.82 | 79.35 |
| `diff` (1 dirty file, `init/main.c`) | 0.010 | **0.000** | **<0.5x** | 29.70 | **4.34** |
| `add` (1 file, `init/main.c`) | 0.080 | **0.040** | **0.50x** | 29.36 | 43.78 |
| `status` (1 file staged) | 0.180 | 0.190 | 1.06x | 29.67 | 79.67 |
| `commit` (1 file) | 0.090 | **0.010** | **0.11x** | 30.18 | **19.27** |
| `log --oneline -5` | 0.000 | 0.000 | — | 4.50 | **3.94** |
| `diff HEAD~1 HEAD -- init/main.c` | 0.000 | 0.000 | — | 5.07 | **4.61** |

- **Metadata directory size** (2 commits, loose objects): **Forrest `.Forrest`** `335.2 MiB` vs **Git `.git`** `369.8 MiB` (**9.4% smaller**).

### Chromium (`chromium/src` — 524,604 entries, 4.57 GB)

524,584 regular files, 47,531 directories, 19 file symlinks, and 1 directory symlink across `100`, `1,000`, and `10,000` clustered (`c*`) and repo-wide scattered (`s*`) multi-file edits:

| Task | Git 2.43.0 (s) | Forrest 1.0.2 (s) | Forrest / Git | Git RSS (MiB) | Forrest RSS (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: |
| `add .` (524,604 entries) | 173.150 | **76.260** | **0.44x** | 182.42 | 1,846.68 |
| `commit` (initial, + Git `128s` auto-gc) | 29.310 | **3.860** | **0.13x** | 462.75 | 1,561.34 |
| `status` (clean, 524,604 entries) | 1.160 | 1.350 | 1.16x | 183.95 | 516.73 |
| `add .` (`c100` / `s100`, 100 dirty) | 1.330 / 2.420 | 1.430 / **1.420** | 1.08x / **0.59x** | 183.63 / 183.61 | 441.64 / 440.38 |
| `commit` (`c100`, 100 clustered files) | 0.940 | **0.170** | **0.18x** | 185.05 | **121.86** |
| `diff HEAD~1 HEAD` (`c1000`, 1,000 files) | 0.030 | **0.030** | **1.00x** | 18.29 | **7.48** |
| `add .` (`c10000` / `s10000`, 10,000 dirty) | 2.160 / 3.480 | **1.590 / 1.770** | **0.74x / 0.51x** | 183.81 / 183.61 | 457.62 / 456.33 |
| `commit` (`c10000`, 10,000 clustered files) | 0.960 | 1.930 | 2.01x | 184.34 | **169.04** |
| `commit` (`s10000`, 10,000 scattered files) | 3.340 (+2.70s gc) | **1.700** | **0.51x** (**0.28x** w/ gc) | 637.61 | **525.77** |
| `diff HEAD~1 HEAD` (`s10000`, 10,000 files) | 0.820 | 1.490 | 1.82x | 554.20 | **40.36** |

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
