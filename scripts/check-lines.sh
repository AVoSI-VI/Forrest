#!/usr/bin/env bash
# Warn at 500 lines and fail at 1000. Skips PLAN.md and EXTMPLT.md.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

warn_at=500
fail_at=1000
status=0
warned=0

scan_file() {
  local f="$1"
  local base lines
  base="$(basename "$f")"
  if [[ "$base" == "PLAN.md" || "$base" == "EXTMPLT.md" ]]; then
    return
  fi
  lines="$(wc -l < "$f")"
  lines="${lines//[[:space:]]/}"
  if (( lines >= fail_at )); then
    echo "E ${lines} ${f}"
    status=1
  elif (( lines >= warn_at )); then
    echo "W ${lines} ${f}"
    warned=1
  fi
}

if [[ -f Forrest.nim ]]; then
  scan_file Forrest.nim
fi

roots=(TYPEDEFS lib cli server web tests scripts docs .github)
exts=(nim js css html sh yml yaml md)
for dir in "${roots[@]}"; do
  [[ -d "$dir" ]] || continue
  for ext in "${exts[@]}"; do
    while IFS= read -r -d '' f; do
      scan_file "$f"
    done < <(find "$dir" -type f -name "*.${ext}" -print0)
  done
done

if (( status == 0 && warned == 0 )); then
  echo "line check ok"
fi
exit "$status"
