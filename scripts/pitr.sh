#!/usr/bin/env bash
# ==============================================================================
# Shaida — Point-in-time recovery for PostgreSQL apps
# ==============================================================================
# Nightly dumps bring a database back to last night. A bad deploy at 14:05 or a
# DELETE without WHERE at 16:30 needs the minute before. This keeps PostgreSQL's
# change log (WAL) continuously, so a database can be brought back to any moment.
#
#   shaida pitr enable <app>       start capturing (a small companion container)
#   shaida pitr status [app]       capturing? from when to when can it restore?
#   shaida pitr base [app|--all]   a base copy (daily, from the backup timer)
#   shaida pitr bundle [app|--all] pack finished WAL for the offsite sync (hourly)
#   shaida pitr restore <app> --time="2026-12-15 14:04:00+01" [--keep]
#                                  recover into a THROWAWAY container, check it, and
#                                  save a dump of that moment; restore it for real with
#                                  shaida restore run <app> --file=<the dump>
#   shaida pitr disable <app>
#
# How: a container from the database's own image shares its network and runs
# pg_receivewal against 127.0.0.1, which the official image already allows. Nothing in
# the database is changed or restarted. No replication slot is used, so a stopped
# capture can never fill the database server's disk; a gap is reported instead.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"
[ -f "${SCRIPT_DIR}/lib/notify.sh" ] && source "${SCRIPT_DIR}/lib/notify.sh"

CMD="${1:-status}"
shift || true
APP="" TIME="" KEEP="false" ALL="false"
for arg in "$@"; do
  case "${arg}" in
    --time=*) TIME="${arg#*=}" ;;
    --keep) KEEP="true" ;;
    --all) ALL="true" ;;
    --app=*) APP="${arg#*=}" ;;
    -h|--help) sed -n 2,24p "$0"; exit 0 ;;
    -*) log_error "Unknown option ${arg}"; exit 2 ;;
    *) APP="${arg}" ;;
  esac
done
require_cmd docker

BASE_KEEP_DAYS="${ATLAS_PITR_DAYS:-7}"

pg_apps() {
  local a
  for a in $(list_registered_apps); do
    [ "$(get_app_property "${a}" "database.type")" = "postgres" ] && [ -d "${ATLAS_BACKUP_DIR}/${a}/wal" ] && echo "${a}"
  done
  return 0
}

# Sets DB, IMAGE, PGUSER_, PGPASS_ for an app; fails unless it is a running PostgreSQL.
load_app() {
  local app="$1"
  validate_app_name "${app}" || return 1
  [ "$(get_app_property "${app}" "database.type")" = "postgres" ] || { log_error "'${app}' has no PostgreSQL database in apps.yml; point-in-time recovery is for PostgreSQL."; return 1; }
  DB="$(get_app_property "${app}" "database.container")"
  [ "$(docker inspect --format '{{.State.Running}}' "${DB}" 2> /dev/null)" = "true" ] || { log_error "Database container ${DB} is not running."; return 1; }
  IMAGE="$(docker inspect --format '{{.Config.Image}}' "${DB}")"
  PGUSER_="$(docker exec "${DB}" printenv POSTGRES_USER 2> /dev/null || echo postgres)"
  PGPASS_="$(docker exec "${DB}" printenv POSTGRES_PASSWORD 2> /dev/null || true)"
  WAL_DIR="${ATLAS_BACKUP_DIR}/${app}/wal"
}

sql() { docker exec -i "${DB}" sh -c 'PGPASSWORD="${POSTGRES_PASSWORD:-}" psql -h 127.0.0.1 -U "$1" -d postgres -Atqc "$2"' _ "${PGUSER_}" "$1"; }

enable() {
  load_app "$1" || return 1
  local level
  level="$(sql "SHOW wal_level" 2> /dev/null || true)"
  case "${level}" in
    replica|logical) ;;
    *) log_error "wal_level is '${level:-unknown}' on ${DB}; it must be replica (the default since PostgreSQL 10). Set it in the container's command and restart it once."; return 1 ;;
  esac
  mkdir -p "${WAL_DIR}"
  chmod 700 "${WAL_DIR}"
  docker rm -f "shaida-wal-$1" > /dev/null 2>&1 || true
  docker run -d --name "shaida-wal-$1" --restart unless-stopped \
    --user "$(id -u):$(id -g)" --label shaida.pitr="$1" --network "container:${DB}" -v "${WAL_DIR}:/wal" -e PGPASSWORD="${PGPASS_}" \
    --entrypoint pg_receivewal "${IMAGE}" -h 127.0.0.1 -U "${PGUSER_}" -D /wal --status-interval=10 > /dev/null
  sleep 5
  if [ "$(docker inspect --format '{{.State.Running}}' "shaida-wal-$1" 2> /dev/null)" != "true" ]; then
    log_error "The capture container stopped: $(docker logs --tail 3 "shaida-wal-$1" 2>&1 | tr '\n' ' ')"
    return 1
  fi
  log_success "Capturing WAL for '$1' into ${WAL_DIR}."
  log_info "Taking the first base copy now; after that the backup timer takes one daily."
  base "$1"
}

base() {
  load_app "$1" || return 1
  local ts dir out
  ts="$(filename_timestamp)"
  dir="$(mktemp -d)"
  out="${ATLAS_BACKUP_DIR}/$1/$1-pitrbase-${ts}.tar.gz"
  chmod 777 "${dir}"
  if ! docker run --rm --user "$(id -u):$(id -g)" --network "container:${DB}" -v "${dir}:/out" -e PGPASSWORD="${PGPASS_}" --entrypoint pg_basebackup "${IMAGE}" \
      -h 127.0.0.1 -U "${PGUSER_}" -D /out/base -Ft -X fetch -c fast > "${dir}.log" 2>&1; then
    log_error "Base copy failed for '$1': $(tail -n 2 "${dir}.log" | tr '\n' ' ')"
    rm -rf "${dir}" "${dir}.log"
    return 1
  fi
  (umask 077 && tar -C "${dir}/base" -czf "${out}" .)
  sha256sum "${out}" > "${out}.sha256"
  rm -rf "${dir}" "${dir}.log"
  log_success "Base copy for '$1': $(basename "${out}")"
  # Keep ATLAS_PITR_DAYS of base copies (only those confirmed offsite are removed),
  # and the WAL bundles newer than the oldest base kept.
  local old
  while IFS= read -r -d '' old; do
    [ -f "${old}.synced" ] && rm -f "${old}" "${old}".*
  done < <(find "${ATLAS_BACKUP_DIR}/$1" -maxdepth 1 -name "$1-pitrbase-*.tar.gz" -mtime "+${BASE_KEEP_DAYS}" -print0)
  local oldest
  oldest="$(find "${ATLAS_BACKUP_DIR}/$1" -maxdepth 1 -name "$1-pitrbase-*.tar.gz" | sort | head -n 1)"
  if [ -n "${oldest}" ]; then
    while IFS= read -r -d '' old; do
      [ "$(basename "${old}" | sed "s/^$1-wal-//")" \< "$(basename "${oldest}" | sed "s/^$1-pitrbase-//")" ] && [ -f "${old}.synced" ] && rm -f "${old}" "${old}".*
    done < <(find "${ATLAS_BACKUP_DIR}/$1" -maxdepth 1 -name "$1-wal-*.tar.gz" -print0)
  fi
  return 0
}

# Finished WAL segments (24 hex digits, not .partial) go into one archive for the
# offsite sync, then leave the capture folder.
bundle() {
  local app="$1" wal="${ATLAS_BACKUP_DIR}/$1/wal" segs out
  [ -d "${wal}" ] || return 0
  segs="$(cd "${wal}" && ls 2> /dev/null | grep -E '^[0-9A-F]{24}$' || true)"
  [ -n "${segs}" ] || return 0
  out="${ATLAS_BACKUP_DIR}/${app}/${app}-wal-$(filename_timestamp).tar.gz"
  # shellcheck disable=SC2086
  (cd "${wal}" && umask 077 && tar -czf "${out}" ${segs})
  sha256sum "${out}" > "${out}.sha256"
  # shellcheck disable=SC2086
  (cd "${wal}" && rm -f ${segs})
  log_info "Bundled $(echo "${segs}" | wc -l | tr -d ' ') WAL segment(s) for '${app}': $(basename "${out}")"
}

status_json() {
  python3 -I - "${ATLAS_BACKUP_DIR}" "$@" << 'PY'
import glob, json, os, re, subprocess, sys, time
root, apps = sys.argv[1], sys.argv[2:]
out = {}
now = time.time()
for app in apps:
    wal = os.path.join(root, app, "wal")
    bases = sorted(glob.glob(os.path.join(root, app, f"{app}-pitrbase-*.tar.gz")))
    bundles = sorted(glob.glob(os.path.join(root, app, f"{app}-wal-*.tar.gz")))
    files = [os.path.join(wal, f) for f in os.listdir(wal)] if os.path.isdir(wal) else []
    newest = max([os.path.getmtime(f) for f in files + bundles] or [0])
    try:
        running = subprocess.run(["docker", "inspect", "--format", "{{.State.Running}}", f"shaida-wal-{app}"], capture_output=True, text=True, timeout=10).stdout.strip() == "true"
    except Exception:
        running = None
    stamp = lambda p: int(time.mktime(time.strptime(re.search(r"(\d{8}T\d{6})Z", p).group(1), "%Y%m%dT%H%M%S")) - time.timezone)
    out[app] = {
        "capturing": running,
        "earliest": stamp(bases[0]) if bases else None,
        "base_age_hours": round((now - os.path.getmtime(bases[-1])) / 3600, 1) if bases else None,
        "newest_wal_age_s": int(now - newest) if newest else None,
        "offsite_bundles": sum(os.path.exists(f"{b}.synced") for b in bundles),
    }
print(json.dumps(out))
PY
}

restore() {
  local app="$1"
  load_app "${app}" || return 1
  [ -n "${TIME}" ] || { log_error "Give the moment: --time=\"2026-12-15 14:04:00+01\" (with a time zone; +00 for UTC)."; return 1; }
  local target_epoch
  target_epoch="$(python3 -I -c 'import sys
from datetime import datetime
t = datetime.fromisoformat(sys.argv[1].replace(" ", "T", 1))
if t.tzinfo is None:
    raise SystemExit("give a time zone, e.g. +01 for Lagos")
print(int(t.timestamp()))' "${TIME}")" || { log_error "Could not read --time=${TIME}"; return 1; }
  [ "${target_epoch}" -le "$(date +%s)" ] || { log_error "That moment is in the future."; return 1; }

  # The newest base copy taken before the moment.
  local base="" b bts
  for b in $(find "${ATLAS_BACKUP_DIR}/${app}" -maxdepth 1 -name "${app}-pitrbase-*.tar.gz" | sort); do
    bts="$(basename "${b}" | sed -E 's/.*-([0-9]{8}T[0-9]{6})Z.*/\1/')"
    bts="$(python3 -I -c 'import sys,calendar,time; print(calendar.timegm(time.strptime(sys.argv[1], "%Y%m%dT%H%M%S")))' "${bts}")"
    [ "${bts}" -le "${target_epoch}" ] && base="${b}"
  done
  [ -n "${base}" ] || { log_error "No base copy from before ${TIME}. Point-in-time recovery reaches back to the oldest base copy."; return 1; }

  local work name pgdata uid
  work="$(mktemp -d)"
  mkdir -p "${work}/data" "${work}/wal"
  tar -xzf "${base}" -C "${work}/data"
  mkdir -p "${work}/data/pg_wal"
  tar -xzf "${work}/data/base.tar.gz" -C "${work}/data" && rm -f "${work}/data/base.tar.gz"
  [ -f "${work}/data/pg_wal.tar.gz" ] && tar -xzf "${work}/data/pg_wal.tar.gz" -C "${work}/data/pg_wal" && rm -f "${work}/data/pg_wal.tar.gz"
  [ -f "${work}/data/base.tar" ] && tar -xf "${work}/data/base.tar" -C "${work}/data" && rm -f "${work}/data/base.tar"
  [ -f "${work}/data/pg_wal.tar" ] && tar -xf "${work}/data/pg_wal.tar" -C "${work}/data/pg_wal" && rm -f "${work}/data/pg_wal.tar"
  for b in $(find "${ATLAS_BACKUP_DIR}/${app}" -maxdepth 1 -name "${app}-wal-*.tar.gz" | sort); do tar -xzf "${b}" -C "${work}/wal"; done
  # Segments still being written: the newest one ends in .partial.
  for b in "${WAL_DIR}"/*; do
    [ -f "${b}" ] || continue
    cp "${b}" "${work}/wal/$(basename "${b}" .partial)"
  done
  rm -f "${work}/data/postmaster.pid" "${work}/data/backup_manifest"
  touch "${work}/data/recovery.signal"
  cat >> "${work}/data/postgresql.auto.conf" << CONF
# Added by shaida pitr restore
restore_command = 'cp /pitr-wal/%f %p'
recovery_target_time = '$(python3 -I -c 'import sys,datetime; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S+00"))' "${target_epoch}")'
recovery_target_action = 'promote'
CONF
  pgdata="$(docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "${IMAGE}" | sed -n 's/^PGDATA=//p')"
  pgdata="${pgdata:-/var/lib/postgresql/data}"
  uid="$(docker run --rm --entrypoint id "${IMAGE}" -u postgres 2> /dev/null || echo 999)"
  docker run --rm -v "${work}:/w" --entrypoint sh "${IMAGE}" -c "chown -R ${uid}:${uid} /w/data /w/wal && chmod 700 /w/data" > /dev/null

  name="shaida-pitr-${app}-$(date +%s)"
  log_info "Recovering '${app}' to ${TIME} from $(basename "${base}") in a throwaway container..."
  docker run -d --name "${name}" -v "${work}/data:${pgdata}" -v "${work}/wal:/pitr-wal:ro" -e POSTGRES_PASSWORD=unused --label shaida.pitr-restore="${app}" "${IMAGE}" > /dev/null
  local i ready=false
  for i in $(seq 1 120); do
    if [ "$(docker exec "${name}" psql -U "${PGUSER_}" -d postgres -Atqc "SELECT NOT pg_is_in_recovery()" 2> /dev/null)" = "t" ]; then ready=true; break; fi
    [ "$(docker inspect --format '{{.State.Running}}' "${name}" 2> /dev/null)" = "true" ] || break
    sleep 2
  done
  if [ "${ready}" != "true" ]; then
    log_error "Recovery did not finish: $(docker logs --tail 5 "${name}" 2>&1 | tr '\n' ' ' | cut -c1-400)"
    [ "${KEEP}" = "true" ] || { docker rm -f "${name}" > /dev/null 2>&1; rm -rf "${work}"; }
    return 1
  fi

  local dbname out tables
  dbname="$(docker exec "${DB}" printenv POSTGRES_DB 2> /dev/null || echo "${PGUSER_}")"
  tables="$(docker exec "${name}" psql -U "${PGUSER_}" -d "${dbname}" -Atqc "SELECT count(*) FROM information_schema.tables WHERE table_schema NOT IN ('pg_catalog','information_schema')")"
  # Its own folder: a recovered dump is not a nightly backup and is not synced.
  mkdir -p "${ATLAS_BACKUP_DIR}/${app}/pitr-restores"
  out="${ATLAS_BACKUP_DIR}/${app}/pitr-restores/${app}-at-$(date -u -d "@${target_epoch}" +%Y%m%dT%H%M%SZ 2> /dev/null || date -u -r "${target_epoch}" +%Y%m%dT%H%M%SZ).sql.gz"
  (umask 077 && docker exec "${name}" pg_dump -U "${PGUSER_}" -d "${dbname}" --no-owner --clean --if-exists | gzip > "${out}")
  log_success "Recovered '${app}' as it was at ${TIME}: ${tables} tables. Dump of that moment: ${out}"
  log_info "Check it, then restore it for real: shaida restore run ${app} --file=${out} --target=production"
  if [ "${KEEP}" = "true" ]; then
    log_info "Recovered database left running in container ${name} (data in ${work}). Remove with: docker rm -f ${name} && rm -rf ${work}"
  else
    docker rm -f "${name}" > /dev/null 2>&1
    docker run --rm -v "${work}:/w" --entrypoint rm "${IMAGE}" -rf /w/data /w/wal > /dev/null 2>&1 || true
    rm -rf "${work}"
  fi
}

targets() {
  if [ "${ALL}" = "true" ] || [ -z "${APP}" ]; then pg_apps; else echo "${APP}"; fi
}

case "${CMD}" in
  enable) [ -n "${APP}" ] || { log_error "Usage: shaida pitr enable <app>"; exit 2; }; enable "${APP}" ;;
  disable)
    [ -n "${APP}" ] || { log_error "Usage: shaida pitr disable <app>"; exit 2; }
    docker rm -f "shaida-wal-${APP}" > /dev/null 2>&1 || true
    log_success "Stopped capturing WAL for '${APP}'. Existing base copies and WAL stay until they expire." ;;
  base)
    rc=0
    for a in $(targets); do
      # From the timer (--all): only when the newest base copy is over 20 hours old.
      if [ "${ALL}" = "true" ] && [ -n "$(find "${ATLAS_BACKUP_DIR}/${a}" -maxdepth 1 -name "${a}-pitrbase-*.tar.gz" -mmin -1200 2> /dev/null)" ]; then continue; fi
      base "${a}" || rc=1
    done
    exit "${rc}" ;;
  bundle) for a in $(targets); do bundle "${a}"; done ;;
  status)
    apps="$(targets | tr '\n' ' ')"
    [ -n "${apps// /}" ] || { log_info "Point-in-time recovery is not enabled for any app. Enable it: shaida pitr enable <app>"; exit 0; }
    # shellcheck disable=SC2086
    status_json ${apps} ;;
  restore) [ -n "${APP}" ] || { log_error "Usage: shaida pitr restore <app> --time=..."; exit 2; }; restore "${APP}" ;;
  *) sed -n 2,24p "$0"; exit 2 ;;
esac
