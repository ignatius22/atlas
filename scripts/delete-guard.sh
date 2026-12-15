#!/usr/bin/env bash
# ==============================================================================
# Shaida — Can this server's bucket key delete the offsite copies?
# ==============================================================================
# Ransomware, or anyone with root here, has the bucket key in /opt/atlas/.env. If that
# key can delete objects, the offsite copies are not safe from whoever takes the server.
# Once a day this uploads a tiny test object and tries to delete it:
#   delete refused  good: the key cannot erase backups (no-delete key, or a bucket lock)
#   delete worked   the key can erase backups; use a key without delete permission,
#                   or turn on bucket versioning / Object Lock / an R2 bucket lock rule
# The result goes to <backup dir>/.delete-guard.json and into the heartbeat.
#
#   delete-guard.sh [--if-due]      --if-due: skip if checked in the last 24 hours
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"

OUT="${ATLAS_BACKUP_DIR}/.delete-guard.json"
if [ "${1:-}" = "--if-due" ] && [ -f "${OUT}" ] && [ -n "$(find "${OUT}" -mmin -1440 2> /dev/null)" ]; then
  exit 0
fi

BUCKET="${ATLAS_S3_BUCKET:-${R2_BUCKET:-atlas-production-backups}}"
PROVIDER="${ATLAS_OFFSITE_PROVIDER:-auto}"
if [ "${PROVIDER}" = "auto" ] || [ "${PROVIDER}" = "r2" ] || [ "${PROVIDER}" = "s3" ]; then
  if command -v rclone > /dev/null 2>&1; then PROVIDER="rclone"
  elif command -v aws > /dev/null 2>&1; then PROVIDER="aws"
  else PROVIDER="local-mock"; fi
fi
export RCLONE_S3_PROVIDER="${ATLAS_S3_PROVIDER:-Cloudflare}" RCLONE_S3_ENDPOINT="${ATLAS_S3_ENDPOINT:-${R2_ENDPOINT:-}}"
export RCLONE_S3_ACCESS_KEY_ID="${ATLAS_S3_ACCESS_KEY:-${R2_ACCESS_KEY_ID:-}}" RCLONE_S3_SECRET_ACCESS_KEY="${ATLAS_S3_SECRET_KEY:-${R2_SECRET_ACCESS_KEY:-}}" RCLONE_S3_NO_CHECK_BUCKET="true"
export AWS_ACCESS_KEY_ID="${ATLAS_S3_ACCESS_KEY:-}" AWS_SECRET_ACCESS_KEY="${ATLAS_S3_SECRET_KEY:-}"
MOCK_DIR="${ATLAS_OFFSITE_MOCK_DIR:-/var/backups/offsite-mock}"

# One object per day: under a bucket lock it cannot be overwritten or removed, so a
# fixed name would fail to upload after the first day. A year of them is a few KB.
KEY="atlas-backups/.shaida-delete-check/$(hostname)-$(date -u +%Y%m%d).txt"
TMP="$(mktemp)"
trap 'rm -f "${TMP}"' EXIT
printf 'Shaida checks once a day whether this server can delete offsite copies. Safe to ignore.\n' > "${TMP}"

uploaded=false deleted=false
case "${PROVIDER}" in
  rclone)
    rclone copyto "${TMP}" ":s3:${BUCKET}/${KEY}" --s3-no-check-bucket --s3-no-head > /dev/null 2>&1 && uploaded=true
    [ "${uploaded}" = "true" ] && rclone deletefile ":s3:${BUCKET}/${KEY}" > /dev/null 2>&1 && deleted=true ;;
  aws)
    aws s3 cp --only-show-errors "${TMP}" "s3://${BUCKET}/${KEY}" > /dev/null 2>&1 && uploaded=true
    [ "${uploaded}" = "true" ] && aws s3 rm --only-show-errors "s3://${BUCKET}/${KEY}" > /dev/null 2>&1 && deleted=true ;;
  local-mock)
    mkdir -p "$(dirname "${MOCK_DIR}/${KEY}")" && cp "${TMP}" "${MOCK_DIR}/${KEY}" && uploaded=true
    if [ "${uploaded}" = "true" ] && [ "${ATLAS_MOCK_NO_DELETE:-false}" != "true" ]; then rm -f "${MOCK_DIR}/${KEY}" && deleted=true; fi ;;
esac

if [ "${uploaded}" != "true" ]; then
  can_delete=null; detail="The test object could not be uploaded, so this could not be checked."
elif [ "${deleted}" = "true" ]; then
  can_delete=true; detail="This server's bucket key can delete objects: whoever takes the server can erase the offsite copies, unless the bucket keeps old versions or has a lock."
else
  can_delete=false; detail="This server's bucket key cannot delete objects: the offsite copies survive even if the server is taken."
fi
mkdir -p "${ATLAS_BACKUP_DIR}"
printf '{"checked_at": %s, "provider": "%s", "can_delete": %s, "detail": "%s"}\n' "$(date +%s)" "${PROVIDER}" "${can_delete}" "${detail}" > "${OUT}.tmp"
mv -f "${OUT}.tmp" "${OUT}"
if [ "${can_delete}" = "true" ]; then log_warn "${detail}"; else log_info "${detail}"; fi
