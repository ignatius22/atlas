#!/usr/bin/env bash
# ==============================================================================
# Shaida Test Suite — Key proof (can a private key open the offsite copies?)
# ==============================================================================
set -Eeuo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATLAS_ROOT="$(cd "${TEST_DIR}/.." && pwd)"
KP="${ATLAS_ROOT}/scripts/lib/keyproof.py"
HB="${ATLAS_ROOT}/scripts/lib/heartbeat.py"

PASSED=0
FAILED=0
pass() { printf "  \033[32m✓ PASS\033[0m: %s\n" "$1"; PASSED=$((PASSED + 1)); }
fail() { printf "  \033[31m✗ FAIL\033[0m: %s\n" "$1"; FAILED=$((FAILED + 1)); }

printf "\n\033[1m=== Key Proof Tests ===\033[0m\n"
if ! command -v age > /dev/null || ! command -v age-keygen > /dev/null; then
  printf "  skipped: age is not installed\n"
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
export ATLAS_BACKUP_DIR="${WORK}/backups"
mkdir -p "${ATLAS_BACKUP_DIR}"
age-keygen -o "${WORK}/a.key" 2> /dev/null
age-keygen -o "${WORK}/b.key" 2> /dev/null
age-keygen -o "${WORK}/stranger.key" 2> /dev/null
A="$(age-keygen -y "${WORK}/a.key")"
B="$(age-keygen -y "${WORK}/b.key")"

# 1. No key configured: list says so and fails.
if ATLAS_AGE_RECIPIENT="" python3 -I "${KP}" list > "${WORK}/out" 2>&1; then
  fail "list with no key should fail"
else
  grep -q "not encrypted" "${WORK}/out" && pass "no key configured is reported" || fail "no-key message: $(cat "${WORK}/out")"
fi

# 2. One key: list warns about a single holder; never proven.
ATLAS_AGE_RECIPIENT="${A}" python3 -I "${KP}" list > "${WORK}/out" 2>&1 || true
grep -q "Only one key" "${WORK}/out" && grep -q "never proven" "${WORK}/out" \
  && pass "single holder and unproven key are flagged" || fail "single-holder warning: $(cat "${WORK}/out")"

# 3. A stranger's key is refused and nothing is recorded.
if ATLAS_AGE_RECIPIENT="${A},${B}" python3 -I "${KP}" check --identity="${WORK}/stranger.key" > "${WORK}/out" 2>&1; then
  fail "a key that is not a recipient must fail"
else
  [ ! -f "${ATLAS_BACKUP_DIR}/.key-proof.json" ] && grep -q "does not belong" "${WORK}/out" \
    && pass "a key that is not a recipient fails, nothing recorded" || fail "stranger: $(cat "${WORK}/out")"
fi

# 4. The right key passes and records only the public key and a time.
ATLAS_AGE_RECIPIENT="${A},${B}" python3 -I "${KP}" check --identity "${WORK}/b.key" > "${WORK}/out" 2>&1 \
  && pass "the matching private key passes" || fail "check: $(cat "${WORK}/out")"
if grep -q "AGE-SECRET-KEY" "${ATLAS_BACKUP_DIR}/.key-proof.json"; then
  fail "the private key was written to the proof file"
else
  pass "the proof file holds no private key"
fi

# 5. The heartbeat reports both keys, B proven, A not.
ATLAS_AGE_RECIPIENT="${A},${B}" python3 -I "${HB}" report > "${WORK}/hb.json" 2> /dev/null
A="${A}" B="${B}" python3 - "${WORK}/hb.json" << 'PY' && pass "heartbeat carries keys, holders and proof time" || fail "heartbeat keys block"
import json, os, sys
k = json.load(open(sys.argv[1]))["keys"]
rows = {r["recipient"]: r["proven_at"] for r in k["recipients"]}
assert k["holders"] == 2, k
assert rows[os.environ["B"]] and rows[os.environ["A"]] is None, rows
assert k["last_proven_at"] == rows[os.environ["B"]] and k["proven_age_days"] < 1, k
PY

# 6. Keys from a recipients file count too, without duplicates.
printf "# holders\n%s\n%s\n" "${B}" "${A}" > "${WORK}/recipients.txt"
ATLAS_AGE_RECIPIENT="${A}" ATLAS_AGE_RECIPIENTS_FILE="${WORK}/recipients.txt" python3 -I "${KP}" state > "${WORK}/s.json"
python3 -c "import json,sys; assert json.load(open(sys.argv[1]))['holders']==2" "${WORK}/s.json" \
  && pass "recipients file keys are merged without duplicates" || fail "recipients file merge"

printf "\n  %d passed, %d failed\n" "${PASSED}" "${FAILED}"
[ "${FAILED}" -eq 0 ]
