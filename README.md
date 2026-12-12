# Forrest

**Version 1.0.2**

Forrest is a fast, Git-inspired version control system written in Nim that treats individual files and their histories as first-class objects. It ships both as a standalone CLI and as an optional self-hosted web hub (`Forrest-web`) with repository browsing, diffs, HTTP sync, issues, pull requests, moderation tools, and live UI customization.

> **Can I use Forrest alongside Git?** Yes — Forrest stores its metadata in `.Forrest/`, so you can run both in the same repository by adding `.Forrest/` to your `.gitignore`.

## Why Forrest?

Git is great at what it does, but working with single files inside massive repositories can get painfully slow when the entire repository tree is treated as one giant snapshot. Forrest tracks per-file object IDs (`OID`s) directly, keeping single-file history lookups, file rollbacks, sparse single-file clones, and commits snappy even in repositories with tens of millions of files (original Python benchmarks completed commits in under 30 seconds on a 25-million-file repo, and the Nim rewrite takes it further with sharded, compressed object storage).

## Benchmarks

Head-to-head comparison of **Forrest 1.0.2** vs **Git 2.43.0** on the Linux kernel worktree (`torvalds/linux`, **97,401 entries**: 97,295 regular files, 6,336 directories, 94 file symlinks, 12 directory symlinks, ~1.68 GB). Measured on an Intel Core Ultra 5 125H (18 threads), 30 GB RAM, NVMe SSD, with default configuration for both tools (median of 3 runs):

| Task | Git 2.43.0 (s) | Forrest 1.0.2 (s) | Forrest / Git | Git RSS (MiB) | Forrest RSS (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: |
| `init` | 0.000 | 0.000 | — | 3.89 | 3.87 |
| `add .` (97,401 entries) | 18.210 | **8.770** | **0.48x** | 40.07 | 394.40 |
| `status` (everything staged) | 0.160 | 0.530 | 3.31x | 39.77 | 118.15 |
| `commit` (initial, 97,401 entries) | 5.320 | **0.820** | **0.15x** | 106.86 | 163.29 |
| `status` (clean) | 0.150 | 0.500 | 3.33x | 29.81 | 100.76 |
| `diff` (1 dirty file, `init/main.c`) | 0.010 | **0.000** | **<0.5x** | 29.61 | 4.69 |
| `add` (1 file, `init/main.c`) | 0.070 | 0.170 | 2.43x | 29.34 | 72.97 |
| `status` (1 file staged) | 0.220 | 0.500 | 2.27x | 29.85 | 100.91 |
| `commit` (1 file) | 0.070 | **0.000** | **<0.1x** | 30.09 | 4.67 |
| `log --oneline -5` | 0.000 | 0.000 | — | 4.60 | 4.19 |
| `diff HEAD~1 HEAD -- init/main.c` | 0.000 | 0.000 | — | 5.06 | 5.50 |

**Metadata directory size** (after 2 commits, loose objects, 0 packs):

- **Git `.git`**: `369.8 MiB` (`387,748,733` bytes, 103,094 files)
- **Forrest `.Forrest`**: **`327.9 MiB`** (`343,853,735` bytes, 103,076 files — **11.3% smaller**)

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
