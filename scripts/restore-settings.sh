#!/usr/bin/env bash
# ==============================================================================
# Shaida — Restore an app's settings (.env, compose files, Shaida's own settings)
# ==============================================================================
# Puts the files from a settings archive into a NEW folder, never over the live ones,
# so you can compare and copy back what you need.
#
#   shaida restore settings <app> --to=/root/restored [--archive=FILE] [--identity=KEY]
#
# Without --archive, the newest local settings archive is used. An archive ending in .age
# (the offsite copy, e.g. downloaded to a new server) needs --identity, the private key file.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"

APP="" TO="" ARCHIVE="" IDENTITY=""
for arg in "$@"; do
  case "${arg}" in
    --to=*) TO="${arg#*=}" ;;
    --archive=*) ARCHIVE="${arg#*=}" ;;
    --identity=*) IDENTITY="${arg#*=}" ;;
    --app=*) APP="${arg#*=}" ;;
    -h|--help) sed -n 2,12p "$0"; exit 0 ;;
    -*) log_error "Unknown option ${arg}"; exit 2 ;;
    *) APP="${arg}" ;;
  esac
done
if [ -z "${APP}" ] || [ -z "${TO}" ]; then
  log_error "Usage: shaida restore settings <app> --to=DIR [--archive=FILE] [--identity=KEY]"
  exit 2
fi
validate_app_name "${APP}" || exit 1
if [ -e "${TO}" ] && [ -n "$(ls -A "${TO}" 2>/dev/null)" ]; then
  log_error "${TO} is not empty. Give a new folder: restored settings never overwrite anything."
  exit 1
fi

BACKUP_DIR="${ATLAS_BACKUP_DIR}"
if [ -z "${ARCHIVE}" ]; then
  ARCHIVE="$(find "${BACKUP_DIR}/${APP}" -maxdepth 1 -type f -name "${APP}-settings-*.tar.gz" 2>/dev/null | sort -r | head -n 1)"
  [ -z "${ARCHIVE}" ] && { log_error "No settings archive for '${APP}' in ${BACKUP_DIR}/${APP}."; exit 1; }
fi
[ -f "${ARCHIVE}" ] || { log_error "No file at ${ARCHIVE}"; exit 1; }

WORK="$(mktemp -d)"
chmod 700 "${WORK}"
trap 'rm -rf "${WORK}"' EXIT
PLAIN="${ARCHIVE}"
if [[ "${ARCHIVE}" == *.age ]]; then
  [ -n "${IDENTITY}" ] || { log_error "${ARCHIVE} is encrypted: add --identity=/path/to/private-key.txt"; exit 1; }
  require_cmd age
  PLAIN="${WORK}/settings.tar.gz"
  age -d -i "${IDENTITY}" -o "${PLAIN}" "${ARCHIVE}" || { log_error "That key does not open ${ARCHIVE}."; exit 1; }
fi

MANIFEST="${ARCHIVE%.age}.manifest.json"
if [ -f "${MANIFEST}" ]; then
  python3 -I "${SCRIPT_DIR}/lib/files_backup.py" verify "${PLAIN}" "${MANIFEST}" > /dev/null \
    || { log_error "The archive does not match its manifest; it may be damaged. Nothing restored."; exit 1; }
  log_pass "Archive matches its manifest, file for file."
else
  log_warn "No manifest next to the archive, so it cannot be checked first (normal for a downloaded copy)."
fi

mkdir -p "${TO}"
chmod 700 "${TO}"
python3 -I "${SCRIPT_DIR}/lib/files_backup.py" restore "${PLAIN}" "${TO}" > /dev/null
log_success "Settings for '${APP}' restored into ${TO} (readable by you only)."
log_info "files/ holds single files, named after their old path (e.g. srv_app_.env); paths/ holds folders."
log_info "Compare with: diff ${TO}/files/<name> <live file>. Copy back only what you need."
