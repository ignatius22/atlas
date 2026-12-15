#!/usr/bin/env bash
# ==============================================================================
# Shaida Test Suite — Settings backups (.env, compose files, Shaida's own settings)
# ==============================================================================
# backup.sh -> heartbeat -> drill -> offsite-style encryption -> key check opens the
# real copy -> restore settings into a new folder. Needs age; no Docker.
set -Eeuo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATLAS_ROOT="$(cd "${TEST_DIR}/.." && pwd)"

PASSED=0
FAILED=0
pass() { printf "  \033[32m✓ PASS\033[0m: %s\n" "$1"; PASSED=$((PASSED + 1)); }
fail() { printf "  \033[31m✗ FAIL\033[0m: %s\n" "$1"; FAILED=$((FAILED + 1)); }

printf "\n\033[1m=== Settings Backup Tests ===\033[0m\n"
if ! command -v age > /dev/null; then
  printf "  skipped: age is not installed\n"
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
APP="settingstest"
export ATLAS_BACKUP_DIR="${WORK}/backups"
export ATLAS_LOCK_DIR="${WORK}/locks"
export ATLAS_CONFIG_FILE="${WORK}/apps.yml"
export NO_COLOR=1
mkdir -p "${ATLAS_BACKUP_DIR}" "${ATLAS_LOCK_DIR}" "${WORK}/srv/${APP}"
printf 'DATABASE_URL=postgres://app:s3cret@db/app\n' > "${WORK}/srv/${APP}/.env"
printf 'services:\n  web:\n    image: nginx\n' > "${WORK}/srv/${APP}/docker-compose.yml"
printf 'unrelated' > "${WORK}/srv/${APP}/README.md"
cat > "${ATLAS_CONFIG_FILE}" << YML
apps:
  ${APP}:
    directory: "${WORK}/srv/${APP}"
YML
age-keygen -o "${WORK}/key.txt" 2> /dev/null
export ATLAS_AGE_RECIPIENT="$(age-keygen -y "${WORK}/key.txt")"

run_backup() { "${ATLAS_ROOT}/scripts/backup.sh" --app="${APP}" --files-only "$@" > "${WORK}/backup.log" 2>&1; }

# 1. Settings found from the app's directory, archived with a manifest, readable by its owner only.
if run_backup; then
  ARCHIVE="$(ls "${ATLAS_BACKUP_DIR}/${APP}"/${APP}-settings-*.tar.gz 2> /dev/null | head -n 1)"
  if [ -n "${ARCHIVE}" ] && python3 -I - "${ARCHIVE}.manifest.json" << 'PY'
import json, sys
m = json.load(open(sys.argv[1]))
names = [s["name"] for s in m["sources"]]
assert m["kind"] == "settings", m["kind"]
assert any(n.endswith("/.env") for n in names) and any(n.endswith("docker-compose.yml") for n in names), names
assert not any(n.endswith("README.md") for n in names), names
assert any(n.endswith("/apps.yml") for n in names), names   # Shaida's own app list rides along
PY
  then
    pass "settings archive holds .env, compose file and Shaida's apps.yml, not other files"
  else
    fail "settings archive contents: $(tail -5 "${WORK}/backup.log")"
  fi
  perm="$(stat -c %a "${ARCHIVE}" 2> /dev/null || stat -f %Lp "${ARCHIVE}")"
  [ "${perm}" = "600" ] && pass "settings archive is readable by its owner only" || fail "archive permissions are ${perm}"
else
  fail "backup.sh failed: $(tail -5 "${WORK}/backup.log")"
  ARCHIVE=""
fi

# 2. Unchanged settings are not copied again; a changed .env is copied at once.
sleep 1
run_backup || true
n1="$(ls "${ATLAS_BACKUP_DIR}/${APP}"/${APP}-settings-*.tar.gz | wc -l | tr -d ' ')"
[ "${n1}" = "1" ] && pass "unchanged settings are not copied again" || fail "expected 1 archive, found ${n1}"
sleep 1
printf 'DATABASE_URL=postgres://app:n3w@db/app\n' > "${WORK}/srv/${APP}/.env"
run_backup || true
n2="$(ls "${ATLAS_BACKUP_DIR}/${APP}"/${APP}-settings-*.tar.gz | wc -l | tr -d ' ')"
[ "${n2}" = "2" ] && pass "a changed .env is copied straight away" || fail "expected 2 archives after a change, found ${n2}"
ARCHIVE="$(ls "${ATLAS_BACKUP_DIR}/${APP}"/${APP}-settings-*.tar.gz | sort -r | head -n 1)"

# 3. The heartbeat reports settings; the drill verifies them file by file.
python3 -I "${ATLAS_ROOT}/scripts/lib/heartbeat.py" report > "${WORK}/hb.json" 2> /dev/null || true
python3 -I -c 'import json,sys; a=json.load(open(sys.argv[1]))["apps"][0]; assert a["settings"]["archive"].startswith("settingstest-settings-"), a' "${WORK}/hb.json" \
  && pass "heartbeat reports the settings copy" || fail "heartbeat settings entry"
if "${ATLAS_ROOT}/scripts/drill.sh" --app="${APP}" > "${WORK}/drill.log" 2>&1 || true; then
  python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["passed"] and d["kind"]=="settings", d' "${ARCHIVE}.drill.json" 2> /dev/null \
    && pass "drill verifies the settings copy file by file" || fail "settings drill: $(grep -i settings "${WORK}/drill.log" | tail -3)"
fi

# 3b. A settings copy never hides a database backup that stopped.
cat >> "${ATLAS_CONFIG_FILE}" << YML
  dbapp:
    directory: "${WORK}/srv/${APP}"
    database:
      type: "postgres"
      container: "dbapp_db"
      name: "dbapp"
      user: "dbapp"
YML
mkdir -p "${ATLAS_BACKUP_DIR}/dbapp"
cp "${ARCHIVE}" "${ATLAS_BACKUP_DIR}/dbapp/dbapp-settings-20261215T000000Z.tar.gz"
cp "${ARCHIVE}.manifest.json" "${ATLAS_BACKUP_DIR}/dbapp/dbapp-settings-20261215T000000Z.tar.gz.manifest.json"
if "${ATLAS_ROOT}/scripts/drill.sh" --app=dbapp > "${WORK}/drill2.log" 2>&1; then
  fail "a configured database with no backup must fail the drill, settings or not"
else
  grep -q "No backups of 'dbapp'" "${WORK}/drill2.log" && pass "a missing database backup still fails, even with a settings copy" || fail "missing-db guard: $(tail -3 "${WORK}/drill2.log")"
fi

# 4. Encrypt as sync-offsite does; key check opens the real copy and verifies it.
age -r "${ATLAS_AGE_RECIPIENT}" -o "${ARCHIVE}.age" "${ARCHIVE}"
if python3 -I "${ATLAS_ROOT}/scripts/lib/keyproof.py" check --identity="${WORK}/key.txt" > "${WORK}/kc.log" 2>&1 && grep -q "Opened 1 of 1 real settings copies" "${WORK}/kc.log"; then
  pass "key check opens the real encrypted settings copy"
else
  fail "key check on a real copy: $(cat "${WORK}/kc.log")"
fi
age-keygen -o "${WORK}/other.txt" 2> /dev/null

# 5. Restore: from the encrypted copy into a new folder; never over a non-empty one.
if "${ATLAS_ROOT}/scripts/restore-settings.sh" "${APP}" --to="${WORK}/restored" --archive="${ARCHIVE}.age" --identity="${WORK}/key.txt" > "${WORK}/rs.log" 2>&1 \
  && grep -rq "n3w" "${WORK}/restored/files"; then
  pass "restore settings brings back the newest .env from the encrypted copy"
else
  fail "restore settings: $(tail -3 "${WORK}/rs.log")"
fi
if "${ATLAS_ROOT}/scripts/restore-settings.sh" "${APP}" --to="${WORK}/restored" > "${WORK}/rs2.log" 2>&1; then
  fail "restore into a non-empty folder must refuse"
else
  grep -q "not empty" "${WORK}/rs2.log" && pass "restore refuses a non-empty folder" || fail "non-empty refusal: $(tail -2 "${WORK}/rs2.log")"
fi
if "${ATLAS_ROOT}/scripts/restore-settings.sh" "${APP}" --to="${WORK}/r3" --archive="${ARCHIVE}.age" --identity="${WORK}/other.txt" > "${WORK}/rs3.log" 2>&1; then
  fail "a wrong key must not restore"
else
  pass "a wrong key is refused"
fi

printf "\n  %d passed, %d failed\n" "${PASSED}" "${FAILED}"
[ "${FAILED}" -eq 0 ]
