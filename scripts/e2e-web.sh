#!/usr/bin/env bash
# End-to-end verification: CLI-only Forrest <-> Forrest-web HTTP sync + live Switches + restart persistence.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/forrest-e2e.XXXXXX")"
server_pid=""

cleanup() {
  if [[ -n "$server_pid" ]] && kill -0 "$server_pid" 2>/dev/null; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

cli_bin="$tmp_dir/Forrest"
web_bin="$tmp_dir/Forrest-web"

echo "[e2e] Building CLI-only and Web-enabled binaries..."
nim c -d:release --opt:speed --threads:on --hints:off -o:"$cli_bin" Forrest.nim
nim c -d:release --opt:speed --hints:off -d:forrestWeb --threads:on -o:"$web_bin" Forrest.nim

port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
base_url="http://127.0.0.1:${port}"
data_dir="$tmp_dir/data"
mkdir -p "$data_dir"

start_server() {
  FORREST_LISTEN_ADDR="127.0.0.1" \
  FORREST_LISTEN_PORT="$port" \
  FORREST_DATA_DIR="$data_dir" \
  FORREST_WEB_DIR="$root/web" \
  FORREST_STORE="sqlite" \
  FORREST_SECRET_KEY="e2e-test-secret-key-at-least-32-bytes-long" \
  FORREST_RATE_LIMIT_RPM="0" \
  "$web_bin" serve >"$tmp_dir/server.log" 2>&1 &
  server_pid=$!

  for _ in $(seq 1 50); do
    if curl -fsS "${base_url}/healthz" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
  done
  echo "[e2e] Server failed to start:" >&2
  cat "$tmp_dir/server.log" >&2
  exit 1
}

stop_server() {
  if [[ -n "$server_pid" ]] && kill -0 "$server_pid" 2>/dev/null; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  server_pid=""
}

echo "[e2e] Starting Forrest-web on ${base_url}..."
start_server

cookie_jar="$tmp_dir/cookies.txt"

echo "[e2e] Registering admin, creating PAT and repository..."
reg_json="$(curl -fsS -c "$cookie_jar" -X POST "${base_url}/api/v1/auth/register" \
  -H "Content-Type: application/json" \
  -d '{"username":"admin","email":"admin@e2e.test","password":"adminpassword123"}')"
csrf="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["csrf_token"])' "$reg_json")"

pat_json="$(curl -fsS -b "$cookie_jar" -X POST "${base_url}/api/v1/auth/tokens" \
  -H "Content-Type: application/json" \
  -H "X-CSRF-Token: ${csrf}" \
  -d '{"name":"e2e-cli","scopes":["repo:read","repo:write"],"expires_days":0}')"
pat="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["token"])' "$pat_json")"

curl -fsS -b "$cookie_jar" -X POST "${base_url}/api/v1/repos" \
  -H "Content-Type: application/json" \
  -H "X-CSRF-Token: ${csrf}" \
  -d '{"name":"e2e-repo","description":"End-to-end sync repo","is_private":false}' >/dev/null

echo "[e2e] Pushing commit from CLI-only Forrest to Forrest-web..."
work_a="$tmp_dir/work_a"
mkdir -p "$work_a/src"
cat >"$work_a/README.md" <<'EOF'
# E2E Repo
Synced between CLI-only Forrest and Forrest-web.
EOF
echo 'echo "e2e ok"' >"$work_a/src/main.nim"

(
  cd "$work_a"
  "$cli_bin" init >/dev/null
  "$cli_bin" config user.name "E2E Admin" >/dev/null
  "$cli_bin" config user.email "admin@e2e.test" >/dev/null
  "$cli_bin" add README.md src/main.nim >/dev/null
  "$cli_bin" commit --message="Initial E2E commit" >/dev/null
  "$cli_bin" set_remote --remotename=origin --remoteorigin="${base_url}/api/v1/repos/admin/e2e-repo" >/dev/null
  FORREST_TOKEN="$pat" "$cli_bin" push origin main >/dev/null
)

echo "[e2e] Cloning back via CLI-only Forrest (full + sparse)..."
work_b="$tmp_dir/work_b"
mkdir -p "$work_b"
(
  cd "$work_b"
  "$cli_bin" clone_repo --remoterepotag="${base_url}/api/v1/repos/admin/e2e-repo" >/dev/null
  grep -q 'e2e ok' src/main.nim
)

hosted="$data_dir/repos/admin/e2e-repo.Forrest"
for repo in "$work_a/.Forrest" "$work_b/.Forrest" "$hosted"; do
  test -f "$repo/FORMAT"
  test -f "$repo/storage/data.mdb"
  test ! -d "$repo/objects"
  test ! -d "$repo/trees"
  test ! -d "$repo/histories"
done
oid_a="$(cd "$work_a" && "$cli_bin" log --oneline --limit=1 | awk '{print $1}')"
oid_b="$(cd "$work_b" && "$cli_bin" log --oneline --limit=1 | awk '{print $1}')"
test -n "$oid_a"
test "$oid_a" = "$oid_b"

work_sparse="$tmp_dir/work_sparse"
mkdir -p "$work_sparse"
(
  cd "$work_sparse"
  "$cli_bin" clone_file_sparse --remoterepotag="${base_url}/api/v1/repos/admin/e2e-repo" --fileandpath="src/main.nim" >/dev/null
  test -f src/main.nim
  test ! -f README.md
)

echo "[e2e] Testing Switches CSS injection rejection and live updates..."
inj_status="$(curl -s -o "$tmp_dir/inj.json" -w "%{http_code}" -b "$cookie_jar" \
  -X PATCH "${base_url}/api/v1/admin/switches" \
  -H "Content-Type: application/json" \
  -H "X-CSRF-Token: ${csrf}" \
  -d '{"updates":{"theme.bg_primary":"#fff; body{display:none}"}}')"
test "$inj_status" = "400"
grep -q '"switch.invalid_value"' "$tmp_dir/inj.json"

etag1="$(curl -fsS -D - -o /dev/null "${base_url}/assets/switches.css" | awk -F': ' 'tolower($1)=="etag"{gsub(/\r/,"",$2); print $2}')"
test -n "$etag1"
code_304="$(curl -s -o /dev/null -w "%{http_code}" -H "If-None-Match: ${etag1}" "${base_url}/assets/switches.css")"
test "$code_304" = "304"

curl -fsS -b "$cookie_jar" -X PATCH "${base_url}/api/v1/admin/switches" \
  -H "Content-Type: application/json" \
  -H "X-CSRF-Token: ${csrf}" \
  -d '{"updates":{"branding.site_title":"E2E Hub","branding.announcement_enabled":true,"branding.announcement_text":"Live banner","theme.accent_color":"#ff6b35","theme.density":"compact","features.allow_registration":false,"features.issues_enabled":false,"features.allow_raw_download":false,"ui.diff_style":"split"}}' >/dev/null

css_body="$(curl -fsS "${base_url}/assets/switches.css")"
grep -q -- '--accent-color: #ff6b35;' <<<"$css_body"
grep -q -- '--density: compact;' <<<"$css_body"

repo_html="$(curl -fsS "${base_url}/admin/e2e-repo")"
grep -q 'E2E Hub' <<<"$repo_html"
grep -q 'Live banner' <<<"$repo_html"
if grep -q '/admin/e2e-repo/issues' <<<"$repo_html"; then
  echo "[e2e] Expected Issues tab to be hidden when issues_enabled=false" >&2
  exit 1
fi

reg_code="$(curl -s -o /dev/null -w "%{http_code}" -X POST "${base_url}/api/v1/auth/register" \
  -H "Content-Type: application/json" \
  -d '{"username":"blocked","email":"blocked@e2e.test","password":"blockedpass123"}')"
test "$reg_code" = "403"

iss_code="$(curl -s -o /dev/null -w "%{http_code}" "${base_url}/api/v1/repos/admin/e2e-repo/issues")"
test "$iss_code" = "403"

raw_code="$(curl -s -o /dev/null -w "%{http_code}" "${base_url}/api/v1/repos/admin/e2e-repo/raw?ref=main&path=src/main.nim")"
test "$raw_code" = "403"

echo "[e2e] Restarting Forrest-web to verify SQLite switch persistence..."
stop_server
start_server

curl -fsS "${base_url}/assets/switches.css" | grep -q -- '--accent-color: #ff6b35;'
test "$(curl -s -o /dev/null -w "%{http_code}" "${base_url}/api/v1/repos/admin/e2e-repo/issues")" = "403"

echo "[e2e] Resetting switches and verifying audit log..."
login_json="$(curl -fsS -c "$cookie_jar" -X POST "${base_url}/api/v1/auth/login" \
  -H "Content-Type: application/json" \
  -d '{"username_or_email":"admin","password":"adminpassword123"}')"
csrf="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["csrf_token"])' "$login_json")"

curl -fsS -b "$cookie_jar" -X POST "${base_url}/api/v1/admin/switches/reset" \
  -H "Content-Type: application/json" \
  -H "X-CSRF-Token: ${csrf}" \
  -d '{"keys":[]}' >/dev/null

curl -fsS "${base_url}/assets/switches.css" | grep -q -- '--accent-color: #3fb950;'
test "$(curl -s -o /dev/null -w "%{http_code}" "${base_url}/api/v1/repos/admin/e2e-repo/issues")" = "200"

audit_json="$(curl -fsS -b "$cookie_jar" "${base_url}/api/v1/admin/audit?action=admin.switches")"
grep -q 'admin.switches.update' <<<"$audit_json"
grep -q 'admin.switches.reset' <<<"$audit_json"

echo "[e2e] All end-to-end CLI-only <-> Forrest-web + Switches checks passed."
