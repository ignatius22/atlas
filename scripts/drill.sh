#!/usr/bin/env bash
# ==============================================================================
# Shaida — Scheduled Restore Drill
# ==============================================================================
# Restores the newest local backup of each app into a throwaway container and
# verifies every table's row count against the backup's manifest.
# Results are written next to each archive as <archive>.drill.json.
#
# Usage:
#   ./scripts/drill.sh --all
#   ./scripts/drill.sh --app=myapp
# ==============================================================================
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=scripts/lib/notify.sh
if [ -f "${SCRIPT_DIR}/lib/notify.sh" ]; then
  source "${SCRIPT_DIR}/lib/notify.sh"
fi

APP_TARGET=""
ALL_APPS=false
CUSTOM_CONFIG=""

print_usage() {
  cat << EOF
Shaida Restore Drill

Usage:
  $(basename "$0") --all | --app=APP_NAME [options]

Options:
  -a, --app=APP_NAME      Drill one application
  --all                   Drill every registered application with backups enabled
  -c, --config=PATH       Path to custom apps.yml configuration file
  -h, --help              Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -a=*|--app=*) APP_TARGET="${1#*=}"; shift ;;
    -a|--app)
      if [ -z "${2:-}" ]; then log_error "Option --app requires an argument"; exit 2; fi
      APP_TARGET="$2"; shift 2 ;;
    --all) ALL_APPS=true; shift ;;
    -c=*|--config=*) CUSTOM_CONFIG="${1#*=}"; shift ;;
    -c|--config)
      if [ -z "${2:-}" ]; then log_error "Option --config requires an argument"; exit 2; fi
      CUSTOM_CONFIG="$2"; shift 2 ;;
    -h|--help) print_usage; exit 0 ;;
    *) log_error "Unknown option: $1"; print_usage; exit 2 ;;
  esac
done

if [ -n "${CUSTOM_CONFIG}" ]; then
  export ATLAS_CONFIG_FILE="${CUSTOM_CONFIG}"
fi

if [ "${ALL_APPS}" != "true" ] && [ -z "${APP_TARGET}" ]; then
  log_error "Specify --app=APP_NAME or --all."
  print_usage
  exit 2
fi

check_pyyaml_dependency
require_cmd docker

# One drill at a time (kernel lock: released automatically if this process dies)
if ! acquire_atlas_lock drill; then
  log_error "Another restore drill is already running (lock: ${ATLAS_LOCK_FILE}). Exiting."
  exit 1
fi

if [ "${ALL_APPS}" = "true" ]; then
  apps="$(list_registered_apps)"
else
  if ! validate_app_name "${APP_TARGET}"; then exit 1; fi
  apps="${APP_TARGET}"
fi

if [ -z "${apps}" ]; then
  log_error "No applications found in configuration registry."
  exit 1
fi

# Read the newest files archive end to end and compare every file's size and
# checksum with what was recorded at backup time. Records <archive>.drill.json.
drill_files() {
  local app="$1" kind="${2:-files}"
  local Kind="Files"
  [ "${kind}" = "settings" ] && Kind="Settings"
  local archive
  archive="$(find "${ATLAS_BACKUP_DIR}/${app}" -maxdepth 1 -type f -name "${app}-${kind}-*.tar.gz" | sort -r | head -n 1)"
  local started
  started="$(date +%s)"
  local work
  work="$(mktemp -d)"
  local passed=false reason=""

  if [ ! -f "${archive}.manifest.json" ]; then
    reason="No manifest recorded for this ${kind} archive."
  elif [ -f "${archive}.sha256" ] && [ "$(cut -d' ' -f1 < "${archive}.sha256")" != "$(sha256sum "${archive}" | cut -d' ' -f1)" ]; then
    reason="Archive checksum does not match; the file was modified or corrupted."
  elif python3 -I "${SCRIPT_DIR}/lib/files_backup.py" verify "${archive}" "${archive}.manifest.json" > "${work}/verify.json" 2> "${work}/err"; then
    passed=true
  else
    if [ -s "${work}/verify.json" ]; then
      reason="Restored files do not match the backup: $(python3 -I "${SCRIPT_DIR}/lib/files_backup.py" summary "${work}/verify.json")"
    else
      reason="Archive could not be read: $(head -c 200 "${work}/err")"
    fi
  fi

  python3 -I - "${archive}.drill.json" "${app}" "$(basename "${archive}")" "${passed}" "${reason}" "${started}" "${work}/verify.json" "${kind}" << 'PYEOF' || log_warn "Could not record ${kind} drill result."
import json, os, sys, time
out, app, backup, passed, reason, started, verify_path, kind = sys.argv[1:9]
result = {"format": 1, "kind": kind, "app": app, "backup": backup, "passed": passed == "true",
          "checked_at": int(time.time()), "duration_s": int(time.time()) - int(started), "reason": reason}
if os.path.exists(verify_path) and os.path.getsize(verify_path):
    try:
        result.update(json.load(open(verify_path)))
    except ValueError:
        pass
tmp = f"{out}.tmp.{os.getpid()}"
with open(tmp, "w") as fh:
    json.dump(result, fh, indent=2)
os.replace(tmp, out)
PYEOF
  rm -rf "${work}"

  if [ "${passed}" = "true" ]; then
    log_success "${Kind} drill passed for '${app}': $(python3 -I "${SCRIPT_DIR}/lib/files_backup.py" summary "${archive}.drill.json" 2>/dev/null || echo verified)."
    return 0
  fi
  log_error "${Kind} drill FAILED for '${app}': ${reason}"
  send_atlas_notification "FAILURE" "Shaida ${Kind} Drill Failed" "Application: \`${app}\`\nArchive: \`$(basename "${archive}")\`\nError: ${reason}\nHost: \`$(hostname)\`" || true
  return 1
}

passed=0
failed=0
skipped=0
missing_apps=()
failed_apps=()

for app in ${apps}; do
  if [ "$(get_app_property "${app}" "database.backup")" = "false" ]; then
    log_info "Skipping '${app}': database backups are disabled."
    skipped=$((skipped + 1))
    continue
  fi
  has_db=false
  has_files=false
  has_settings=false
  compgen -G "${ATLAS_BACKUP_DIR}/${app}/${app}-*.sql.gz" > /dev/null && has_db=true
  compgen -G "${ATLAS_BACKUP_DIR}/${app}/${app}-files-*.tar.gz" > /dev/null && has_files=true
  compgen -G "${ATLAS_BACKUP_DIR}/${app}/${app}-settings-*.tar.gz" > /dev/null && has_settings=true
  # An app with only settings (no database or files configured) is drilled on its
  # settings. One whose database or files are configured but missing is still a failure:
  # a settings copy must never hide a backup that stopped.
  configured_data=false
  { [ -n "$(get_app_property "${app}" "database")" ] || [ -n "$(get_app_property "${app}" "files")" ]; } && configured_data=true
  if [ "${has_db}" = "false" ] && [ "${has_files}" = "false" ] && { [ "${configured_data}" = "true" ] || [ "${has_settings}" = "false" ]; }; then
    # An app that should have backups but has none is a failure, not a skip:
    # it usually means backups are being written somewhere else, or not at all.
    log_error "No backups of '${app}' in ${ATLAS_BACKUP_DIR}/${app}: nothing to verify."
    missing_apps+=("${app}")
    continue
  fi

  if [ "${has_db}" = "true" ]; then
    log_info "=== Restore drill: ${app} (database) ==="
    restore_args=("--app=${app}" "--target=test")
    if [ -n "${CUSTOM_CONFIG}" ]; then restore_args+=("--config=${CUSTOM_CONFIG}"); fi
    # restore.sh records the result and sends the failure alert itself.
    if "${SCRIPT_DIR}/restore.sh" "${restore_args[@]}"; then
      passed=$((passed + 1))
    else
      failed=$((failed + 1))
      failed_apps+=("${app}")
    fi
  fi

  if [ "${has_files}" = "true" ]; then
    log_info "=== Restore drill: ${app} (files) ==="
    if drill_files "${app}"; then
      passed=$((passed + 1))
    else
      failed=$((failed + 1))
      failed_apps+=("${app} (files)")
    fi
  fi

  if [ "${has_settings}" = "true" ]; then
    log_info "=== Restore drill: ${app} (settings) ==="
    if drill_files "${app}" settings; then
      passed=$((passed + 1))
    else
      failed=$((failed + 1))
      failed_apps+=("${app} (settings)")
    fi
  fi
done

log_info "Restore drills finished: ${passed} passed, ${failed} failed, ${skipped} skipped, ${#missing_apps[@]} with no backups."

if [ "${#missing_apps[@]}" -gt 0 ]; then
  send_atlas_notification "FAILURE" "Shaida Restore Drill Found No Backups" \
    "No backups found in \`${ATLAS_BACKUP_DIR}\` on host \`$(hostname)\` for: ${missing_apps[*]}\nCheck \`journalctl -u atlas-backup.service -n 200 --no-pager\` and the backup directory setting." || true
fi

if [ "${failed}" -gt 0 ] || [ "${#missing_apps[@]}" -gt 0 ]; then
  [ "${failed}" -gt 0 ] && send_atlas_notification "FAILURE" "Shaida Restore Drills Failed" \
    "${failed} of $((passed + failed)) restore drills failed on host \`$(hostname)\`: ${failed_apps[*]}\nInspect: \`journalctl -u atlas-drill.service -n 200 --no-pager\`" || true
  exit 1
fi
exit 0
