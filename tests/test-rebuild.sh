#!/usr/bin/env bash
# ==============================================================================
# Shaida Test Suite — Rebuild from offsite copies only
# ==============================================================================
# Uses the local-mock bucket; databases are checked, not restored (--check-only).
set -Eeuo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATLAS_ROOT="$(cd "${TEST_DIR}/.." && pwd)"
PASSED=0
FAILED=0
pass() { printf "  \033[32m✓ PASS\033[0m: %s\n" "$1"; PASSED=$((PASSED + 1)); }
fail() { printf "  \033[31m✗ FAIL\033[0m: %s\n" "$1"; FAILED=$((FAILED + 1)); }
printf "\n\033[1m=== Rebuild Tests ===\033[0m\n"
command -v age > /dev/null || { printf "  skipped: age is not installed\n"; exit 0; }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
export ATLAS_OFFSITE_PROVIDER=local-mock ATLAS_OFFSITE_MOCK_DIR="${WORK}/bucket" ATLAS_BACKUP_DIR="${WORK}/state" NO_COLOR=1
unset ATLAS_HEARTBEAT_URL
age-keygen -o "${WORK}/key.txt" 2> /dev/null
age-keygen -o "${WORK}/other.txt" 2> /dev/null
R="$(age-keygen -y "${WORK}/key.txt")"
FB="${ATLAS_ROOT}/scripts/lib/files_backup.py"

put() { # app kind-prefix ext source
  local dir="${WORK}/bucket/atlas-backups/$1/2026/12" name="${1}-${2}202612${3}T060000Z.${4}"
  mkdir -p "${dir}"
  age -r "${R}" -o "${dir}/${name}.age" "$5"
  sha256sum "${dir}/${name}.age" > "${dir}/${name}.age.sha256"
}
mkdir -p "${WORK}/src/files" "${WORK}/src/settings"
head -c 200000 /dev/urandom > "${WORK}/src/files/photo.jpg"
printf 'SECRET=1\n' > "${WORK}/src/settings/.env"
python3 -I "${FB}" create "${WORK}/f.tar.gz" "${WORK}/f.json" --path "${WORK}/src/files" > /dev/null
python3 -I "${FB}" create "${WORK}/s.tar.gz" "${WORK}/s.json" --file "${WORK}/src/settings/.env" --kind settings > /dev/null
printf 'CREATE TABLE t (id int);\nINSERT INTO t VALUES (1),(2),(3);\n-- padding so the dump is not tiny\n' | gzip > "${WORK}/d.sql.gz"
put shop "" 14 sql.gz "${WORK}/d.sql.gz"
put shop "" 15 sql.gz "${WORK}/d.sql.gz"
put shop "files-" 15 tar.gz "${WORK}/f.tar.gz"
put shop "settings-" 15 tar.gz "${WORK}/s.tar.gz"
put docs "files-" 15 tar.gz "${WORK}/f.tar.gz"

RB="${ATLAS_ROOT}/scripts/rebuild.sh"
if "${RB}" --identity="${WORK}/key.txt" --check-only > "${WORK}/a.log" 2>&1 && python3 -I - "${ATLAS_BACKUP_DIR}/.rebuild.json" << 'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert r["passed"] and r["target"] == "test", r
steps = {(s["app"], s["kind"]): s for s in r["steps"]}
assert set(steps) == {("shop", "settings"), ("shop", "database"), ("shop", "files"), ("docs", "files")}, steps.keys()
assert steps[("shop", "database")]["copy"].endswith("shop-20261215T060000Z.sql.gz.age"), steps[("shop", "database")]   # newest
assert steps[("shop", "files")]["detail"].startswith("1 file read back"), steps[("shop", "files")]
PY
then pass "every app found in the bucket, newest copies decrypted and read back, an app with files only is fine"
else fail "rebuild drill: $(tail -5 "${WORK}/a.log")"; fi

if "${RB}" --identity="${WORK}/other.txt" --check-only --apps=docs > "${WORK}/b.log" 2>&1; then
  fail "a key that does not open the copies must fail"
else
  grep -q "the key does not open" "${WORK}/b.log" && pass "a wrong key fails, naming the copy" || fail "wrong key: $(tail -3 "${WORK}/b.log")"
fi

f="$(ls "${WORK}"/bucket/atlas-backups/docs/2026/12/*.age)"
printf 'x' >> "${f}"
if "${RB}" --identity="${WORK}/key.txt" --check-only --apps=docs > "${WORK}/c.log" 2>&1; then
  fail "a damaged copy must fail"
else
  grep -q "checksum does not match" "${WORK}/c.log" && pass "a damaged copy fails on its checksum" || fail "damaged: $(tail -3 "${WORK}/c.log")"
fi

if "${RB}" --identity="${WORK}/key.txt" --target=production --to="${WORK}/new" --apps=shop > "${WORK}/d.log" 2>&1; then
  fail "production without --yes must refuse"
else
  pass "production refuses without --yes"
fi
if "${RB}" --identity="${WORK}/key.txt" --target=production --to="${WORK}/new" --apps=shop --yes --check-only > "${WORK}/e.log" 2>&1 \
  && grep -rq "SECRET=1" "${WORK}/new/shop/settings" && [ -n "$(find "${WORK}/new/shop/files" -name photo.jpg)" ]; then
  pass "production unpacks settings and files into the new folder"
else
  fail "production unpack: $(tail -4 "${WORK}/e.log")"
fi

printf "\n  %d passed, %d failed\n" "${PASSED}" "${FAILED}"
[ "${FAILED}" -eq 0 ]
