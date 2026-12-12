#!/usr/bin/env bash
# Build and launch Forrest-web locally for development and manual checks.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

export FORREST_LISTEN_ADDR="${FORREST_LISTEN_ADDR:-127.0.0.1}"
export FORREST_LISTEN_PORT="${FORREST_LISTEN_PORT:-7070}"
export FORREST_DATA_DIR="${FORREST_DATA_DIR:-$root/forrest-data}"
export FORREST_WEB_DIR="${FORREST_WEB_DIR:-$root/web}"
export FORREST_STORE="${FORREST_STORE:-sqlite}"
export FORREST_SECRET_KEY="${FORREST_SECRET_KEY:-dev-local-forrest-secret-key-change-me-32bytes}"

nim c -d:release --opt:speed --hints:off -d:forrestWeb --threads:on -o:Forrest-web Forrest.nim
exec "$root/Forrest-web" serve
