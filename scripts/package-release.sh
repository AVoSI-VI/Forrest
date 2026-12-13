#!/usr/bin/env bash
# Compile both Forrest release binaries for one platform slug into dist/.
# dist/ is replaced with Forrest-cli-<slug>, Forrest-web-<slug>, and SHA256SUMS.txt.
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: scripts/package-release.sh <platform-slug>" >&2
  exit 2
fi

slug="$1"
case "$slug" in
  linux-amd64|macos-arm64|windows-amd64) ;;
  *)
    echo "unsupported platform slug: $slug" >&2
    echo "expected linux-amd64, macos-arm64, or windows-amd64" >&2
    exit 2
    ;;
esac

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

if [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ]]; then
  export MSYS2_ARG_CONV_EXCL='*'
fi

ext=""
if [[ "$slug" == windows-* ]]; then
  ext=".exe"
fi

dist="$root/dist"
rm -rf "$dist"
mkdir -p "$dist" nimcache

cli="dist/Forrest-cli-${slug}${ext}"
web="dist/Forrest-web-${slug}${ext}"

if ! command -v nim >/dev/null 2>&1; then
  echo "nim is not on PATH" >&2
  exit 1
fi

nimble install --depsOnly --accept

nim c -d:release --opt:speed --threads:on --hints:off \
  --nimcache:nimcache/pkg-cli \
  -o:"$cli" \
  Forrest.nim

nim c -d:release --opt:speed --hints:off \
  -d:forrestWeb --threads:on \
  --nimcache:nimcache/pkg-web \
  -o:"$web" \
  Forrest.nim

help_has() {
  local cmd="$1"
  local line
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    if [[ "$line" == "$cmd" || "$line" == "$cmd "* ]]; then
      return 0
    fi
  done
  return 1
}

cli_help="$("$cli" --help 2>&1)"
if help_has serve <<< "$cli_help"; then
  echo "Forrest-cli lists serve" >&2
  exit 1
fi

web_help="$("$web" --help 2>&1)"
if ! help_has serve <<< "$web_help"; then
  echo "Forrest-web does not list serve" >&2
  exit 1
fi

marker="FORREST_LISTEN_ADDR"
if grep -a -q -F "$marker" "$cli"; then
  echo "CLI binary contains web server symbols" >&2
  exit 1
fi
if ! grep -a -q -F "$marker" "$web"; then
  echo "web binary is missing web server symbols" >&2
  exit 1
fi

web_serve_help="$("$web" serve --help 2>&1)"
if [[ "$web_serve_help" != *"port"* ]]; then
  echo "Forrest-web serve --help did not print serve options" >&2
  exit 1
fi

if "$cli" serve >/dev/null 2>&1; then
  echo "Forrest-cli serve unexpectedly succeeded" >&2
  exit 1
fi

smoke_worktree() {
  local bin="$1"
  local label="$2"
  local dir init_out status_out
  dir="$(mktemp -d)"
  init_out="$(cd "$dir" && "$bin" init)"
  if [[ "$init_out" != *"Initalized empty Forrest repository"* ]]; then
    echo "$label init failed: $init_out" >&2
    rm -rf "$dir"
    exit 1
  fi
  if [[ ! -f "$dir/.Forrest/storage/data.mdb" || ! -f "$dir/.Forrest/FORMAT" ]]; then
    echo "$label init did not create FORMAT and storage/data.mdb" >&2
    rm -rf "$dir"
    exit 1
  fi
  status_out="$(cd "$dir" && "$bin" status)"
  if [[ "$status_out" != *"Staged:"* || "$status_out" != *"Untracked:"* ]]; then
    echo "$label status failed: $status_out" >&2
    rm -rf "$dir"
    exit 1
  fi
  rm -rf "$dir"
}

assert_no_liblmdb() {
  local bin="$1"
  local out=""
  if command -v ldd >/dev/null 2>&1 && ldd "$bin" >/dev/null 2>&1; then
    out="$(ldd "$bin" 2>/dev/null || true)"
  elif command -v otool >/dev/null 2>&1; then
    out="$(otool -L "$bin" 2>/dev/null || true)"
  elif command -v dumpbin >/dev/null 2>&1; then
    out="$(dumpbin /dependents "$bin" 2>/dev/null || true)"
  else
    return 0
  fi
  if grep -qi lmdb <<<"$out"; then
    echo "$bin links liblmdb" >&2
    echo "$out" >&2
    exit 1
  fi
}

assert_no_liblmdb "$root/$cli"
assert_no_liblmdb "$root/$web"
smoke_worktree "$root/$cli" "Forrest-cli"
smoke_worktree "$root/$web" "Forrest-web"

sha256_of() {
  local f="$1"
  local hash
  if command -v sha256sum >/dev/null 2>&1; then
    hash="$(sha256sum -- "$f" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    hash="$(shasum -a 256 -- "$f" | awk '{print $1}')"
  else
    local win="$f"
    if command -v cygpath >/dev/null 2>&1; then
      win="$(cygpath -w "$f")"
    fi
    hash="$(powershell.exe -NoProfile -Command "(Get-FileHash -Algorithm SHA256 -LiteralPath '$win').Hash.ToLower()")"
  fi
  hash="${hash//$'\r'/}"
  printf '%s\n' "$hash"
}

cli_name="$(basename "$cli")"
web_name="$(basename "$web")"
{
  printf '%s  %s\n' "$(sha256_of "$cli")" "$cli_name"
  printf '%s  %s\n' "$(sha256_of "$web")" "$web_name"
} > dist/SHA256SUMS.txt

while read -r hash name; do
  [[ -z "${hash:-}" ]] && continue
  got="$(sha256_of "dist/$name")"
  if [[ "$got" != "$hash" ]]; then
    echo "checksum mismatch for $name" >&2
    exit 1
  fi
done < dist/SHA256SUMS.txt

echo "packaged $cli_name and $web_name"
