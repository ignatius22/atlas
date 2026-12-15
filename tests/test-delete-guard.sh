#!/usr/bin/env bash
# Shaida Test Suite — can the server's bucket key delete offsite copies?
set -Eeuo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATLAS_ROOT="$(cd "${TEST_DIR}/.." && pwd)"
printf "\n\033[1m=== Delete Guard Tests ===\033[0m\n"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
export ATLAS_OFFSITE_PROVIDER=local-mock ATLAS_OFFSITE_MOCK_DIR="${WORK}/bucket" ATLAS_BACKUP_DIR="${WORK}/state" NO_COLOR=1
G="${ATLAS_ROOT}/scripts/delete-guard.sh"
ok=0
"${G}" > /dev/null 2>&1
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["can_delete"] is True, d' "${ATLAS_BACKUP_DIR}/.delete-guard.json" && ok=$((ok + 1)) || echo "  FAIL: a key that can delete is reported"
ATLAS_MOCK_NO_DELETE=true "${G}" --if-due > /dev/null 2>&1
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["can_delete"] is True, d' "${ATLAS_BACKUP_DIR}/.delete-guard.json" && ok=$((ok + 1)) || echo "  FAIL: --if-due should skip within a day"
ATLAS_MOCK_NO_DELETE=true "${G}" > /dev/null 2>&1
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["can_delete"] is False, d' "${ATLAS_BACKUP_DIR}/.delete-guard.json" && ok=$((ok + 1)) || echo "  FAIL: a key that cannot delete is reported"
python3 -I "${ATLAS_ROOT}/scripts/lib/heartbeat.py" report 2> /dev/null | python3 -c 'import json,sys; assert json.load(sys.stdin)["delete_guard"]["can_delete"] is False' && ok=$((ok + 1)) || echo "  FAIL: heartbeat carries delete_guard"
if [ "${ok}" -eq 4 ]; then printf "  \033[32m✓ PASS\033[0m: reports whether the key can delete, once a day, in the heartbeat\n"; else exit 1; fi
