#!/usr/bin/env bash
# Fail if PLAN.md, EXTMPLT.md, history/, bench/, or vendorchanges/ is tracked or staged.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "not a git repository" >&2
  exit 1
fi

status=0

is_forbidden() {
  case "$1" in
    PLAN.md|EXTMPLT.md|history|history/*|bench|bench/*|vendorchanges|vendorchanges/*) return 0 ;;
    *) return 1 ;;
  esac
}

report() {
  echo "$1"
  status=1
}

while IFS= read -r path; do
  [[ -z "$path" ]] && continue
  if is_forbidden "$path"; then
    report "tracked: ${path}"
  fi
done < <(git ls-files -- PLAN.md EXTMPLT.md history history/ bench bench/ vendorchanges vendorchanges/)

while IFS= read -r path; do
  [[ -z "$path" ]] && continue
  if is_forbidden "$path"; then
    report "staged: ${path}"
  fi
done < <(git diff --cached --name-only -- PLAN.md EXTMPLT.md history history/ bench bench/ vendorchanges vendorchanges/)

if (( status == 0 )); then
  echo "git guards ok"
fi
exit "$status"
