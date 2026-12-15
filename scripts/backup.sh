#!/usr/bin/env bash
# ==============================================================================
# Shaida Production Template — Database Backup Engine (Hardened V1)
# ==============================================================================
# Usage:
#   APP=myapp ./scripts/backup.sh
#   ./scripts/backup.sh --app=myapp
#   ./scripts/backup.sh --all
#   ./scripts/backup.sh --app=myapp --dry-run
# ==============================================================================
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=scripts/lib/notify.sh
if [ -f "${SCRIPT_DIR}/lib/notify.sh" ]; then
  source "${SCRIPT_DIR}/lib/notify.sh"
fi

APP_TARGET="${APP:-}"
ALL_APPS=false
DRY_RUN=false
FILES_MODE="auto"   # auto (respect files.every_hours), force, skip, only
CUSTOM_CONFIG=""

print_usage() {
  cat << EOF
Shaida Database Backup Engine (V1 Hardened)

Usage:
  $(basename "$0") [options]

Options:
  -a, --app=APP_NAME      Application identifier to back up (e.g. --app=myapp)
  --all                   Back up all registered applications with backup enabled
  -c, --config=PATH       Path to custom apps.yml configuration file
  -d, --dry-run           Simulate backup steps without dumping data
  --files-now             Back up files and volumes now, ignoring files.every_hours
  --skip-files            Back up databases only
  --files-only            Back up files and volumes only (implies --files-now)
  -h, --help              Show this help message

Environment Variables:
  APP                     Application identifier (alternative to --app)
  ATLAS_CONFIG_FILE       Custom apps.yml path
  RETENTION_DAYS          Override backup retention days

Examples:
  APP=example-app ./scripts/backup.sh
  ./scripts/backup.sh --app=example-app --dry-run
  ./scripts/backup.sh --all
EOF
}

# Parse command line arguments
while [ $# -gt 0 ]; do
  case "$1" in
    -a=*|--app=*)
      APP_TARGET="${1#*=}"
      shift
      ;;
    -a|--app)
      if [ -z "${2:-}" ]; then log_error "Option --app requires an argument"; exit 2; fi
      APP_TARGET="$2"
      shift 2
      ;;
    --all)
      ALL_APPS=true
      shift
      ;;
    -c=*|--config=*)
      CUSTOM_CONFIG="${1#*=}"
      shift
      ;;
    -c|--config)
      if [ -z "${2:-}" ]; then log_error "Option --config requires an argument"; exit 2; fi
      CUSTOM_CONFIG="$2"
      shift 2
      ;;
    -d|--dry-run)
      DRY_RUN=true
      shift
      ;;
    --files-now)
      FILES_MODE="force"
      shift
      ;;
    --skip-files)
      FILES_MODE="skip"
      shift
      ;;
    --files-only)
      FILES_MODE="only"
      shift
      ;;
    -h|--help)
      print_usage
      exit 0
      ;;
    *)
      log_error "Unknown option: $1"
      print_usage
      exit 2
      ;;
  esac
done

if [ -n "${CUSTOM_CONFIG}" ]; then
  export ATLAS_CONFIG_FILE="${CUSTOM_CONFIG}"
fi

# Preflight check for PyYAML
check_pyyaml_dependency

# One backup run at a time (kernel lock: released automatically if this process dies)
if ! acquire_atlas_lock backup; then
  log_error "Another Shaida backup process is currently running (lock: ${ATLAS_LOCK_FILE}). Exiting."
  exit 1
fi

# Load global backup defaults
BACKUP_CONFIG_FILE="$(find_backup_config || true)"
# Resolved in common.sh (scripts/lib/atlas_paths.py) so sync, drills and
# restores read the same directory this script writes to.
GLOBAL_BACKUP_DIR="${ATLAS_BACKUP_DIR}"
GLOBAL_RETENTION=14

if [ -n "${BACKUP_CONFIG_FILE}" ] && [ -f "${BACKUP_CONFIG_FILE}" ]; then
  C_RET="$(query_yaml "${BACKUP_CONFIG_FILE}" "backup.default_retention_days")"
  if [ -n "${C_RET}" ] && [ "${C_RET}" != "null" ]; then GLOBAL_RETENTION="${C_RET}"; fi
fi

# Function to execute database backup for a single application
backup_single_app() {
  local app="$1"
  local start_time
  start_time="$(date +%s)"
  
  # Step 1: Validate application name against regex to prevent path traversal
  if ! validate_app_name "${app}"; then
    return 1
  fi
  
  log_info "=================================================="
  log_info "Starting backup for application: ${app}"
  log_info "Timestamp: $(iso_timestamp)"
  
  if ! is_app_registered "${app}"; then
    log_error "Application '${app}' is not registered in configuration."
    return 1
  fi
  
  if [ -z "$(get_app_property "${app}" "database")" ]; then
    log_info "No database configured for '${app}'. Skipping database backup."
    return 0
  fi

  local db_enabled
  db_enabled="$(get_app_property "${app}" "database.backup")"
  if [ "${db_enabled}" = "false" ]; then
    log_info "Database backup is explicitly disabled for '${app}'. Skipping."
    return 0
  fi
  
  local db_type
  db_type="$(get_app_property "${app}" "database.type")"
  if [ -z "${db_type}" ] || [ "${db_type}" = "null" ]; then
    db_type="postgres" # Default database adapter
  fi
  
  local container
  container="$(get_app_property "${app}" "database.container")"
  if [ -z "${container}" ] || [ "${container}" = "null" ]; then
    log_error "No database container specified for '${app}' (database.container is empty)."
    return 1
  fi
  
  # Validate container name against injection
  if ! [[ "${container}" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
    log_error "Invalid container name '${container}' configured for '${app}'."
    return 1
  fi
  
  local db_name
  db_name="$(get_app_property "${app}" "database.name")"
  local db_user
  db_user="$(get_app_property "${app}" "database.user")"
  
  local retention="${RETENTION_DAYS:-}"
  if [ -z "${retention}" ]; then
    retention="$(get_app_property "${app}" "database.retention_days")"
    if [ -z "${retention}" ] || [ "${retention}" = "null" ]; then
      retention="${GLOBAL_RETENTION}"
    fi
  fi
  
  local target_dir="${GLOBAL_BACKUP_DIR}/${app}"
  local stamp
  stamp="$(filename_timestamp)"
  local target_file="${target_dir}/${app}-${stamp}.sql.gz"
  
  if [ "${DRY_RUN}" = "true" ]; then
    log_info "[DRY-RUN] Target Directory:   ${target_dir}"
    log_info "[DRY-RUN] Container:          ${container}"
    log_info "[DRY-RUN] Database Type:      ${db_type}"
    log_info "[DRY-RUN] Target File:        ${target_file}"
    log_info "[DRY-RUN] Retention Policy:   ${retention} days"
    return 0
  fi
  
  mkdir -p "${target_dir}"
  
  # Check if docker is available
  require_cmd docker
  
  # Verify container is running
  if ! docker inspect "${container}" >/dev/null 2>&1; then
    log_error "Database container '${container}' was not found on this host."
    send_atlas_notification "FAILURE" "Database Backup Failed" "Application: \`${app}\`\nContainer: \`${container}\`\nError: Container not found on host \`$(hostname)\`." || true
    record_scheduler_run_result "failure" || true
    return 1
  fi
  
  local container_running
  container_running="$(docker inspect --format '{{.State.Running}}' "${container}" 2>/dev/null || echo "false")"
  if [ "${container_running}" != "true" ]; then
    log_error "Database container '${container}' is not running."
    send_atlas_notification "FAILURE" "Database Backup Failed" "Application: \`${app}\`\nContainer: \`${container}\`\nError: Container is not in running state on \`$(hostname)\`." || true
    record_scheduler_run_result "failure" || true
    return 1
  fi
  
  # Temporary holding file during dump stream
  local temp_target="${target_file}.tmp.$$"
  
  # Safety cleanup trap on failure
  cleanup_failed_backup() {
    rm -f "${temp_target}" "${target_file}" "${target_file}.sha256" "${target_file}.manifest.json"
    send_atlas_notification "FAILURE" "Database Backup Failed" "Application: \`${app}\`\nContainer: \`${container}\`\nHost: \`$(hostname)\`" || true
  }
  trap cleanup_failed_backup ERR
  
  case "${db_type}" in
    postgres|postgresql)
      log_info "Executing PostgreSQL dump from container '${container}'..."
      
      # Extract credentials dynamically from container env if not explicitly provided
      if [ -z "${db_user}" ] || [ "${db_user}" = "null" ]; then
        db_user="$(docker exec "${container}" printenv POSTGRES_USER 2>/dev/null || echo "postgres")"
      fi
      if [ -z "${db_name}" ] || [ "${db_name}" = "null" ]; then
        db_name="$(docker exec "${container}" printenv POSTGRES_DB 2>/dev/null || echo "${db_user}")"
      fi
      
      # Stream pg_dump through gzip directly to temporary target archive
      # set -o pipefail ensures failure on pg_dump aborts the pipeline
      # errexit does not apply inside this function when it is called from an
      # if, so check the pipeline explicitly and report pg_dump's own error.
      if ! docker exec -i "${container}" sh -c 'export PGPASSWORD="${POSTGRES_PASSWORD:-}"; exec pg_dump -U "$1" -d "$2" --no-owner --clean --if-exists' _ "${db_user}" "${db_name}" \
        2> "${temp_target}.err" | gzip -9 > "${temp_target}"; then
        log_error "pg_dump failed for '${app}': $(grep -v '^\s*$' "${temp_target}.err" | tail -n 2 | tr '\n' ' ' | cut -c1-300)"
        rm -f "${temp_target}.err"
        cleanup_failed_backup
        return 1
      fi
      rm -f "${temp_target}.err"
      ;;
      
    mysql|mariadb)
      log_info "Executing ${db_type} dump from container '${container}'..."
      if [ -z "${db_name}" ] || [ "${db_name}" = "null" ]; then
        db_name="$(docker exec "${container}" sh -c 'printf %s "${MARIADB_DATABASE:-${MYSQL_DATABASE:-}}"' 2>/dev/null || true)"
      fi
      if [ -z "${db_name}" ]; then
        log_error "No database name for '${app}'. Set database.name in apps.yml."
        cleanup_failed_backup
        return 1
      fi
      if [ -z "${db_user}" ] || [ "${db_user}" = "null" ]; then
        db_user="root"
      fi
      # The password is read inside the container from the image's standard
      # variables, so it never appears on the host command line.
      # --single-transaction: consistent snapshot of InnoDB tables without locking.
      docker exec -i "${container}" sh -c '
        user="$1"; db="$2"
        if [ "$user" = "root" ]; then pw="${MARIADB_ROOT_PASSWORD:-${MYSQL_ROOT_PASSWORD:-}}"; else pw="${MARIADB_PASSWORD:-${MYSQL_PASSWORD:-}}"; fi
        if command -v mariadb-dump >/dev/null 2>&1; then dump=mariadb-dump; else dump=mysqldump; fi
        export MYSQL_PWD="$pw"
        exec "$dump" -u"$user" --single-transaction --quick --no-tablespaces --routines --triggers --events --hex-blob --default-character-set=utf8mb4 "$db"
      ' _ "${db_user}" "${db_name}" 2> "${temp_target}.err" | gzip -9 > "${temp_target}" || {
        log_error "${db_type} dump failed for '${app}': $(grep -v -e '^\s*$' -e 'Using a password' "${temp_target}.err" | tail -n 2 | tr '\n' ' ' | cut -c1-300)"
        rm -f "${temp_target}.err"
        cleanup_failed_backup
        return 1
      }
      rm -f "${temp_target}.err"
      ;;

    mongodb|mongo)
      log_info "Executing MongoDB dump from container '${container}'..."
      # All databases unless database.name is set. Credentials come from the
      # image's standard variables inside the container and are passed to
      # mongodump in a private config file, so they never appear in a process
      # list (container processes are visible from the host).
      if [ "${db_name}" = "null" ]; then db_name=""; fi
      docker exec -i "${container}" sh -c '
        db="$1"
        user="${MONGO_INITDB_ROOT_USERNAME:-${MONGODB_ROOT_USER:-}}"
        pw="${MONGO_INITDB_ROOT_PASSWORD:-${MONGODB_ROOT_PASSWORD:-}}"
        if [ -z "$user" ] && [ -n "${MONGODB_ROOT_PASSWORD:-}" ]; then user=root; fi
        set -- --archive --quiet
        if [ -n "$db" ]; then set -- "$@" --db="$db"; fi
        if [ -n "$user" ]; then
          cfg="$(mktemp)"; chmod 600 "$cfg"
          esc="$(printf %s "$pw" | sed -e "s/[\\\\\"]/\\\\&/g")"
          printf "password: \"%s\"\n" "$esc" > "$cfg"
          mongodump "$@" --username="$user" --authenticationDatabase=admin --config="$cfg"; rc=$?
          rm -f "$cfg"; exit $rc
        fi
        exec mongodump "$@"
      ' _ "${db_name}" 2> "${temp_target}.err" | gzip -9 > "${temp_target}" || {
        log_error "mongodump failed for '${app}': $(grep -v '^\s*$' "${temp_target}.err" | tail -n 2 | tr '\n' ' ' | cut -c1-300)"
        rm -f "${temp_target}.err"
        cleanup_failed_backup
        return 1
      }
      rm -f "${temp_target}.err"
      ;;

    *)
      log_error "Unsupported database type '${db_type}'. Supported: postgres, mysql, mariadb, mongodb."
      return 1
      ;;
  esac
  
  # --------------------------------------------------------------------------
  # HARDENED VERIFICATION (Prevent 0-byte or corrupted false-positive backups)
  # --------------------------------------------------------------------------
  log_info "Validating backup integrity and SQL content..."
  
  # Check 1: File must exist
  if [ ! -f "${temp_target}" ]; then
    log_error "Backup artifact was not created: ${temp_target}"
    cleanup_failed_backup
    return 1
  fi
  
  # Check 2: Gzip stream integrity
  if ! gzip -t "${temp_target}" 2>/dev/null; then
    log_error "Gzip stream integrity check failed: ${temp_target}"
    cleanup_failed_backup
    return 1
  fi
  
  # Check 3: Decompressed SQL stream byte count (Must be > 50 bytes)
  local decompressed_bytes
  decompressed_bytes="$(gzip -dc "${temp_target}" 2>/dev/null | wc -c | tr -d ' ')"
  if [ "${decompressed_bytes}" -lt 50 ]; then
    log_error "Backup verification failed: Decompressed SQL stream is empty or too small (${decompressed_bytes} bytes)."
    cleanup_failed_backup
    return 1
  fi
  
  # Check 4: Header verification (Must contain valid dump markers). MongoDB
  # archives are binary; their structure is checked by the manifest below.
  local sql_header
  sql_header="$( (set +o pipefail; gzip -dc "${temp_target}" 2>/dev/null | head -c 4000) | tr -d '\0' || true )"
  if [[ "${db_type}" != mongo* ]] && ! echo "${sql_header}" | grep -qE "(PostgreSQL database dump|MySQL dump|MariaDB dump|SET statement_timeout|CREATE |ALTER |DROP |COPY )"; then
    log_error "Backup verification failed: Archive does not contain valid SQL dump headers."
    cleanup_failed_backup
    return 1
  fi
  
  # Check 5: Record what this backup contains (tables and exact row counts,
  # read from the dump's COPY blocks). Restore drills verify against it.
  # A COPY block without its terminator means a truncated dump.
  if ! python3 -I "${SCRIPT_DIR}/lib/dump_manifest.py" manifest "${temp_target}" > "${target_file}.manifest.json.tmp.$$"; then
    log_error "Backup verification failed: could not read table data from the dump (truncated or unreadable)."
    rm -f "${target_file}.manifest.json.tmp.$$"
    cleanup_failed_backup
    return 1
  fi

  # Move temporary target into final target filename
  mv -f "${temp_target}" "${target_file}"
  mv -f "${target_file}.manifest.json.tmp.$$" "${target_file}.manifest.json"
  
  # Check 6: Generate SHA-256 Checksum
  sha256sum "${target_file}" > "${target_file}.sha256"
  
  local file_size
  file_size="$(du -sh "${target_file}" | cut -f1)"
  local checksum
  checksum="$(cut -d' ' -f1 < "${target_file}.sha256")"
  
  # Check 7: Enforce retention policy strictly within target_dir
  local pruned_count=0
  local preserved_count=0
  if [ "${retention}" -gt 0 ]; then
    while IFS= read -r -d '' old_file; do
      if [ -n "${old_file}" ] && [ -f "${old_file}" ]; then
        if [ -f "${old_file}.synced" ]; then
          log_info "Pruning replicated expired backup: $(basename "${old_file}")"
          rm -f "${old_file}" "${old_file}.sha256" "${old_file}.age" "${old_file}.age.sha256" "${old_file}.meta.json" "${old_file}.manifest.json" "${old_file}.drill.json" "${old_file}.synced"
          pruned_count=$((pruned_count + 1))
        else
          log_warn "PRESERVING un-replicated backup despite retention expiry: $(basename "${old_file}") (missing .synced durability marker)"
          preserved_count=$((preserved_count + 1))
        fi
      fi
    done < <(find "${target_dir}" -maxdepth 1 -type f -name "${app}-*.sql.gz" -mtime "+${retention}" -print0 2>/dev/null || true)
  fi
  
  # Disable error trap on clean exit
  trap - ERR
  
  local end_time
  end_time="$(date +%s)"
  local duration=$((end_time - start_time))
  
  log_success "Backup completed and verified for '${app}' in ${duration}s"
  log_info "  Archive:           ${target_file}"
  log_info "  Compressed Size:   ${file_size}"
  log_info "  Decompressed Size: ${decompressed_bytes} bytes"
  log_info "  SHA-256 Checksum:  ${checksum}"
  log_info "  Contents:          $(python3 -I "${SCRIPT_DIR}/lib/dump_manifest.py" summary "${target_file}.manifest.json" 2>/dev/null || echo "unknown")"
  log_info "  Retention:         Kept <= ${retention} days (pruned ${pruned_count} replicated files, preserved ${preserved_count} un-replicated files)"
  return 0
}

# ------------------------------------------------------------------------------
# File and volume backups
# ------------------------------------------------------------------------------
# apps.<app>.files:
#   volumes: [myapp_uploads]          Docker named volumes
#   paths: [/var/www/myapp/storage]   Host directories
#   exclude: ["*.log", "cache"]       Globs matched against relative paths and names
#   every_hours: 24                   Minimum hours between file backups (default 24)
#   retention_days: 7                 Default 7; never deletes archives not confirmed offsite
yaml_list() {
  local app="$1" key="$2" idx
  for idx in $(query_yaml_keys "$(find_apps_config)" "apps.${app}.${key}"); do
    get_app_property "${app}" "${key}.${idx}"
  done
}

backup_app_files() {
  local app="$1"
  if [ -z "$(get_app_property "${app}" "files")" ]; then
    return 0
  fi

  local target_dir="${GLOBAL_BACKUP_DIR}/${app}"
  local every_hours retention
  every_hours="$(get_app_property "${app}" "files.every_hours")"
  [[ "${every_hours}" =~ ^[0-9]+$ ]] || every_hours=24
  retention="$(get_app_property "${app}" "files.retention_days")"
  [[ "${retention}" =~ ^[0-9]+$ ]] || retention=7

  if [ "${FILES_MODE}" = "auto" ] && [ -d "${target_dir}" ]; then
    # The backup timer wakes every 6 hours. A files backup taken between two runs (the
    # first one after install, or one made by hand) would otherwise wait a whole extra
    # run and be up to 30 hours old before the next. So "recent" leaves a margin of
    # one timer step, capped at a quarter of the interval: daily files then run every
    # 18 to 24 hours, never past the heartbeat's 26-hour "late" line.
    local slack_min=$((every_hours * 60 / 4))
    [ "${slack_min}" -gt 360 ] && slack_min=360
    [ "${slack_min}" -lt 10 ] && slack_min=10
    local recent
    recent="$(find "${target_dir}" -maxdepth 1 -type f -name "${app}-files-*.tar.gz" -mmin "-$((every_hours * 60 - slack_min))" -print -quit 2>/dev/null || true)"
    if [ -n "${recent}" ]; then
      log_info "Files for '${app}' were backed up less than ${every_hours}h ago ($(basename "${recent}")). Skipping."
      return 0
    fi
  fi

  if [ "${DRY_RUN}" = "true" ]; then
    log_info "[DRY-RUN] Files for '${app}': volumes [$(yaml_list "${app}" "files.volumes" | paste -sd, -)] paths [$(yaml_list "${app}" "files.paths" | paste -sd, -)]"
    return 0
  fi

  local args=()
  local vol mount p ex
  while IFS= read -r vol; do
    [ -z "${vol}" ] && continue
    if ! [[ "${vol}" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then
      log_error "Invalid volume name '${vol}' for '${app}'."
      return 1
    fi
    require_cmd docker
    mount="$(docker volume inspect --format '{{.Mountpoint}}' "${vol}" 2>/dev/null || true)"
    if [ -z "${mount}" ] || [ ! -d "${mount}" ]; then
      log_error "Docker volume '${vol}' for '${app}' was not found on this host."
      send_atlas_notification "FAILURE" "File Backup Failed" "Application: \`${app}\`\nVolume \`${vol}\` not found on host \`$(hostname)\`." || true
      return 1
    fi
    args+=(--volume "${vol}=${mount}")
  done < <(yaml_list "${app}" "files.volumes")

  while IFS= read -r p; do
    [ -z "${p}" ] && continue
    if [[ "${p}" != /* ]] || [[ "${p}" == *".."* ]]; then
      log_error "File path for '${app}' must be absolute without '..': ${p}"
      return 1
    fi
    if [ ! -d "${p}" ]; then
      log_error "Directory '${p}' for '${app}' does not exist."
      send_atlas_notification "FAILURE" "File Backup Failed" "Application: \`${app}\`\nDirectory \`${p}\` missing on host \`$(hostname)\`." || true
      return 1
    fi
    args+=(--path "${p}")
  done < <(yaml_list "${app}" "files.paths")

  while IFS= read -r ex; do
    [ -n "${ex}" ] && args+=(--exclude "${ex}")
  done < <(yaml_list "${app}" "files.exclude")

  if [ "${#args[@]}" -eq 0 ]; then
    log_warn "files section for '${app}' lists no volumes or paths. Skipping."
    return 0
  fi

  local target_file="${target_dir}/${app}-files-$(filename_timestamp).tar.gz"

  mkdir -p "${target_dir}"
  log_info "Backing up files for '${app}'..."
  local summary
  if ! summary="$(python3 -I "${SCRIPT_DIR}/lib/files_backup.py" create "${target_file}" "${target_file}.manifest.json" "${args[@]}")"; then
    log_error "File backup failed for '${app}'."
    rm -f "${target_file}" "${target_file}.manifest.json"
    send_atlas_notification "FAILURE" "File Backup Failed" "Application: \`${app}\`\nHost: \`$(hostname)\`" || true
    return 1
  fi
  sha256sum "${target_file}" > "${target_file}.sha256"
  log_success "Files backed up for '${app}': ${summary}"
  log_info "  Archive: ${target_file}"

  # Retention: same durability gate as database backups.
  local old_file
  while IFS= read -r -d '' old_file; do
    if [ -f "${old_file}.synced" ]; then
      log_info "Pruning replicated expired files archive: $(basename "${old_file}")"
      rm -f "${old_file}" "${old_file}.sha256" "${old_file}.age" "${old_file}.age.sha256" "${old_file}.meta.json" "${old_file}.manifest.json" "${old_file}.drill.json" "${old_file}.synced"
    else
      log_warn "PRESERVING un-replicated files archive despite retention expiry: $(basename "${old_file}")"
    fi
  done < <(find "${target_dir}" -maxdepth 1 -type f -name "${app}-files-*.tar.gz" -mtime "+${retention}" -print0 2>/dev/null || true)
  return 0
}

# apps.<app>.settings:
#   paths: [/srv/app/.env, /srv/app/docker-compose.yml, /etc/caddy]   files or folders
#   every_hours: 24        a new copy at least this often, and whenever one of them changes
#   retention_days: 30
# Without paths, Shaida takes the usual ones it finds in apps.<app>.directory (.env,
# compose files, Caddyfile). Every settings archive also holds Shaida's own .env and
# apps.yml, so any one of them is enough to reconnect a rebuilt server. These files hold
# secrets: the local archive is readable by root only, and the offsite copy is encrypted.
SETTINGS_CANDIDATES=(.env .env.production .env.prod docker-compose.yml docker-compose.yaml docker-compose.prod.yml docker-compose.production.yml compose.yml compose.yaml Caddyfile nginx.conf)

backup_app_settings() {
  local app="$1"
  local target_dir="${GLOBAL_BACKUP_DIR}/${app}"
  local every_hours retention
  every_hours="$(get_app_property "${app}" "settings.every_hours")"
  [[ "${every_hours}" =~ ^[0-9]+$ ]] || every_hours=24
  retention="$(get_app_property "${app}" "settings.retention_days")"
  [[ "${retention}" =~ ^[0-9]+$ ]] || retention=30

  local sources=() p
  while IFS= read -r p; do
    [ -z "${p}" ] && continue
    if [[ "${p}" != /* ]] || [[ "${p}" == *".."* ]]; then
      log_error "Settings path for '${app}' must be absolute without '..': ${p}"
      return 1
    fi
    if [ ! -e "${p}" ]; then
      log_error "Settings path '${p}' for '${app}' does not exist."
      send_atlas_notification "FAILURE" "Settings Backup Failed" "Application: \`${app}\`\nMissing: \`${p}\` on host \`$(hostname)\`." || true
      return 1
    fi
    sources+=("${p}")
  done < <(yaml_list "${app}" "settings.paths")

  if [ "${#sources[@]}" -eq 0 ]; then
    local dir
    dir="$(get_app_property "${app}" "directory")"
    if [ -n "${dir}" ] && [ -d "${dir}" ]; then
      for p in "${SETTINGS_CANDIDATES[@]}"; do
        [ -f "${dir}/${p}" ] && sources+=("${dir}/${p}")
      done
    fi
  fi
  # Shaida's own settings: the keys to the bucket, the heartbeat URL, the app list.
  [ -f "${ATLAS_ROOT_DIR}/.env" ] && sources+=("${ATLAS_ROOT_DIR}/.env")
  local cfg
  cfg="$(find_apps_config 2>/dev/null || true)"
  [ -n "${cfg}" ] && [ -f "${cfg}" ] && sources+=("${cfg}")
  if [ "${#sources[@]}" -eq 0 ]; then
    return 0
  fi

  # What the sources look like now (paths, sizes, modification times), to copy again
  # as soon as one changes rather than waiting for the next day.
  local fingerprint
  fingerprint="$(python3 -I - "${sources[@]}" << 'PYEOF'
import hashlib, os, sys
h = hashlib.sha256()
for root in sorted(sys.argv[1:]):
    paths = [root]
    if os.path.isdir(root):
        paths = sorted(os.path.join(d, f) for d, _, fs in os.walk(root) for f in fs)
    for p in paths:
        try:
            st = os.lstat(p)
            h.update(f"{p}\0{st.st_size}\0{int(st.st_mtime)}\n".encode())
        except OSError:
            h.update(f"{p}\0missing\n".encode())
print(h.hexdigest())
PYEOF
)"
  # Unchanged and recent: an identical copy adds nothing, whatever the mode.
  if [ -d "${target_dir}" ]; then
    local newest
    newest="$(find "${target_dir}" -maxdepth 1 -type f -name "${app}-settings-*.tar.gz" -mmin "-$((every_hours * 60 - 10))" 2>/dev/null | sort -r | head -n 1)"
    if [ -n "${newest}" ] && [ "$(cat "${newest}.sources" 2>/dev/null)" = "${fingerprint}" ]; then
      log_info "Settings for '${app}' are unchanged since $(basename "${newest}"). Skipping."
      return 0
    fi
  fi

  if [ "${DRY_RUN}" = "true" ]; then
    log_info "[DRY-RUN] Settings for '${app}': ${sources[*]}"
    return 0
  fi

  local args=(--kind settings)
  for p in "${sources[@]}"; do
    if [ -d "${p}" ]; then args+=(--path "${p}"); else args+=(--file "${p}"); fi
  done

  local target_file="${target_dir}/${app}-settings-$(filename_timestamp).tar.gz"
  mkdir -p "${target_dir}"
  log_info "Backing up settings for '${app}'..."
  local summary
  if ! summary="$( umask 077; python3 -I "${SCRIPT_DIR}/lib/files_backup.py" create "${target_file}" "${target_file}.manifest.json" "${args[@]}" )"; then
    log_error "Settings backup failed for '${app}'."
    rm -f "${target_file}" "${target_file}.manifest.json"
    send_atlas_notification "FAILURE" "Settings Backup Failed" "Application: \`${app}\`\nHost: \`$(hostname)\`" || true
    return 1
  fi
  chmod 600 "${target_file}" "${target_file}.manifest.json"
  sha256sum "${target_file}" > "${target_file}.sha256"
  printf '%s\n' "${fingerprint}" > "${target_file}.sources"
  log_success "Settings backed up for '${app}': ${summary}"

  local old_file
  while IFS= read -r -d '' old_file; do
    if [ -f "${old_file}.synced" ]; then
      rm -f "${old_file}" "${old_file}.sha256" "${old_file}.age" "${old_file}.age.sha256" "${old_file}.meta.json" "${old_file}.manifest.json" "${old_file}.drill.json" "${old_file}.sources" "${old_file}.synced"
    else
      log_warn "PRESERVING un-replicated settings archive despite retention expiry: $(basename "${old_file}")"
    fi
  done < <(find "${target_dir}" -maxdepth 1 -type f -name "${app}-settings-*.tar.gz" -mtime "+${retention}" -print0 2>/dev/null || true)
  return 0
}

# Main execution logic
if [ "${ALL_APPS}" = "true" ]; then
  apps_list="$(list_registered_apps)"
  if [ -z "${apps_list}" ]; then
    log_error "No applications found in configuration registry."
    record_scheduler_run_result "failure" || true
    exit 1
  fi
  
  failures=0
  for single_app in ${apps_list}; do
    if [ "${FILES_MODE}" != "only" ] && ! backup_single_app "${single_app}"; then
      failures=$((failures + 1))
    fi
    if [ "${FILES_MODE}" != "skip" ] && ! backup_app_files "${single_app}"; then
      failures=$((failures + 1))
    fi
    if [ "${FILES_MODE}" != "skip" ] && ! backup_app_settings "${single_app}"; then
      failures=$((failures + 1))
    fi
  done
  
  # Point-in-time recovery: pack finished WAL for the offsite sync that follows, and a
  # daily base copy. Only for apps where it was enabled (shaida pitr enable <app>).
  if [ "${DRY_RUN}" != "true" ] && compgen -G "${GLOBAL_BACKUP_DIR}/*/wal" > /dev/null && command -v docker > /dev/null 2>&1; then
    "${SCRIPT_DIR}/pitr.sh" bundle --all || failures=$((failures + 1))
    "${SCRIPT_DIR}/pitr.sh" base --all || failures=$((failures + 1))
  fi

  if [ "${failures}" -gt 0 ]; then
    log_error "Backup run completed with ${failures} failure(s)."
    send_atlas_notification "FAILURE" "Shaida Batch Backup Failed" "Backup run completed with ${failures} failure(s) on host \`$(hostname)\`." || true
    record_scheduler_run_result "failure" || true
    exit 1
  fi
  record_scheduler_run_result "success" || true
  log_success "All registered application backups completed successfully."
  exit 0
fi

if [ -z "${APP_TARGET}" ]; then
  log_error "No application specified. Use --app=APP_NAME or set APP=APP_NAME (or use --all)."
  print_usage
  exit 2
fi

if ! validate_app_name "${APP_TARGET}"; then
  exit 1
fi

single_failed=false
if [ "${FILES_MODE}" != "only" ] && ! backup_single_app "${APP_TARGET}"; then
  single_failed=true
fi
if [ "${FILES_MODE}" != "skip" ] && ! backup_app_files "${APP_TARGET}"; then
  single_failed=true
fi
if [ "${FILES_MODE}" != "skip" ] && ! backup_app_settings "${APP_TARGET}"; then
  single_failed=true
fi

if [ "${single_failed}" = "false" ]; then
  record_scheduler_run_result "success" || true
else
  record_scheduler_run_result "failure" || true
  exit 1
fi
