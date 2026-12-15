#!/usr/bin/env bash
# ==============================================================================
# Shaida Test Suite — Point-in-time recovery (PostgreSQL), end to end with Docker
# ==============================================================================
# Writes rows at three moments, recovers to the moment between the second and third,
# and checks exactly the first two are there. Skips without Docker.
set -Eeuo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATLAS_ROOT="$(cd "${TEST_DIR}/.." && pwd)"
printf "\n\033[1m=== Point-in-time Recovery Tests ===\033[0m\n"
PG_IMAGE="postgres:${PG_VERSION:-16}-alpine"
if ! docker info > /dev/null 2>&1; then printf "  \033[33m⚠ SKIP\033[0m: Docker not reachable\n"; exit 0; fi
docker pull -q "${PG_IMAGE}" > /dev/null 2>&1 || { printf "  \033[33m⚠ SKIP\033[0m: could not pull %s\n" "${PG_IMAGE}"; exit 0; }

APP="pitrtest"
DB="shaida_pitr_db_$$"
WORK="$(mktemp -d "${HOME}/.shaida-pitr-test.XXXXXX")"
cleanup() {
  docker rm -f "${DB}" "shaida-wal-${APP}" > /dev/null 2>&1 || true
  docker ps -aq --filter label=shaida.pitr-restore="${APP}" | xargs -r docker rm -f > /dev/null 2>&1 || true
  docker run --rm -v "${WORK}:/w" --entrypoint rm "${PG_IMAGE}" -rf /w/backups > /dev/null 2>&1 || true
  rm -rf "${WORK}"
}
trap cleanup EXIT
export ATLAS_BACKUP_DIR="${WORK}/backups" ATLAS_CONFIG_FILE="${WORK}/apps.yml" ATLAS_LOCK_DIR="${WORK}" NO_COLOR=1
mkdir -p "${ATLAS_BACKUP_DIR}"
cat > "${ATLAS_CONFIG_FILE}" << YML
apps:
  ${APP}:
    database:
      type: "postgres"
      container: "${DB}"
      name: "shop"
      user: "app"
YML
docker run -d --name "${DB}" -e POSTGRES_USER=app -e POSTGRES_PASSWORD=pw -e POSTGRES_DB=shop "${PG_IMAGE}" > /dev/null
for _ in $(seq 1 60); do docker exec "${DB}" pg_isready -U app -d shop > /dev/null 2>&1 && break; sleep 1; done
sleep 2
q() { docker exec "${DB}" psql -U app -d shop -Atqc "$1"; }
q "CREATE TABLE orders (id int, note text)"

P="${ATLAS_ROOT}/scripts/pitr.sh"
FAILED=0
ok() { printf "  \033[32m✓ PASS\033[0m: %s\n" "$1"; }
bad() { printf "  \033[31m✗ FAIL\033[0m: %s\n" "$1"; FAILED=$((FAILED + 1)); }

if "${P}" enable "${APP}" > "${WORK}/enable.log" 2>&1; then ok "capture enabled and a base copy taken, without touching the database"
else bad "enable: $(tail -4 "${WORK}/enable.log")"; exit 1; fi

q "INSERT INTO orders VALUES (1, 'before')"
q "INSERT INTO orders VALUES (2, 'before')"
q "SELECT pg_switch_wal()" > /dev/null
sleep 3
MOMENT="$(date -u '+%Y-%m-%d %H:%M:%S+00')"
sleep 3
q "DELETE FROM orders"                 # the mistake
q "INSERT INTO orders VALUES (3, 'after')"
q "SELECT pg_switch_wal()" > /dev/null
sleep 6

"${P}" bundle "${APP}" > "${WORK}/bundle.log" 2>&1 || true
ls "${ATLAS_BACKUP_DIR}/${APP}"/${APP}-wal-*.tar.gz > /dev/null 2>&1 && ok "finished WAL is bundled for the offsite sync" || bad "no WAL bundle: $(tail -3 "${WORK}/bundle.log")"

st="$("${P}" status "${APP}" 2> /dev/null | tail -n 1)"
python3 -c 'import json,sys; d=json.loads(sys.argv[1])[sys.argv[2]]; assert d["capturing"] and d["earliest"], d' "${st}" "${APP}" && ok "status: capturing, with the earliest moment it can restore" || bad "status: ${st}"

if "${P}" restore "${APP}" --time="${MOMENT}" > "${WORK}/restore.log" 2>&1; then
  dump="$(ls "${ATLAS_BACKUP_DIR}/${APP}/pitr-restores/"*.sql.gz | head -n 1)"
  if gzip -dc "${dump}" | grep -q "^1	before" && gzip -dc "${dump}" | grep -q "^2	before" && ! gzip -dc "${dump}" | grep -q "after"; then
    ok "recovered to the moment before the DELETE: rows 1 and 2, not 3"
  else
    bad "recovered data wrong: $(gzip -dc "${dump}" | grep -A4 'COPY public.orders')"
  fi
else
  bad "restore: $(tail -5 "${WORK}/restore.log")"
fi
[ "$(q "SELECT count(*) FROM orders")" = "1" ] && ok "the live database was not touched" || bad "live database changed"

[ "${FAILED}" -eq 0 ]
