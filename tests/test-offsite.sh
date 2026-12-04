#!/usr/bin/env bash
# ==============================================================================
# Shaida Test Suite — Off-Site Disaster Recovery & Encryption Tests (V1.1)
# ==============================================================================

set -Eeuo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATLAS_ROOT="$(cd "${TEST_DIR}/.." && pwd)"

# shellcheck source=scripts/lib/common.sh
source "${ATLAS_ROOT}/scripts/lib/common.sh"
# shellcheck source=scripts/lib/notify.sh
source "${ATLAS_ROOT}/scripts/lib/notify.sh"

PASSED=0
FAILED=0

assert_eq() {
  local expected="$1"
  local actual="$2"
  local msg="$3"
  if [ "${expected}" == "${actual}" ]; then
    echo "  ✓ PASS: ${msg}"
    PASSED=$((PASSED + 1))
  else
    echo "  ✗ FAIL: ${msg}"
    echo "    Expected: ${expected}"
    echo "    Actual:   ${actual}"
    FAILED=$((FAILED + 1))
  fi
}

echo "=== 1. CLI Usage & Help Tests ==="
set +e
"${ATLAS_ROOT}/scripts/sync-offsite.sh" --help >/dev/null 2>&1
assert_eq 0 $? "sync-offsite.sh --help exits with 0"

"${ATLAS_ROOT}/scripts/restore-offsite.sh" --help >/dev/null 2>&1
assert_eq 0 $? "restore-offsite.sh --help exits with 0"
set -e

echo "=== 2. Notification Secret Redaction & Webhook Tests ==="
RAW_MSG="Failed backup for user postgres with password=SuperSecretPassword123 and key AGE-SECRET-KEY-1QWERTY123456"
CLEAN_MSG="$(sanitize_notification_text "${RAW_MSG}")"
echo "${CLEAN_MSG}" | grep -qv "SuperSecretPassword123"
assert_eq 0 $? "Password successfully redacted from notification text"
echo "${CLEAN_MSG}" | grep -qv "AGE-SECRET-KEY-1QWERTY123456"
assert_eq 0 $? "Age secret key successfully redacted from notification text"

# Test webhook resilience against unreachable endpoint (must not crash)
set +e
ATLAS_GENERIC_WEBHOOK="http://127.0.0.1:59999/nonexistent" send_atlas_notification "INFO" "Test" "Details" >/dev/null 2>&1
assert_eq 0 $? "send_atlas_notification gracefully handles unreachable webhook without crashing"
set -e

echo "=== 3. Off-Site Mock Sync & Recovery Cycle ==="
TMP_DIR="/tmp/atlas_test_offsite_$$"
mkdir -p "${TMP_DIR}/backups/testapp"
cleanup() {
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

# Create mock valid gzip backup
MOCK_SQL="${TMP_DIR}/test.sql"
cat << 'EOF_SQL' > "${MOCK_SQL}"
-- PostgreSQL database dump
SET statement_timeout = 0;
CREATE TABLE test_table (id serial primary key, name text);
INSERT INTO test_table VALUES (1, 'Shaida DR Test');
EOF_SQL

MOCK_ARCHIVE="${TMP_DIR}/backups/testapp/testapp-20260824T120000Z.sql.gz"
gzip -9 < "${MOCK_SQL}" > "${MOCK_ARCHIVE}"
sha256sum "${MOCK_ARCHIVE}" > "${MOCK_ARCHIVE}.sha256"

# Test dry-run sync
set +e
"${ATLAS_ROOT}/scripts/sync-offsite.sh" --app=testapp --file="${MOCK_ARCHIVE}" --dry-run >/dev/null 2>&1
assert_eq 0 $? "sync-offsite.sh --dry-run completes successfully"

# Test unencrypted block when key is missing
"${ATLAS_ROOT}/scripts/sync-offsite.sh" --app=testapp --file="${MOCK_ARCHIVE}" >/dev/null 2>&1
assert_eq 1 $? "sync-offsite.sh blocks unencrypted offsite replication when key missing"
set -e

echo "=== 4. Age Cryptographic Boundary & Failure Tests ==="
if command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1; then
  # Keypair A
  KEY_A="${TMP_DIR}/key_a.txt"
  age-keygen -o "${KEY_A}" 2>/dev/null
  PUB_A="$(grep -E '^# public key: ' "${KEY_A}" | cut -d' ' -f4)"
  
  # Keypair B
  KEY_B="${TMP_DIR}/key_b.txt"
  age-keygen -o "${KEY_B}" 2>/dev/null
  PUB_B="$(grep -E '^# public key: ' "${KEY_B}" | cut -d' ' -f4)"
  
  # Encrypt with Key A
  ENC_FILE="${TMP_DIR}/test_encrypted.age"
  age -r "${PUB_A}" -o "${ENC_FILE}" "${MOCK_ARCHIVE}"
  assert_eq 0 $? "age encrypts archive with Public Key A"
  
  # Decrypt with correct Key A -> Should succeed
  DEC_FILE_A="${TMP_DIR}/decrypted_a.sql.gz"
  age -d -i "${KEY_A}" -o "${DEC_FILE_A}" "${ENC_FILE}" >/dev/null 2>&1
  assert_eq 0 $? "age decrypts cleanly with matching Key A"
  
  # Decrypt with WRONG Key B -> Must fail
  set +e
  DEC_FILE_B="${TMP_DIR}/decrypted_b.sql.gz"
  age -d -i "${KEY_B}" -o "${DEC_FILE_B}" "${ENC_FILE}" >/dev/null 2>&1
  assert_eq 1 $? "age rejects decryption with non-matching Key B"
  
  # Decrypt corrupted ciphertext -> Must fail
  CORRUPT_ENC="${TMP_DIR}/corrupt.age"
  cp "${ENC_FILE}" "${CORRUPT_ENC}"
  # Tamper with middle bytes
  dd if=/dev/urandom of="${CORRUPT_ENC}" bs=1 count=32 seek=100 conv=notrunc >/dev/null 2>&1
  age -d -i "${KEY_A}" -o "${TMP_DIR}/corrupt_dec.sql.gz" "${CORRUPT_ENC}" >/dev/null 2>&1
  assert_eq 1 $? "age rejects corrupted / tampered ciphertext"
  set -e
  
  # Multi-recipient encryption (Key A and Key B)
  MULTI_ENC="${TMP_DIR}/multi_enc.age"
  age -r "${PUB_A}" -r "${PUB_B}" -o "${MULTI_ENC}" "${MOCK_ARCHIVE}"
  # Both Key A and Key B must be able to decrypt
  age -d -i "${KEY_A}" -o "${TMP_DIR}/dec_multi_a.sql.gz" "${MULTI_ENC}" >/dev/null 2>&1
  assert_eq 0 $? "Multi-recipient archive decryptable by Key A"
  age -d -i "${KEY_B}" -o "${TMP_DIR}/dec_multi_b.sql.gz" "${MULTI_ENC}" >/dev/null 2>&1
  assert_eq 0 $? "Multi-recipient archive decryptable by Key B (Escrow/Rotation key)"
fi

echo "=== 5. Kernel Lock Protection Tests ==="
export ATLAS_LOCK_DIR="${TMP_DIR}/locks"
mkdir -p "${ATLAS_LOCK_DIR}"
lock_msg() { "$@" 2>&1 | grep -c "currently running" || true; }

for script in sync-offsite backup; do
  lock_name="sync"; [ "${script}" = "backup" ] && lock_name="backup"
  LOCK_FILE="${ATLAS_LOCK_DIR}/${lock_name}.lock"

  # A live holder blocks a second run.
  # The holder process itself owns the lock descriptor, so killing it is a real crash.
  ( exec 9> "${LOCK_FILE}"; flock -x 9; exec sleep 30 ) &
  HOLDER=$!
  for _ in $(seq 50); do flock -n "${LOCK_FILE}" -c true 2>/dev/null || break; sleep 0.1; done
  assert_eq 1 "$(lock_msg "${ATLAS_ROOT}/scripts/${script}.sh" --app=testapp --dry-run)" "${script}.sh refuses to run while another run holds the lock"

  # kill -9 the holder: the kernel drops the lock, so nothing is left behind.
  { kill -9 "${HOLDER}"; wait "${HOLDER}"; } 2>/dev/null || true
  assert_eq 0 "$(lock_msg "${ATLAS_ROOT}/scripts/${script}.sh" --app=testapp --dry-run)" "${script}.sh runs after the lock holder is killed (no stale lock)"
done

# Leftover lock directories from older versions no longer block anything.
mkdir -p /tmp/atlas_sync_offsite.lock.d /tmp/atlas_backup.lock.d 2>/dev/null || true
assert_eq 0 "$(lock_msg "${ATLAS_ROOT}/scripts/sync-offsite.sh" --app=testapp --dry-run)" "Old /tmp lock directories are ignored"
rmdir /tmp/atlas_sync_offsite.lock.d /tmp/atlas_backup.lock.d 2>/dev/null || true
unset ATLAS_LOCK_DIR

echo "=== 6. Immutable Remote Reconciliation Tests ==="
FAKE_BIN="${TMP_DIR}/fake-bin"
mkdir -p "${FAKE_BIN}"
cat << 'EOF_AGE' > "${FAKE_BIN}/age"
#!/usr/bin/env bash
set -eu
output=""
input=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) output="$2"; shift 2 ;;
    -r|-R) shift 2 ;;
    *) input="$1"; shift ;;
  esac
done
cp "${input}" "${output}"
EOF_AGE
cat << 'EOF_RCLONE' > "${FAKE_BIN}/rclone"
#!/usr/bin/env bash
set -eu
command="$1"
remote="$2"
name="${remote##*/}"
case "${command}" in
  lsf) printf '%s\n' "${name}" ;;
  cat) printf '%064d  %s\n' 0 "${name%.sha256}" ;;
  lsl) printf '1234 %s\n' "${name}" ;;
  copyto) touch "${RCLONE_COPY_SENTINEL}"; exit 1 ;;
  *) exit 1 ;;
esac
EOF_RCLONE
chmod +x "${FAKE_BIN}/age" "${FAKE_BIN}/rclone"

RCLONE_COPY_SENTINEL="${TMP_DIR}/unexpected-copyto"
PATH="${FAKE_BIN}:${PATH}" \
ATLAS_OFFSITE_PROVIDER=rclone \
ATLAS_AGE_RECIPIENT=age1test \
ATLAS_S3_BUCKET=test-bucket \
RCLONE_COPY_SENTINEL="${RCLONE_COPY_SENTINEL}" \
  "${ATLAS_ROOT}/scripts/sync-offsite.sh" --app=testapp --file="${MOCK_ARCHIVE}" >/dev/null 2>&1
RECONCILE_RET=$?
assert_eq 0 "${RECONCILE_RET}" "existing immutable object is reconciled without an overwrite"
set +e
test -e "${RCLONE_COPY_SENTINEL}"
assert_eq 1 $? "reconciliation does not call rclone copyto"
grep -q 'test-bucket/atlas-backups/testapp/2026/08/' "${MOCK_ARCHIVE}.synced"
assert_eq 0 $? "remote prefix is derived from the backup timestamp"
grep -q '"encrypted_bytes": 1234' "${MOCK_ARCHIVE}.synced"
assert_eq 0 $? "durability marker records reconciled remote metadata"
set -e

echo "=== 7. Test Suite Summary ==="
echo "Passed: ${PASSED}, Failed: ${FAILED}"
if [ "${FAILED}" -gt 0 ]; then
  exit 1
fi
exit 0
