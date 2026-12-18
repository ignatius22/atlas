#!/usr/bin/env bash
# ==============================================================================
# Shaida — Free Backup Health Check
# ==============================================================================
# A read-only scan of one Linux server: are its databases backed up, is there a
# copy off the server, has anyone ever test-restored one, are the app settings
# and uploaded files covered, and is anything about to expire?
#
# It installs nothing and changes nothing. It writes one report (text + HTML)
# and sends nothing anywhere, except public lookups of each domain's
# certificate and registration (skip those with --offline).
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/ignatius22/atlas/master/scripts/scan.sh | sudo bash
#   sudo ./scripts/scan.sh [--offline] [--out=DIR] [--no-color]
#
# Exit codes: 0 scan finished (whatever the score), 2 bad arguments.
# ==============================================================================
set -uo pipefail
# Bash 5.2 treats "&" in ${var//pat/rep} as the matched text; the HTML escaping needs it literal.
shopt -u patsub_replacement 2>/dev/null || true

SCAN_VERSION="1.0.0"
# Tests point this at a fake filesystem; on a real server it is empty.
ROOT="${SHAIDA_SCAN_ROOT:-}"
NOW="${SHAIDA_SCAN_NOW:-$(date +%s)}"
OFFLINE=0
COLOR=1
OUT_DIR=""

usage() {
  cat <<'EOF'
Shaida free backup health check (read-only)

  sudo bash scan.sh [--offline] [--out=DIR] [--no-color]

  --offline    Skip certificate and domain-registration lookups (no network).
  --out=DIR    Where to write the report (default: current directory, else /tmp).
  --no-color   Plain terminal output.
EOF
}

for arg in "$@"; do
  case "${arg}" in
    --offline) OFFLINE=1 ;;
    --no-color) COLOR=0 ;;
    --out=*) OUT_DIR="${arg#--out=}" ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown option: %s\n\n' "${arg}" >&2; usage >&2; exit 2 ;;
  esac
done
[ -t 1 ] || COLOR=0

if [ "${COLOR}" -eq 1 ]; then
  C_BAD=$'\033[31m'; C_WARN=$'\033[33m'; C_GOOD=$'\033[32m'; C_DIM=$'\033[2m'; C_B=$'\033[1m'; C_0=$'\033[0m'
else
  C_BAD=""; C_WARN=""; C_GOOD=""; C_DIM=""; C_B=""; C_0=""
fi

have() { command -v "$1" >/dev/null 2>&1; }
plural() { if [ "$1" -eq 1 ]; then printf '%s %s' "$1" "$2"; else printf '%s %s' "$1" "$3"; fi; }
p() { printf '%s%s' "${ROOT}" "$1"; }

# ------------------------------------------------------------------------------
# Findings and score
# ------------------------------------------------------------------------------
F_LEVEL=(); F_AREA=(); F_TEXT=(); F_FIX=()
SCORE=0; SCORE_MAX=0

finding() { # level(bad|warn|good|info) area text [fix]
  F_LEVEL+=("$1"); F_AREA+=("$2"); F_TEXT+=("$3"); F_FIX+=("${4:-}")
}
points() { SCORE=$((SCORE + $1)); SCORE_MAX=$((SCORE_MAX + $2)); }

hours_ago() { echo $(( (NOW - ${1%.*}) / 3600 )); }
human_age() {
  local h="$1"
  if [ "${h}" -lt 1 ]; then echo "under an hour"
  elif [ "${h}" -lt 48 ]; then echo "${h} h"
  else echo "$((h / 24)) days"; fi
}

# ------------------------------------------------------------------------------
# 1. What runs here
# ------------------------------------------------------------------------------
IS_ROOT=0
[ "$(id -u)" -eq 0 ] && IS_ROOT=1
[ -n "${ROOT}" ] && IS_ROOT=1

DOCKER=0
if have docker && docker info >/dev/null 2>&1; then DOCKER=1; fi

DB_LIST=()      # "name|engine|where"
CACHE_LIST=()
CONTAINERS=""
if [ "${DOCKER}" -eq 1 ]; then
  CONTAINERS="$(docker ps -a --format '{{.Names}}|{{.Image}}|{{.Status}}' 2>/dev/null || true)"
  while IFS='|' read -r name image status; do
    [ -n "${name}" ] || continue
    case "${status}" in Up*) ;; *) continue ;; esac
    img="${image,,}"
    case "${img}" in
      *postgres*|*postgis*|*timescale*) DB_LIST+=("${name}|PostgreSQL|container") ;;
      *mysql*|*mariadb*|*percona*) DB_LIST+=("${name}|MySQL/MariaDB|container") ;;
      *mongo*) DB_LIST+=("${name}|MongoDB|container") ;;
      *redis*|*valkey*|*keydb*) CACHE_LIST+=("${name}") ;;
    esac
  done <<< "${CONTAINERS}"
fi
if have systemctl; then
  for svc in postgresql mysql mariadb mongod; do
    if systemctl is-active --quiet "${svc}" 2>/dev/null; then
      case "${svc}" in
        postgresql) DB_LIST+=("${svc}|PostgreSQL|host") ;;
        mongod) DB_LIST+=("${svc}|MongoDB|host") ;;
        *) DB_LIST+=("${svc}|MySQL/MariaDB|host") ;;
      esac
    fi
  done
fi

# ------------------------------------------------------------------------------
# 2. Backup jobs: cron, systemd timers and the scripts they call
# ------------------------------------------------------------------------------
JOB_FILES=()
for f in "$(p /etc/crontab)" "$(p /etc/cron.d)"/* "$(p /var/spool/cron/crontabs)"/* "$(p /var/spool/cron)"/* \
         "$(p /etc/cron.hourly)"/* "$(p /etc/cron.daily)"/* "$(p /etc/cron.weekly)"/* \
         "$(p /etc/systemd/system)"/*.service; do
  [ -f "${f}" ] && [ -r "${f}" ] && JOB_FILES+=("${f}")
done
JOBS=""
for f in "${JOB_FILES[@]}"; do
  JOBS+="$(grep -vE '^[[:space:]]*#' "${f}" 2>/dev/null)"$'\n'
done
# Follow scripts the jobs call (one level), since that is where the real work is.
CALLED=$(printf '%s' "${JOBS}" | grep -oE '/[A-Za-z0-9._/-]+\.(sh|bash|py)|/usr/local/bin/[A-Za-z0-9._-]+|/opt/[A-Za-z0-9._/-]+/(bin|scripts)/[A-Za-z0-9._-]+' | sort -u | head -40)
while IFS= read -r s; do
  [ -n "${s}" ] && [ -f "$(p "${s}")" ] && [ -r "$(p "${s}")" ] || continue
  JOBS+="$(grep -vE '^[[:space:]]*#' "$(p "${s}")" 2>/dev/null | head -400)"$'\n'
done <<< "${CALLED}"

SHAIDA=0; SHAIDA_OFFSITE=0; SHAIDA_DRILL=0
if [ -f "$(p /opt/atlas/.env)" ]; then
  SHAIDA=1
  grep -qE '^ATLAS_S3_BUCKET="?[^"[:space:]]+' "$(p /opt/atlas/.env)" 2>/dev/null && SHAIDA_OFFSITE=1
  [ -f "$(p /etc/systemd/system/atlas-drill.timer)" ] && SHAIDA_DRILL=1
fi

jobs_match() { printf '%s' "${JOBS}" | grep -qiE "$1"; }

HAS_JOB=0
jobs_match 'pg_dump|pg_dumpall|pg_basebackup|pgbackrest|wal-g|barman|mysqldump|mariadb-dump|mariabackup|xtrabackup|mongodump|restic|borg|duplicity|backup' && HAS_JOB=1
[ "${SHAIDA}" -eq 1 ] && HAS_JOB=1

OFFSITE=0
jobs_match 'rclone[[:space:]]+(copy|sync|move|copyto)|aws[[:space:]]+s3|s3cmd|restic|borg|duplicity|gsutil|azcopy|wal-g|pgbackrest|rsync[^|;]*[a-z0-9_.-]+:|scp[[:space:]]' && OFFSITE=1
if [ -f "$(p /root/.config/rclone/rclone.conf)" ] && grep -q '^\[' "$(p /root/.config/rclone/rclone.conf)" 2>/dev/null \
   && jobs_match 'rclone'; then OFFSITE=1; fi
[ "${SHAIDA_OFFSITE}" -eq 1 ] && OFFSITE=1

ENCRYPTED=0
jobs_match '(^|[[:space:]/])age[[:space:]]|gpg|openssl[[:space:]]+enc|restic|borg|duplicity' && ENCRYPTED=1
[ "${SHAIDA_OFFSITE}" -eq 1 ] && ENCRYPTED=1

RESTORE_TESTED=0
[ "${SHAIDA_DRILL}" -eq 1 ] && RESTORE_TESTED=2
if [ "${RESTORE_TESTED}" -eq 0 ] && jobs_match 'pg_restore|restore|drill|verify'; then RESTORE_TESTED=1; fi

SETTINGS_COVERED=0
jobs_match '\.env|tar[^|;]*(/var/www|/opt|/srv|/etc)|rsync[^|;]*(/var/www|/opt|/srv|/etc)|restic[^|;]*backup|borg[^|;]*create' && SETTINGS_COVERED=1

FILES_COVERED=0
jobs_match '/var/lib/docker/volumes|docker[^|;]*run[^|;]*-v[^|;]*tar|volume|uploads|restic[^|;]*backup|borg[^|;]*create' && FILES_COVERED=1
[ "${SHAIDA}" -eq 1 ] && grep -qE '^[[:space:]]*volumes:' "$(p /opt/atlas/config/apps.yml)" 2>/dev/null && FILES_COVERED=1

# Backup files on disk (skip code: migrations, seeds and init scripts are not backups).
NEWEST_TS=0; NEWEST_PATH=""; BACKUP_COUNT=0
SEARCH_DIRS=()
for d in /var/backups /backup /backups /srv /opt /root /home /var/lib/automysqlbackup /var/opt; do
  [ -d "$(p "${d}")" ] && SEARCH_DIRS+=("$(p "${d}")")
done
if [ "${#SEARCH_DIRS[@]}" -gt 0 ]; then
  while IFS=$'\t' read -r ts path; do
    [ -n "${path}" ] || continue
    lower="${path,,}"
    case "${lower}" in */migrations/*|*/migrate/*|*/seed*|*/initdb*|*/docker-entrypoint*|*/test*|*/fixtures/*|*/schema*|*/node_modules/*|*/.git/*) continue ;; esac
    base="${lower##*/}"
    if [[ ! "${lower}" =~ backup|dump|bak|snapshot ]] && [[ ! "${base}" =~ [0-9]{8} ]]; then continue; fi
    BACKUP_COUNT=$((BACKUP_COUNT + 1))
    if [ "${ts%.*}" -gt "${NEWEST_TS}" ]; then NEWEST_TS="${ts%.*}"; NEWEST_PATH="${path#"${ROOT}"}"; fi
  done < <(find "${SEARCH_DIRS[@]}" -maxdepth 5 -type f -size +0 \
             \( -iname '*.sql' -o -iname '*.sql.gz' -o -iname '*.sql.zst' -o -iname '*.sql.xz' -o -iname '*.dump' \
                -o -iname '*.sql.gz.age' -o -iname '*.sql.gz.gpg' -o -iname '*.dump.gz' -o -iname '*.archive' -o -iname '*.archive.gz' \
                -o -iname '*.bson.gz' -o -iname '*.xbstream' \) \
             -not -path '*/node_modules/*' -not -path '*/.git/*' -printf '%T@\t%p\n' 2>/dev/null)
fi

# ------------------------------------------------------------------------------
# 3. Settings files and app data that a database dump does not contain
# ------------------------------------------------------------------------------
ENV_FILES=()
for d in /var/www /opt /srv /home /root; do
  [ -d "$(p "${d}")" ] || continue
  while IFS= read -r f; do
    ENV_FILES+=("${f#"${ROOT}"}")
  done < <(find "$(p "${d}")" -maxdepth 4 -type f -name '.env*' \
             -not -name '*.example' -not -name '*.sample' -not -name '*.template' -not -name '*.dist' \
             -not -path '*/node_modules/*' -not -path '*/.git/*' 2>/dev/null | sort | head -50)
done

DATA_MOUNTS=()   # "container|what"
if [ "${DOCKER}" -eq 1 ]; then
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    cname="${line%% *}"; cname="${cname#/}"
    for m in ${line#* }; do
      typ="${m%%:*}"; rest="${m#*:}"; src="${rest%%:*}"; dst="${rest#*:}"
      case "${dst}" in
        /var/lib/postgresql*|/var/lib/mysql*|/data/db*|/data|/bitnami*|/var/lib/redis*|/etc/*|/run/*|/var/run/*|/tmp*|/sys*|/proc*|/dev*|/usr/*|/docker-entrypoint*|/config|/var/log*) continue ;;
      esac
      if [ "${typ}" = "volume" ]; then
        DATA_MOUNTS+=("${cname}|volume ${src} → ${dst}")
      elif [ "${typ}" = "bind" ] && [ -d "$(p "${src}")" ]; then
        DATA_MOUNTS+=("${cname}|folder ${src} → ${dst}")
      fi
    done
  done < <(docker ps -q 2>/dev/null | xargs -r docker inspect --format '{{.Name}}{{range .Mounts}} {{.Type}}:{{if .Name}}{{.Name}}{{else}}{{.Source}}{{end}}:{{.Destination}}{{end}}' 2>/dev/null)
fi

# ------------------------------------------------------------------------------
# 4. Server condition
# ------------------------------------------------------------------------------
DISK_PCT=$(df -P / 2>/dev/null | awk 'NR==2 {gsub("%","",$5); print $5}')
DISK_PCT="${DISK_PCT:-0}"

DEAD=()
if [ -n "${CONTAINERS}" ]; then
  while IFS='|' read -r name image status; do
    [ -n "${name}" ] || continue
    case "${status}" in Exited*|Dead*|Restarting*) ;; *) continue ;; esac
    case "${name,,}" in *migrat*|*init*|*setup*|*seed*|*certbot*|*cron*|*job*|*once*) continue ;; esac
    DEAD+=("${name} (${status})")
  done <<< "${CONTAINERS}"
fi

# ------------------------------------------------------------------------------
# 5. Domains: certificate and registration expiry
# ------------------------------------------------------------------------------
CONF_FILES=()
for f in "$(p /etc/nginx/nginx.conf)" "$(p /etc/nginx/sites-enabled)"/* "$(p /etc/nginx/conf.d)"/*.conf \
         "$(p /etc/caddy/Caddyfile)" "$(p /etc/caddy/sites)"/* "$(p /etc/apache2/sites-enabled)"/*; do
  [ -f "${f}" ] && CONF_FILES+=("${f}")
done
while IFS= read -r f; do CONF_FILES+=("${f}"); done < <(find "$(p /var/www)" "$(p /opt)" "$(p /srv)" -maxdepth 5 -type f \
  \( -name 'nginx*.conf' -o -name 'Caddyfile' -o -path '*nginx*/*.conf' \) -not -path '*/node_modules/*' 2>/dev/null | head -30)

DOMAINS=()
if [ "${#CONF_FILES[@]}" -gt 0 ]; then
  mapfile -t DOMAINS < <(
    {
      grep -hoE '^[[:space:]]*server_name[^;]+' "${CONF_FILES[@]}" 2>/dev/null | sed -E 's/^[[:space:]]*server_name//' | tr ' \t' '\n\n'
      grep -hoE '^[[:space:]]*ServerName[[:space:]]+[^[:space:]]+' "${CONF_FILES[@]}" 2>/dev/null | awk '{print $2}'
      grep -hE '^[a-zA-Z0-9.*-]+\.[a-zA-Z]{2,}([[:space:]]*,[[:space:]]*[a-zA-Z0-9.*-]+\.[a-zA-Z]{2,})*[[:space:]]*\{' "${CONF_FILES[@]}" 2>/dev/null | tr -d '{' | tr ',' '\n'
    } | tr -d ' \t' | grep -E '^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)*\.[a-zA-Z]{2,}$' | tr 'A-Z' 'a-z' | sort -u | head -30
  )
fi

registrable() { # crude: example.com, example.com.ng, example.co.uk
  local d="$1" n
  n=$(awk -F. '{print NF}' <<< "${d}")
  if [ "${n}" -ge 3 ] && [[ "${d}" =~ \.(com|co|org|net|gov|edu|ac|sch|ltd|plc|mil|name|mobi)\.[a-z]{2}$ ]]; then
    awk -F. '{print $(NF-2)"."$(NF-1)"."$NF}' <<< "${d}"
  else
    awk -F. '{print $(NF-1)"."$NF}' <<< "${d}"
  fi
}
days_until() { # date string -> days (empty if unparseable)
  local t; t=$(date -d "$1" +%s 2>/dev/null) || return 0
  echo $(( (t - NOW) / 86400 ))
}

CERT_ROWS=(); DOMAIN_ROWS=(); UNRESOLVED=()
if [ "${OFFLINE}" -eq 0 ] && [ "${#DOMAINS[@]}" -gt 0 ]; then
  # A domain that resolves nowhere (expired, or its nameservers were removed) takes the site down.
  if have getent; then
    for d in "${DOMAINS[@]}"; do
      getent ahosts "${d}" >/dev/null 2>&1 || UNRESOLVED+=("${d}")
    done
  fi
  if have openssl; then
    for d in "${DOMAINS[@]}"; do
      end=$(echo | timeout 8 openssl s_client -connect "${d}:443" -servername "${d}" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
      if [ -n "${end}" ]; then CERT_ROWS+=("${d}|$(days_until "${end}")"); else CERT_ROWS+=("${d}|"); fi
    done
  fi
  if have curl; then
    mapfile -t REGS < <(for d in "${DOMAINS[@]}"; do registrable "${d}"; done | sort -u)
    for r in "${REGS[@]}"; do
      json=$(curl -fsSL -m 12 -H 'Accept: application/rdap+json' "https://rdap.org/domain/${r}" 2>/dev/null || true)
      exp=$(printf '%s' "${json}" | tr '{' '\n' | grep -i '"eventAction" *: *"expiration"' | grep -oE '"eventDate" *: *"[^"]+"' | head -1 | sed -E 's/.*"([^"]+)"$/\1/')
      if [ -n "${exp}" ]; then DOMAIN_ROWS+=("${r}|$(days_until "${exp}")")
      elif [ -n "${json}" ]; then DOMAIN_ROWS+=("${r}|?")
      else DOMAIN_ROWS+=("${r}|")
      fi
    done
  fi
fi

# ------------------------------------------------------------------------------
# 6. Judge it
# ------------------------------------------------------------------------------
DB_COUNT=${#DB_LIST[@]}

# Recent backup (25)
if [ "${DB_COUNT}" -eq 0 ] && [ "${BACKUP_COUNT}" -eq 0 ]; then
  finding info "Backups" "No running databases found on this server, so there was nothing to check for database backups."
elif [ "${NEWEST_TS}" -gt 0 ]; then
  age=$(hours_ago "${NEWEST_TS}")
  if [ "${age}" -le 26 ]; then
    points 25 25; finding good "Backups" "Newest database backup is $(human_age "${age}") old (${NEWEST_PATH})."
  elif [ "${age}" -le 168 ]; then
    points 12 25; finding warn "Backups" "Newest database backup is $(human_age "${age}") old. Anything since then would be lost." "Back up at least daily, ideally every few hours."
  else
    points 4 25; finding bad "Backups" "Newest database backup is $(human_age "${age}") old. Backups seem to have stopped." "Find out why the backup job stopped and fix it today."
  fi
else
  points 0 25
  if [ "${HAS_JOB}" -eq 1 ]; then
    finding bad "Backups" "A backup job seems to be scheduled, but no backup files were found on this server." "Check the job actually produces backups, and where they go."
  else
    finding bad "Backups" "No database backups found and no backup job scheduled. If this server dies, its data is gone." "Set up automatic database backups today."
  fi
fi

# Offsite (20) + encrypted (5)
if [ "${OFFSITE}" -eq 1 ]; then
  points 20 20; finding good "Offsite" "Backups are copied off this server."
  if [ "${ENCRYPTED}" -eq 1 ]; then
    points 5 5; finding good "Offsite" "Offsite copies are encrypted."
  else
    points 0 5; finding warn "Offsite" "Offsite copies do not appear to be encrypted. Anyone with the bucket key can read the data." "Encrypt backups before they leave the server."
  fi
else
  points 0 25
  finding bad "Offsite" "No copy of the backups leaves this server. If the server is hacked, deleted or the hosting is suspended, the backups go with it." "Copy every backup to separate storage (another provider or region)."
fi

# Restore tested (20)
case "${RESTORE_TESTED}" in
  2) points 20 20; finding good "Restore tests" "Backups are restored and checked automatically on a schedule." ;;
  1) points 8 20; finding warn "Restore tests" "Something mentions restores, but there is no sign of a scheduled test that restores a backup and checks the data." "Test-restore a backup regularly, not only when disaster strikes." ;;
  *) points 0 20; finding bad "Restore tests" "No sign that any backup has ever been test-restored. Untested backups often turn out to be empty, partial or unreadable." "Restore a backup into a throwaway database and compare it with production." ;;
esac

# Settings (10)
if [ "${#ENV_FILES[@]}" -eq 0 ]; then
  points 10 10; finding info "Settings" "No app settings files (.env) found in the usual places."
elif [ "${SETTINGS_COVERED}" -eq 1 ]; then
  points 10 10; finding good "Settings" "$(plural "${#ENV_FILES[@]}" "app settings file" "app settings files") found, and a backup job appears to include them."
else
  points 0 10
  finding bad "Settings" "Found $(plural "${#ENV_FILES[@]}" "app settings file" "app settings files") (.env) with API keys, payment keys and passwords, and no backup includes them. Rebuilding without them means re-creating every key by hand." "Back up settings files (encrypted) alongside the databases."
fi

# App files (10)
if [ "${#DATA_MOUNTS[@]}" -eq 0 ]; then
  points 10 10; finding info "Files" "No app data folders or volumes found besides databases."
elif [ "${FILES_COVERED}" -eq 1 ]; then
  points 10 10; finding good "Files" "$(plural "${#DATA_MOUNTS[@]}" "app data folder or volume" "app data folders or volumes") found, and a backup job appears to cover files."
else
  points 0 10
  finding bad "Files" "Found $(plural "${#DATA_MOUNTS[@]}" "app data folder or volume" "app data folders or volumes") (uploads, media, documents) that no backup includes. A database dump does not contain them." "Back up uploaded files and app volumes too."
fi

# Disk (5)
if [ "${DISK_PCT}" -lt 80 ]; then points 5 5; finding good "Server" "Disk is ${DISK_PCT}% full."
elif [ "${DISK_PCT}" -lt 90 ]; then points 2 5; finding warn "Server" "Disk is ${DISK_PCT}% full. Backups and the app fail when it fills up." "Free space or grow the disk soon."
else points 0 5; finding bad "Server" "Disk is ${DISK_PCT}% full. Backups and the app are about to fail." "Free space or grow the disk today."
fi

# Dead containers (5)
if [ "${DOCKER}" -eq 1 ]; then
  if [ "${#DEAD[@]}" -eq 0 ]; then points 5 5; finding good "Server" "No stopped or crashing app containers."
  else
    points 0 5
    dead_list="$(printf '%s; ' "${DEAD[@]:0:5}")"
    finding warn "Server" "$(plural "${#DEAD[@]}" "app container is" "app containers are") stopped or restarting: ${dead_list%; }." "Check whether these sites or services are meant to be down."
  fi
fi

# Expiry (not scored: a lapse takes the site down but is not a backup problem)
for row in "${CERT_ROWS[@]+"${CERT_ROWS[@]}"}"; do
  d="${row%%|*}"; left="${row#*|}"
  [ -n "${left}" ] || continue
  if [ "${left}" -lt 0 ]; then finding bad "Expiry" "HTTPS certificate for ${d} has expired." "Renew it now; visitors see a security warning."
  elif [ "${left}" -lt 14 ]; then finding bad "Expiry" "HTTPS certificate for ${d} expires in ${left} days." "Check automatic renewal is working."
  elif [ "${left}" -lt 30 ]; then finding warn "Expiry" "HTTPS certificate for ${d} expires in ${left} days." "Check automatic renewal is working."
  fi
done
for d in "${UNRESOLVED[@]+"${UNRESOLVED[@]}"}"; do
  finding bad "Expiry" "${d} does not resolve to any address, so visitors cannot reach it. Its registration may have lapsed or its DNS records were removed." "Check the domain's registration and nameservers at the registrar."
done
for row in "${DOMAIN_ROWS[@]+"${DOMAIN_ROWS[@]}"}"; do
  d="${row%%|*}"; left="${row#*|}"
  case "${left}" in ""|"?") continue ;; esac
  if [ "${left}" -lt 0 ]; then finding bad "Expiry" "Domain ${d} registration has expired." "Renew it immediately, before someone else registers it."
  elif [ "${left}" -lt 30 ]; then finding bad "Expiry" "Domain ${d} expires in ${left} days." "Renew it now or turn on auto-renew."
  elif [ "${left}" -lt 60 ]; then finding warn "Expiry" "Domain ${d} expires in ${left} days." "Turn on auto-renew."
  fi
done
if [ "${OFFLINE}" -eq 0 ] && [ "${#DOMAINS[@]}" -gt 0 ]; then
  finding info "Expiry" "Checked ${#DOMAINS[@]} domain(s) for certificate and registration expiry."
fi

[ "${IS_ROOT}" -eq 0 ] && finding info "Scan" "Run with sudo for a complete scan: crontabs, Docker and some folders need root."

SCORE_PCT=0
[ "${SCORE_MAX}" -gt 0 ] && SCORE_PCT=$(( SCORE * 100 / SCORE_MAX ))
# Untested backups are a hope, not a plan: without scheduled restore tests the
# grade stops at "At risk", whatever else is in place.
if [ "${SCORE_PCT}" -ge 80 ] && [ "${RESTORE_TESTED}" -eq 2 ]; then GRADE="Good"; GRADE_C="${C_GOOD}"
elif [ "${SCORE_PCT}" -ge 50 ]; then GRADE="At risk"; GRADE_C="${C_WARN}"
else GRADE="Critical"; GRADE_C="${C_BAD}"; fi

HOST="$(hostname 2>/dev/null || echo server)"
WHEN="$(date -u -d "@${NOW}" '+%Y-%m-%d %H:%M UTC' 2>/dev/null || date -u '+%Y-%m-%d %H:%M UTC')"

# ------------------------------------------------------------------------------
# 7. Report
# ------------------------------------------------------------------------------
icon() { case "$1" in bad) printf '✗' ;; warn) printf '!' ;; good) printf '✓' ;; *) printf '·' ;; esac; }
col() { case "$1" in bad) printf '%s' "${C_BAD}" ;; warn) printf '%s' "${C_WARN}" ;; good) printf '%s' "${C_GOOD}" ;; *) printf '%s' "${C_DIM}" ;; esac; }

TEXT=""
add() { TEXT+="$1"$'\n'; }
add "SHAIDA BACKUP HEALTH CHECK  ${HOST}  ${WHEN}"
add ""
add "Backup readiness: ${SCORE_PCT}/100 (${GRADE})"
add "Databases: ${DB_COUNT}  ·  Settings files: ${#ENV_FILES[@]}  ·  App data folders: ${#DATA_MOUNTS[@]}  ·  Domains: ${#DOMAINS[@]}"
add ""
FIX_N=0
for lvl in bad warn; do
  for i in "${!F_LEVEL[@]}"; do
    [ "${F_LEVEL[$i]}" = "${lvl}" ] && [ -n "${F_FIX[$i]}" ] || continue
    [ "${FIX_N}" -eq 0 ] && add "Fix first:"
    FIX_N=$((FIX_N + 1)); add "  ${FIX_N}. ${F_FIX[$i]}"
  done
done
[ "${FIX_N}" -gt 0 ] && add ""
for i in "${!F_LEVEL[@]}"; do add "$(icon "${F_LEVEL[$i]}") ${F_AREA[$i]}: ${F_TEXT[$i]}"; done
add ""
if [ "${DB_COUNT}" -gt 0 ]; then
  add "Databases found:"; for d in "${DB_LIST[@]}"; do IFS='|' read -r n e w <<< "${d}"; add "  - ${n} (${e}, ${w})"; done
fi
if [ "${#ENV_FILES[@]}" -gt 0 ]; then add "Settings files found:"; for f in "${ENV_FILES[@]:0:15}"; do add "  - ${f}"; done; fi
if [ "${#DATA_MOUNTS[@]}" -gt 0 ]; then add "App data folders/volumes:"; for m in "${DATA_MOUNTS[@]:0:15}"; do add "  - ${m%%|*}: ${m#*|}"; done; fi
add ""
add "Read-only scan by Shaida ${SCAN_VERSION}. Nothing on this server was changed and nothing was sent anywhere$( [ "${OFFLINE}" -eq 0 ] && printf ' except public certificate and domain-registration lookups' )."
add "Shaida backs up, restore-tests and watches servers like this one: https://shaida.codecraftie.com"

# Terminal
printf '\n%sShaida backup health check%s  %s%s · %s%s\n\n' "${C_B}" "${C_0}" "${C_DIM}" "${HOST}" "${WHEN}" "${C_0}"
printf '  Backup readiness  %s%s%s/100  %s%s%s\n\n' "${C_B}${GRADE_C}" "${SCORE_PCT}" "${C_0}" "${GRADE_C}" "${GRADE}" "${C_0}"
for i in "${!F_LEVEL[@]}"; do
  printf '  %s%s%s %-13s %s\n' "$(col "${F_LEVEL[$i]}")" "$(icon "${F_LEVEL[$i]}")" "${C_0}" "${F_AREA[$i]}" "${F_TEXT[$i]}"
done

# Files
if [ -z "${OUT_DIR}" ]; then
  if [ -w "$(pwd)" ]; then OUT_DIR="$(pwd)"; else OUT_DIR="/tmp"; fi
fi
STAMP="$(date -u -d "@${NOW}" +%Y%m%d-%H%M 2>/dev/null || date -u +%Y%m%d-%H%M)"
SAFE_HOST="$(printf '%s' "${HOST}" | tr -c 'A-Za-z0-9._-' '_')"
TXT_OUT="${OUT_DIR}/shaida-scan-${SAFE_HOST}-${STAMP}.txt"
HTML_OUT="${OUT_DIR}/shaida-scan-${SAFE_HOST}-${STAMP}.html"

esc() { local s="$1"; s="${s//&/&amp;}"; s="${s//</&lt;}"; s="${s//>/&gt;}"; s="${s//\"/&quot;}"; printf '%s' "${s}"; }

write_html() {
  local i lvl
  cat <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Backup health check: $(esc "${HOST}")</title>
<style>
  :root {
    --ink: #14181f; --muted: #5b6472; --line: #e3e6ea; --paper: #ffffff; --wash: #f5f6f8;
    --bad: #b42318; --bad-wash: #fdecea; --warn: #9a6700; --warn-wash: #fff6e0;
    --good: #1a7f37; --good-wash: #e8f5ec; --seal: #2f5bd3;
    --sp-1: 4px; --sp-2: 8px; --sp-3: 12px; --sp-4: 16px; --sp-5: 24px; --sp-6: 40px;
    --fs-sm: 13px; --fs-md: 15px; --fs-lg: 20px; --fs-xl: 56px; --r: 10px; --w: 760px;
  }
  * { box-sizing: border-box; }
  body { margin: 0; background: var(--wash); color: var(--ink); font: var(--fs-md)/1.5 -apple-system, "Segoe UI", Roboto, sans-serif; }
  main { max-width: var(--w); margin: 0 auto; padding: var(--sp-6) var(--sp-4); }
  .brand { font-weight: 800; letter-spacing: .08em; }
  .brand b { color: var(--seal); }
  .meta { color: var(--muted); font-size: var(--fs-sm); }
  .card { background: var(--paper); border: 1px solid var(--line); border-radius: var(--r); padding: var(--sp-5); margin-top: var(--sp-4); }
  .score { display: flex; align-items: baseline; gap: var(--sp-3); }
  .score .n { font-size: var(--fs-xl); font-weight: 800; line-height: 1; }
  .grade-Critical .n, .grade-Critical .g { color: var(--bad); }
  .grade-At-risk .n, .grade-At-risk .g { color: var(--warn); }
  .grade-Good .n, .grade-Good .g { color: var(--good); }
  .g { font-size: var(--fs-lg); font-weight: 700; }
  h2 { font-size: var(--fs-lg); margin: 0 0 var(--sp-3); }
  ol { margin: 0; padding-left: var(--sp-5); }
  li + li { margin-top: var(--sp-1); }
  .f { display: grid; grid-template-columns: 28px 120px 1fr; gap: var(--sp-2); padding: var(--sp-2) 0; border-top: 1px solid var(--line); }
  .f:first-of-type { border-top: 0; }
  .i { font-weight: 800; text-align: center; border-radius: 6px; align-self: start; line-height: 28px; height: 28px; }
  .bad .i { color: var(--bad); background: var(--bad-wash); }
  .warn .i { color: var(--warn); background: var(--warn-wash); }
  .good .i { color: var(--good); background: var(--good-wash); }
  .info .i { color: var(--muted); }
  .a { color: var(--muted); font-size: var(--fs-sm); }
  ul.plain { margin: 0; padding-left: var(--sp-4); color: var(--muted); font-size: var(--fs-sm); }
  footer { margin-top: var(--sp-5); color: var(--muted); font-size: var(--fs-sm); }
  a { color: var(--seal); }
  @media (max-width: 560px) { .f { grid-template-columns: 28px 1fr; } .a { grid-column: 2; } }
  @media print { body { background: var(--paper); } .card { break-inside: avoid; } }
</style>
</head>
<body>
<main>
  <div class="brand">SHAIDA<b>.</b></div>
  <div class="meta">Backup health check · $(esc "${HOST}") · $(esc "${WHEN}")</div>

  <section class="card grade-${GRADE// /-}">
    <div class="score"><span class="n">${SCORE_PCT}</span><span class="g">/100 · $(esc "${GRADE}")</span></div>
    <p class="meta">Backup readiness. Databases: ${DB_COUNT} · settings files: ${#ENV_FILES[@]} · app data folders: ${#DATA_MOUNTS[@]} · domains: ${#DOMAINS[@]}</p>
  </section>
EOF
  if [ "${FIX_N}" -gt 0 ]; then
    printf '  <section class="card">\n    <h2>Fix first</h2>\n    <ol>\n'
    for lvl in bad warn; do
      for i in "${!F_LEVEL[@]}"; do
        [ "${F_LEVEL[$i]}" = "${lvl}" ] && [ -n "${F_FIX[$i]}" ] && printf '      <li>%s</li>\n' "$(esc "${F_FIX[$i]}")"
      done
    done
    printf '    </ol>\n  </section>\n'
  fi
  printf '  <section class="card">\n    <h2>What we found</h2>\n'
  for i in "${!F_LEVEL[@]}"; do
    printf '    <div class="f %s"><span class="i">%s</span><span class="a">%s</span><span>%s</span></div>\n' \
      "${F_LEVEL[$i]}" "$(icon "${F_LEVEL[$i]}")" "$(esc "${F_AREA[$i]}")" "$(esc "${F_TEXT[$i]}")"
  done
  printf '  </section>\n'
  if [ "${DB_COUNT}" -gt 0 ] || [ "${#ENV_FILES[@]}" -gt 0 ] || [ "${#DATA_MOUNTS[@]}" -gt 0 ]; then
    printf '  <section class="card">\n    <h2>On this server</h2>\n    <ul class="plain">\n'
    for d in "${DB_LIST[@]+"${DB_LIST[@]}"}"; do IFS='|' read -r n e w <<< "${d}"; printf '      <li>Database %s (%s, %s)</li>\n' "$(esc "${n}")" "$(esc "${e}")" "$(esc "${w}")"; done
    for f in "${ENV_FILES[@]:0:15}"; do printf '      <li>Settings file %s</li>\n' "$(esc "${f}")"; done
    for m in "${DATA_MOUNTS[@]:0:15}"; do printf '      <li>%s: %s</li>\n' "$(esc "${m%%|*}")" "$(esc "${m#*|}")"; done
    printf '    </ul>\n  </section>\n'
  fi
  cat <<EOF
  <footer>
    <p>Read-only scan by Shaida ${SCAN_VERSION}. Nothing on the server was changed and nothing was sent anywhere$( [ "${OFFLINE}" -eq 0 ] && printf ' except public certificate and domain-registration lookups' ).</p>
    <p>Shaida backs up, restore-tests and watches servers like this one, and sends you monthly proof. <a href="https://shaida.codecraftie.com">shaida.codecraftie.com</a></p>
  </footer>
</main>
</body>
</html>
EOF
}

if ( umask 077; printf '%s' "${TEXT}" > "${TXT_OUT}" && write_html > "${HTML_OUT}" ) 2>/dev/null; then
  printf '\n  Report: %s\n          %s\n\n' "${HTML_OUT}" "${TXT_OUT}"
else
  printf '\n  Could not write the report to %s (use --out=DIR).\n\n' "${OUT_DIR}"
fi
exit 0
