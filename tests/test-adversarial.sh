#!/usr/bin/env bash
# ==============================================================================
# Shaida Adversarial & Failure-Path Test Suite
# ==============================================================================
# Tests edge cases, malicious inputs, failure propagation, corrupted archives,
# and safety abort mechanisms across Shaida V1 engines.
# ==============================================================================
set -Eeuo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATLAS_ROOT="$(cd "${TEST_DIR}/.." && pwd)"

PASSED=0
FAILED=0

TMP_WORKSPACE="$(mktemp -d)"
cleanup() {
  rm -rf "${TMP_WORKSPACE}"
}
trap cleanup EXIT

assert_exit_code() {
  local expected="$1"
  local cmd="$2"
  local desc="$3"
  
  set +e
  eval "${cmd}" >/dev/null 2>&1
  local code=$?
  set -e
  
  if [ "${code}" -eq "${expected}" ]; then
    printf "  \033[32m✓ PASS\033[0m: %s (exit code %d)\n" "${desc}" "${code}"
    PASSED=$((PASSED + 1))
  else
    printf "  \033[31m✗ FAIL\033[0m: %s (expected %d, got %d)\n" "${desc}" "${expected}" "${code}"
    FAILED=$((FAILED + 1))
  fi
}

printf "\n\033[1m\033[35m=== Running Shaida Adversarial & Failure-Path Tests ===\033[0m\n\n"

# ------------------------------------------------------------------------------
# 1. Malicious Input & Command Injection Tests
# ------------------------------------------------------------------------------
printf "\033[1m[1. Injection & Malicious Argument Handling]\033[0m\n"

PWN_FILE="${TMP_WORKSPACE}/pwned_marker"
MALICIOUS_APP="test;\$(touch ${PWN_FILE});"
DUMMY_BACKUP="${TMP_WORKSPACE}/dummy.sql.gz"
echo "MOCK" | gzip -9 > "${DUMMY_BACKUP}"

assert_exit_code 1 "${ATLAS_ROOT}/scripts/backup.sh --app='${MALICIOUS_APP}' --config=${ATLAS_ROOT}/config/apps.example.yml" "backup.sh rejects command injection app name"
assert_exit_code 1 "${ATLAS_ROOT}/scripts/health-check.sh --app='${MALICIOUS_APP}' --config=${ATLAS_ROOT}/config/apps.example.yml" "health-check.sh rejects command injection app name"
assert_exit_code 1 "${ATLAS_ROOT}/scripts/deploy.sh --app='${MALICIOUS_APP}' --config=${ATLAS_ROOT}/config/apps.example.yml" "deploy.sh rejects command injection app name"
assert_exit_code 1 "${ATLAS_ROOT}/scripts/restore.sh --app='${MALICIOUS_APP}' --file=${DUMMY_BACKUP} --allow-external-file --config=${ATLAS_ROOT}/config/apps.example.yml" "restore.sh rejects command injection app name"

if [ -f "${PWN_FILE}" ]; then
  printf "  \033[31m✗ FAIL\033[0m: Command injection executed! Marker file was created.\n"
  FAILED=$((FAILED + 1))
else
  printf "  \033[32m✓ PASS\033[0m: Command injection was safely prevented (no marker created)\n"
  PASSED=$((PASSED + 1))
fi

# ------------------------------------------------------------------------------
# 2. Path Traversal & External File Tests
# ------------------------------------------------------------------------------
printf "\n\033[1m[2. Path Traversal & File Boundary Resistance]\033[0m\n"

assert_exit_code 1 "${ATLAS_ROOT}/scripts/backup.sh --app='../../etc/passwd' --config=${ATLAS_ROOT}/config/apps.example.yml" "backup.sh rejects path traversal in app argument"
assert_exit_code 2 "${ATLAS_ROOT}/scripts/restore.sh --app=example-app --config=${ATLAS_ROOT}/config/apps.example.yml --file='/nonexistent/etc/shadow/fake.sql.gz'" "restore.sh rejects non-existent backup file path"
assert_exit_code 2 "${ATLAS_ROOT}/scripts/restore.sh --app=example-app --file=${DUMMY_BACKUP} --config=${ATLAS_ROOT}/config/apps.example.yml" "restore.sh rejects external file without --allow-external-file flag"

# ------------------------------------------------------------------------------
# 3. Corrupted & Tampered Archive Verification in restore.sh
# ------------------------------------------------------------------------------
printf "\n\033[1m[3. Archive Corruption & Checksum Tampering Tests]\033[0m\n"

# Create a corrupt (truncated) gzip archive
CORRUPT_ARCHIVE="${TMP_WORKSPACE}/corrupt.sql.gz"
echo "THIS IS NOT VALID GZIP DATA" > "${CORRUPT_ARCHIVE}"

assert_exit_code 1 "${ATLAS_ROOT}/scripts/restore.sh --app=example-app --file=${CORRUPT_ARCHIVE} --allow-external-file --config=${ATLAS_ROOT}/config/apps.example.yml --target=test" "restore.sh aborts on corrupted gzip stream"

# Create a valid gzip archive with a tampered SHA-256 checksum file
VALID_ARCHIVE="${TMP_WORKSPACE}/valid.sql.gz"
echo "CREATE TABLE valid (id int);" | gzip -9 > "${VALID_ARCHIVE}"
echo "0000000000000000000000000000000000000000000000000000000000000000  valid.sql.gz" > "${VALID_ARCHIVE}.sha256"

assert_exit_code 1 "${ATLAS_ROOT}/scripts/restore.sh --app=example-app --file=${VALID_ARCHIVE} --allow-external-file --config=${ATLAS_ROOT}/config/apps.example.yml --target=test" "restore.sh aborts on SHA-256 checksum mismatch"

# ------------------------------------------------------------------------------
# 4. Production Restore Safety & Confirmation Bypass Tests
# ------------------------------------------------------------------------------
printf "\n\033[1m[4. Production Restore Safeguard & Confirmation Tests]\033[0m\n"

# Verify that an incorrect confirmation string aborts production restore with code 1
assert_exit_code 1 "echo 'WRONG_CONFIRMATION_STRING' | ${ATLAS_ROOT}/scripts/restore.sh --app=example-app --file=${VALID_ARCHIVE} --allow-external-file --config=${ATLAS_ROOT}/config/apps.example.yml --target=production" "restore.sh aborts production restore when confirmation string does not match"

# Verify that empty confirmation (EOF) aborts production restore with code 1
assert_exit_code 1 "echo '' | ${ATLAS_ROOT}/scripts/restore.sh --app=example-app --file=${VALID_ARCHIVE} --allow-external-file --config=${ATLAS_ROOT}/config/apps.example.yml --target=production" "restore.sh aborts production restore on empty confirmation string"

# ------------------------------------------------------------------------------
# 5. Deployment Engine Failure & Hook Injection Handling
# ------------------------------------------------------------------------------
printf "\n\033[1m[5. Deployment Engine Failure & Hook Security Handling]\033[0m\n"

# Deploy against an app pointing to a missing directory
APP_MISSING_DIR_CONFIG="${TMP_WORKSPACE}/missing_dir.yml"
cat << EOF > "${APP_MISSING_DIR_CONFIG}"
apps:
  missing-dir-app:
    directory: "/tmp/nonexistent_atlas_directory_xyz"
    compose_file: "docker-compose.yml"
EOF

assert_exit_code 1 "${ATLAS_ROOT}/scripts/deploy.sh --app=missing-dir-app --config=${APP_MISSING_DIR_CONFIG}" "deploy.sh aborts when application directory does not exist"

# Deploy against an app pointing to a missing compose file
MOCK_APP_DIR="${TMP_WORKSPACE}/mock_app"
mkdir -p "${MOCK_APP_DIR}"
APP_MISSING_COMPOSE_CONFIG="${TMP_WORKSPACE}/missing_compose.yml"
cat << EOF > "${APP_MISSING_COMPOSE_CONFIG}"
apps:
  missing-compose-app:
    directory: "${MOCK_APP_DIR}"
    compose_file: "missing-docker-compose.yml"
EOF

assert_exit_code 1 "${ATLAS_ROOT}/scripts/deploy.sh --app=missing-compose-app --config=${APP_MISSING_COMPOSE_CONFIG}" "deploy.sh aborts when compose file does not exist"

# Deploy attempting shell injection via pre_deploy_hook
APP_HOOK_INJECTION="${TMP_WORKSPACE}/hook_injection.yml"
cat << EOF > "${APP_HOOK_INJECTION}"
apps:
  hook-inject-app:
    directory: "${MOCK_APP_DIR}"
    compose_file: "docker-compose.yml"
    deployment:
      pre_deploy_hook: "echo pwned; rm -rf /tmp/pwned"
EOF

assert_exit_code 1 "${ATLAS_ROOT}/scripts/deploy.sh --app=hook-inject-app --config=${APP_HOOK_INJECTION}" "deploy.sh rejects shell injection characters in pre_deploy_hook"

# ------------------------------------------------------------------------------
# 6. SSL Setup Script Validation
# ------------------------------------------------------------------------------
printf "\n\033[1m[6. SSL Setup Script Validation]\033[0m\n"

assert_exit_code 2 "${ATLAS_ROOT}/scripts/setup-ssl.sh" "setup-ssl.sh with no domain returns code 2"
assert_exit_code 2 "${ATLAS_ROOT}/scripts/setup-ssl.sh -d 'invalid_domain_name'" "setup-ssl.sh rejects invalid domain format with code 2"
assert_exit_code 2 "${ATLAS_ROOT}/scripts/setup-ssl.sh -d 'example.com; rm -rf /'" "setup-ssl.sh rejects command injection in domain flag"

# ------------------------------------------------------------------------------
# 7. Dashboard Security, Authentication & Injection Resistance
# ------------------------------------------------------------------------------
printf "\n\033[1m[7. Dashboard Security, Authentication & Injection Resistance]\033[0m\n"

python3 - << 'EOF'
import os
import sys
import json
import time
import socket
import threading
import urllib.request
import urllib.error
from pathlib import Path

# Add project root to path
test_dir = Path.cwd()
sys.path.insert(0, str(test_dir))
from dashboard import server

# 1. Test validate_app_name allowlist
valid_cases = ["myapp", "shop-api", "billing_prod", "app-123", "--all"]
for v in valid_cases:
    ok, app, err = server.validate_app_name(v, allow_all=True)
    assert ok, f"Expected '{v}' to be valid, got error: {err}"

invalid_cases = [
    "myapp; id",
    "myapp && id",
    "myapp | id",
    "$(id)",
    "`id`",
    "../../../etc",
    "foo/bar",
    "foo baz",
    "app\nreboot",
    "app\x00inject",
    "",
    "   ",
]
for inv in invalid_cases:
    ok, app, err = server.validate_app_name(inv, allow_all=True)
    assert not ok, f"Expected '{inv}' to be rejected, but got accepted"

# Non-string rejection
ok, _, _ = server.validate_app_name(12345, allow_all=True)
assert not ok, "Expected integer app to be rejected"

# 2. Spin up test server on ephemeral port
test_port = 8998
test_token = "atlas-test-secret-token"
os.environ["ATLAS_DASHBOARD_PORT"] = str(test_port)
os.environ["ATLAS_DASHBOARD_HOST"] = "127.0.0.1"
os.environ["ATLAS_DASHBOARD_TOKEN"] = test_token

assert server.HOST == "127.0.0.1" or os.environ.get("ATLAS_DASHBOARD_HOST") == "127.0.0.1"

httpd = server.ThreadingHTTPServer(("127.0.0.1", test_port), server.AtlasDashboardHandler)
t = threading.Thread(target=httpd.serve_forever, daemon=True)
t.start()
time.sleep(0.3)

base_url = f"http://127.0.0.1:{test_port}"

def make_req(path, data=None, headers=None):
    url = f"{base_url}{path}"
    req_headers = {"Content-Type": "application/json"}
    if headers:
        req_headers.update(headers)
    req_body = json.dumps(data).encode("utf-8") if data is not None else None
    req = urllib.request.Request(url, data=req_body, headers=req_headers, method="POST" if data is not None else "GET")
    try:
        with urllib.request.urlopen(req) as resp:
            return resp.status, resp.read().decode("utf-8"), dict(resp.getheaders())
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8"), dict(e.headers)

# 3. Test Auth on mutating endpoints
for endpoint in ["/api/actions/backup", "/api/actions/sync", "/api/actions/restore-test"]:
    st, body, _ = make_req(endpoint, data={"app": "test"})
    assert st == 401, f"Expected 401 without auth header on {endpoint}, got {st}"
    
    st, body, _ = make_req(endpoint, data={"app": "test"}, headers={"X-Atlas-Token": "invalid-token"})
    assert st == 401, f"Expected 401 with invalid token on {endpoint}, got {st}"

# 4. Test CORS
st, body, headers = make_req("/api/status")
lower_headers = {k.lower(): v for k, v in headers.items()}
assert "access-control-allow-origin" not in lower_headers, "Wildcard Access-Control-Allow-Origin must not be present"

# 5. Test Injection payload rejection via API
auth_headers = {"X-Atlas-Token": test_token}
pwn_file = "/tmp/atlas_dashboard_test_pwned"
if os.path.exists(pwn_file):
    os.remove(pwn_file)

for payload in [
    {"app": f"myapp; touch {pwn_file}"},
    {"app": f"myapp && touch {pwn_file}"},
    {"app": f"`touch {pwn_file}`"},
    {"app": f"$(touch {pwn_file})"},
    {"app": "foo | bar"},
    {"app": "../../../etc"},
]:
    st, body, _ = make_req("/api/actions/backup", data=payload, headers=auth_headers)
    assert st == 400, f"Expected HTTP 400 for payload {payload}, got {st}: {body}"
    assert not os.path.exists(pwn_file), f"Command injection executed for {payload}!"

# 6. Test restore-test endpoint requires app
st, body, _ = make_req("/api/actions/restore-test", data={"app": "--all"}, headers=auth_headers)
assert st == 400, f"Expected HTTP 400 for restore-test with --all, got {st}"

httpd.shutdown()
EOF
if [ $? -eq 0 ]; then
  printf "  \033[32m✓ PASS\033[0m: Dashboard input validation, X-Atlas-Token auth & CORS verified\n"
  PASSED=$((PASSED + 1))
else
  printf "  \033[31m✗ FAIL\033[0m: Dashboard security verification failed\n"
  FAILED=$((FAILED + 1))
fi

# ------------------------------------------------------------------------------
# Unified CLI: arguments are never re-parsed by the shell (no eval)
# ------------------------------------------------------------------------------
printf "\n\033[1m=== Unified CLI Argument Safety Tests ===\033[0m\n"
CLI_PWN_DIR="$(mktemp -d)"
for payload in "x; touch ${CLI_PWN_DIR}/semi" 'x$(touch '"${CLI_PWN_DIR}"'/subst)' 'x`touch '"${CLI_PWN_DIR}"'/tick`' "x && touch ${CLI_PWN_DIR}/and"; do
  "${ATLAS_ROOT}/bin/atlas" backup create "${payload}" --config="${ATLAS_ROOT}/config/apps.example.yml" >/dev/null 2>&1 || true
  "${ATLAS_ROOT}/bin/atlas" restore test "${payload}" >/dev/null 2>&1 || true
done
if [ -z "$(ls -A "${CLI_PWN_DIR}")" ]; then
  printf "  \033[32m✓ PASS\033[0m: bin/atlas passes app arguments without shell interpretation\n"
  PASSED=$((PASSED + 1))
else
  printf "  \033[31m✗ FAIL\033[0m: bin/atlas executed injected shell code: %s\n" "$(ls "${CLI_PWN_DIR}")"
  FAILED=$((FAILED + 1))
fi
rm -rf "${CLI_PWN_DIR}"

if ! grep -qE '(^|[^[:alnum:]_])eval([^[:alnum:]_]|$)' "${ATLAS_ROOT}/bin/atlas"; then
  printf "  \033[32m✓ PASS\033[0m: bin/atlas contains no eval\n"
  PASSED=$((PASSED + 1))
else
  printf "  \033[31m✗ FAIL\033[0m: bin/atlas still uses eval\n"
  FAILED=$((FAILED + 1))
fi

# ------------------------------------------------------------------------------
# Dashboard: no hardcoded apps, provider from config, cached key scan
# ------------------------------------------------------------------------------
printf "\n\033[1m=== Dashboard Configuration Tests ===\033[0m\n"
if (cd "${ATLAS_ROOT}" && python3 - << 'PYEOF'
import sys, time
sys.path.insert(0, ".")
from dashboard import server

src = open("dashboard/server.py").read()
assert "default_apps" not in src, "hardcoded default apps still present"
# Go templates on .State.Health fail on newer Docker for containers without a healthcheck
assert "{{.State.Health" not in src and "{{if .State.Health" not in src, "container status must be read from docker inspect JSON"

cases = {
    "https://abc.r2.cloudflarestorage.com": ("Cloudflare", "Cloudflare R2"),
    "https://s3.eu-west-2.amazonaws.com": ("AWS", "AWS S3"),
    "https://s3.us-west-004.backblazeb2.com": ("Other", "Backblaze B2"),
    "https://minio.internal:9000": ("Cloudflare", "Cloudflare R2"),
}
for endpoint, expected in cases.items():
    got = server.detect_offsite_provider({"ATLAS_S3_ENDPOINT": endpoint})
    assert got == expected, f"{endpoint}: expected {expected}, got {got}"
assert server.detect_offsite_provider({"ATLAS_S3_PROVIDER": "Minio", "ATLAS_S3_ENDPOINT": "https://minio.internal"}) == ("Minio", "MinIO")

calls = {"n": 0}
real_walk = server.os.walk
def counting_walk(*a, **k):
    calls["n"] += 1
    return real_walk(*a, **k)
server.os.walk = counting_walk
server._key_scan_cache["at"] = 0.0
server.KEY_SCAN_DIRS = ["/nonexistent-atlas-dir", "dashboard"]
server.backup_root = lambda: server.Path("/nonexistent-atlas-dir")  # also scanned; stub it out
server.count_private_keys_on_host()
first = calls["n"]
server.count_private_keys_on_host()
assert first == 1 and calls["n"] == 1, f"key scan not cached (walks: {calls['n']})"
PYEOF
); then
  printf "  \033[32m✓ PASS\033[0m: No hardcoded apps, provider resolved from config, key scan cached\n"
  PASSED=$((PASSED + 1))
else
  printf "  \033[31m✗ FAIL\033[0m: Dashboard configuration checks failed\n"
  FAILED=$((FAILED + 1))
fi

# ------------------------------------------------------------------------------
# Dashboard serves the built React app and reports the durability marker
# ------------------------------------------------------------------------------
printf "\n\033[1m=== Dashboard Build & Durability Reporting Tests ===\033[0m\n"
if (cd "${ATLAS_ROOT}" && python3 - << 'PYEOF'
import sys, threading, urllib.request, tempfile, pathlib, time
sys.path.insert(0, ".")
from dashboard import server

assert server.PUBLIC_DIR.name == "dist", f"dashboard serves {server.PUBLIC_DIR}, expected dashboard/dist"
assert (server.PUBLIC_DIR / "index.html").exists(), "dashboard/dist/index.html missing: run npm run build in dashboard/web"

httpd = server.ThreadingHTTPServer(("127.0.0.1", 0), server.AtlasDashboardHandler)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
html = urllib.request.urlopen(f"http://127.0.0.1:{httpd.server_port}/").read().decode()
assert '<div id="root">' in html, "built React index.html not served at /"
httpd.shutdown()

# .synced marker must be surfaced per backup so the UI can show the durability gate
tmp = pathlib.Path(tempfile.mkdtemp())
app_dir = tmp / "demo"
app_dir.mkdir()
for name, synced in (("demo-20260101-000000.sql.gz", True), ("demo-20260102-000000.sql.gz", False)):
    f = app_dir / name
    f.write_bytes(b"x")
    if synced:
        pathlib.Path(f"{f}.synced").write_text("ok")
real_path = server.Path
server.get_registered_apps = lambda: {"demo": "demo_postgres"}
server.Path = lambda p, *a: real_path(str(p).replace("/var/backups", str(tmp)), *a)
result = {b["filename"]: b for b in server.get_backups_list()["demo"]}
server.Path = real_path
assert result["demo-20260101-000000.sql.gz"]["synced"] is True
assert result["demo-20260102-000000.sql.gz"]["synced"] is False
assert isinstance(result["demo-20260101-000000.sql.gz"]["modified_epoch"], int)
PYEOF
); then
  printf "  \033[32m✓ PASS\033[0m: Dashboard serves the React build and reports .synced per backup\n"
  PASSED=$((PASSED + 1))
else
  printf "  \033[31m✗ FAIL\033[0m: Dashboard build or durability reporting check failed\n"
  FAILED=$((FAILED + 1))
fi

# ------------------------------------------------------------------------------
# Summary
# ------------------------------------------------------------------------------
printf "\n\033[1mAdversarial Tests Summary: %d passed, %d failed\033[0m\n" "${PASSED}" "${FAILED}"
if [ "${FAILED}" -gt 0 ]; then exit 1; fi
exit 0
