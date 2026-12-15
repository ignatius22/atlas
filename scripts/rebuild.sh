#!/usr/bin/env bash
# ==============================================================================
# Shaida — Rebuild from offsite copies only (rebuild drill, or moving to a new server)
# ==============================================================================
# The question every other check leaves open: if this server vanished tonight, could
# everything come back from the bucket alone, and how long would it take?
#
#   shaida rebuild --identity=/root/age-key.txt                     drill: test every app
#   shaida rebuild --identity=KEY --apps=shop,blog                  only these apps
#   shaida rebuild --identity=KEY --check-only                      decrypt and verify, restore nothing
#   shaida rebuild --identity=KEY --target=production --to=DIR      move to this server
#
# For each app it takes the NEWEST offsite copies (not the local ones):
#   settings   download, check, decrypt; production: unpack into DIR/<app>/settings
#   database   download, check, decrypt and restore into a throwaway container (test),
#              or into the app's running database container (production)
#   files      download, check, decrypt, read every file; production: unpack into DIR/<app>/files
#
# Decryption is authenticated: a copy that decrypts is exactly what was encrypted.
# The run is timed: that is the real time a full rebuild takes, data transfer included.
# The result is written to <backup dir>/.rebuild.json and, when the heartbeat settings
# are known (here, or from a restored settings copy), sent to Shaida Cloud.
#
# Needs: the private key, and the bucket settings (ATLAS_S3_* in /opt/atlas/.env or the
# environment). Production never overwrites files: settings and files go to a new folder.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"
[ -f "${SCRIPT_DIR}/lib/notify.sh" ] && source "${SCRIPT_DIR}/lib/notify.sh"

IDENTITY="" TARGET="test" APPS="" TO="" CONFIRM="false" CHECK_ONLY="false"
for arg in "$@"; do
  case "${arg}" in
    --identity=*|--key-file=*) IDENTITY="${arg#*=}" ;;
    --target=*) TARGET="${arg#*=}" ;;
    --apps=*) APPS="${arg#*=}" ;;
    --to=*) TO="${arg#*=}" ;;
    --yes) CONFIRM="true" ;;
    --check-only) CHECK_ONLY="true" ;;
    -h|--help) sed -n 2,24p "$0"; exit 0 ;;
    *) log_error "Unknown option ${arg}"; exit 2 ;;
  esac
done
[ -n "${IDENTITY}" ] && [ -f "${IDENTITY}" ] || { log_error "Give the private key file: --identity=/root/age-key.txt"; exit 2; }
case "${TARGET}" in test|production) ;; *) log_error "--target is test or production"; exit 2 ;; esac
if [ "${TARGET}" = "production" ]; then
  [ -n "${TO}" ] || { log_error "Production needs --to=DIR for settings and files (never written over live ones)."; exit 2; }
  [ "${CONFIRM}" = "true" ] || { log_error "Production restores databases into the running containers. Add --yes once you have checked the apps and their empty databases are up."; exit 2; }
fi
require_cmd age

BUCKET="${ATLAS_S3_BUCKET:-atlas-production-backups}"
MOCK_DIR="${ATLAS_OFFSITE_MOCK_DIR:-/var/backups/offsite-mock}"
PROVIDER="${ATLAS_OFFSITE_PROVIDER:-auto}"
if [ "${PROVIDER}" = "auto" ]; then
  if command -v rclone > /dev/null 2>&1; then PROVIDER="rclone"
  elif command -v aws > /dev/null 2>&1; then PROVIDER="aws"
  else PROVIDER="local-mock"; fi
fi
if [ "${PROVIDER}" = "rclone" ]; then
  export RCLONE_S3_PROVIDER="${ATLAS_S3_PROVIDER:-Cloudflare}" RCLONE_S3_ENDPOINT="${ATLAS_S3_ENDPOINT:-}"
  export RCLONE_S3_ACCESS_KEY_ID="${ATLAS_S3_ACCESS_KEY:-}" RCLONE_S3_SECRET_ACCESS_KEY="${ATLAS_S3_SECRET_KEY:-}" RCLONE_S3_NO_CHECK_BUCKET="true"
elif [ "${PROVIDER}" = "aws" ]; then
  export AWS_ACCESS_KEY_ID="${ATLAS_S3_ACCESS_KEY:-}" AWS_SECRET_ACCESS_KEY="${ATLAS_S3_SECRET_KEY:-}"
fi

# Every object under a prefix, one key per line, relative to atlas-backups/.
remote_list() {
  case "${PROVIDER}" in
    rclone) rclone lsf ":s3:${BUCKET}/atlas-backups/$1" --recursive --files-only --s3-no-check-bucket 2> /dev/null | sed "s|^|$1|" ;;
    aws) aws s3 ls "s3://${BUCKET}/atlas-backups/$1" --recursive 2> /dev/null | awk '{print $4}' | sed 's|^atlas-backups/||' ;;
    local-mock) (cd "${MOCK_DIR}/atlas-backups" 2> /dev/null && find "./$1" -type f | sed 's|^\./||') ;;
  esac
}
remote_get() {
  case "${PROVIDER}" in
    rclone) rclone copyto ":s3:${BUCKET}/atlas-backups/$1" "$2" --s3-no-check-bucket ;;
    aws) aws s3 cp --only-show-errors "s3://${BUCKET}/atlas-backups/$1" "$2" ;;
    local-mock) cp "${MOCK_DIR}/atlas-backups/$1" "$2" ;;
  esac
}

WORK="$(mktemp -d)"
chmod 700 "${WORK}"
trap 'rm -rf "${WORK}"' EXIT

if [ -z "${APPS}" ]; then
  APPS="$(remote_list "" | cut -d/ -f1 | sort -u | grep -E '^[a-zA-Z0-9][a-zA-Z0-9_.-]*$' | paste -sd, - || true)"
fi
[ -n "${APPS}" ] || { log_error "No apps found in s3://${BUCKET}/atlas-backups/. Check the bucket settings."; exit 1; }

# Downloads the newest copy of one kind, checks its sha256 when one was uploaded, decrypts it.
# Prints the decrypted path; returns 1 with the reason in ${WORK}/why.
fetch_newest() {
  local app="$1" kind="$2" pattern key
  case "${kind}" in
    database) pattern="/${app}-[0-9]{8}T[0-9]{6}Z\\.sql\\.gz\\.age$" ;;
    *) pattern="/${app}-${kind}-[0-9]{8}T[0-9]{6}Z\\.tar\\.gz\\.age$" ;;
  esac
  key="$(remote_list "${app}/" | grep -E "${pattern}" | awk -F/ '{print $NF"\t"$0}' | sort -r | head -n 1 | cut -f2 || true)"
  [ -n "${key}" ] || { echo "no offsite copy" > "${WORK}/why"; return 1; }
  local enc="${WORK}/$(basename "${key}")" plain
  plain="${enc%.age}"
  remote_get "${key}" "${enc}" > /dev/null 2>&1 || { echo "download failed (${key})" > "${WORK}/why"; return 1; }
  if remote_get "${key}.sha256" "${enc}.sha256" > /dev/null 2>&1; then
    [ "$(cut -d' ' -f1 < "${enc}.sha256")" = "$(sha256sum "${enc}" | cut -d' ' -f1)" ] || { echo "checksum does not match (${key})" > "${WORK}/why"; return 1; }
  fi
  age -d -i "${IDENTITY}" -o "${plain}" "${enc}" 2> /dev/null || { echo "the key does not open ${key}" > "${WORK}/why"; return 1; }
  rm -f "${enc}"
  echo "${key}" > "${plain}.key"
  printf '%s\n' "${plain}"
}

RESULTS="${WORK}/results.jsonl"
: > "${RESULTS}"
record() { # app kind ok seconds copy detail
  python3 -I -c 'import json,sys; a=sys.argv; print(json.dumps({"app":a[1],"kind":a[2],"passed":a[3]=="true","duration_s":int(a[4]),"copy":a[5],"detail":a[6]}))' "$@" >> "${RESULTS}"
}

STARTED="$(date +%s)"
log_info "Rebuilding from s3://${BUCKET} (${TARGET}): ${APPS//,/, }"
failed=0
IFS=',' read -r -a app_list <<< "${APPS}"
for app in "${app_list[@]}"; do
  validate_app_name "${app}" || { failed=$((failed + 1)); continue; }

  for kind in settings database files; do
    t0="$(date +%s)"
    if ! plain="$(fetch_newest "${app}" "${kind}")"; then
      why="$(cat "${WORK}/why")"
      # Not every app has a database, files or settings; one with none at all fails below.
      [ "${why}" = "no offsite copy" ] && continue
      record "${app}" "${kind}" false "$(( $(date +%s) - t0 ))" "" "${why}"
      log_error "${app} ${kind}: ${why}"
      failed=$((failed + 1))
      continue
    fi
    copy="$(cat "${plain}.key")"
    detail="" ok=true
    case "${kind}" in
      settings|files)
        if out="$(python3 -I "${SCRIPT_DIR}/lib/files_backup.py" check "${plain}" 2>&1)"; then
          detail="$(python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); n=d["files"]; print(str(n) + (" file" if n == 1 else " files") + " read back")' "${out}")"
          if [ "${TARGET}" = "production" ]; then
            mkdir -p "${TO}/${app}/${kind}" && chmod 700 "${TO}/${app}"
            python3 -I "${SCRIPT_DIR}/lib/files_backup.py" restore "${plain}" "${TO}/${app}/${kind}" > /dev/null && detail="${detail}; unpacked into ${TO}/${app}/${kind}"
          fi
        else
          ok=false; detail="archive is damaged: ${out}"
        fi
        ;;
      database)
        if ! gzip -t "${plain}" 2> /dev/null; then
          ok=false; detail="dump is damaged (gzip)"
        elif [ "${CHECK_ONLY}" = "true" ] || ! command -v docker > /dev/null 2>&1; then
          detail="decrypted and checked; not restored ($([ "${CHECK_ONLY}" = "true" ] && echo "--check-only" || echo "no Docker here"))"
        else
          # restore-offsite.sh downloads again by name and restores through restore.sh,
          # which records row counts. Here we hand it the copy we already proved.
          if "${SCRIPT_DIR}/restore-offsite.sh" --app="${app}" --file="atlas-backups/${copy}" --key-file="${IDENTITY}" --target="${TARGET}" > "${WORK}/db.log" 2>&1; then
            detail="restored into a $([ "${TARGET}" = "test" ] && echo "throwaway container" || echo "running database") and verified"
          else
            ok=false; detail="restore failed: $(grep -E 'ERROR|FAIL' "${WORK}/db.log" | tail -n 1 | sed 's/\x1b\[[0-9;]*m//g' | cut -c1-200)"
          fi
        fi
        ;;
    esac
    rm -f "${plain}" "${plain}.key"
    record "${app}" "${kind}" "${ok}" "$(( $(date +%s) - t0 ))" "${copy}" "${detail}"
    if [ "${ok}" = "true" ]; then log_pass "${app} ${kind}: ${detail} ($(( $(date +%s) - t0 )) s)"; else log_error "${app} ${kind}: ${detail}"; failed=$((failed + 1)); fi
  done
  if ! grep -q "\"app\": \"${app}\"" "${RESULTS}"; then
    record "${app}" "database" false 0 "" "no offsite copy of anything"
    log_error "${app}: no offsite copy of anything"
    failed=$((failed + 1))
  fi
done
TOTAL="$(( $(date +%s) - STARTED ))"

OUT="${ATLAS_BACKUP_DIR}/.rebuild.json"
mkdir -p "${ATLAS_BACKUP_DIR}" 2> /dev/null || true
python3 -I - "${RESULTS}" "${OUT}" "${TARGET}" "${TOTAL}" "${STARTED}" "$(hostname)" << 'PY' || log_warn "Could not record the rebuild result."
import json, os, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
out = {"format": 1, "target": sys.argv[3], "duration_s": int(sys.argv[4]), "started_at": int(sys.argv[5]),
       "host": sys.argv[6], "passed": bool(rows) and all(r["passed"] for r in rows), "steps": rows}
tmp = sys.argv[2] + ".tmp"
with open(tmp, "w") as fh:
    json.dump(out, fh, indent=1)
os.replace(tmp, sys.argv[2])
PY

python3 -I "${SCRIPT_DIR}/lib/heartbeat.py" rebuild "${OUT}" 2> /dev/null || true

mins="$(( (TOTAL + 59) / 60 ))"
if [ "${failed}" -eq 0 ]; then
  log_success "Rebuild ${TARGET} passed for ${APPS//,/, } in ${mins} min, from offsite copies only."
  exit 0
fi
log_error "Rebuild ${TARGET}: ${failed} step(s) failed. See above; result in ${OUT}."
send_atlas_notification "FAILURE" "Shaida Rebuild Drill Failed" "${failed} step(s) failed rebuilding from offsite copies on host \`$(hostname)\`." || true
exit 1
