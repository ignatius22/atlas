#!/usr/bin/env bash
# ==============================================================================
# Shaida Test Suite — Free Backup Health Check (scripts/scan.sh)
# ==============================================================================
# Runs the scan against two fake servers (a fake filesystem plus stand-in
# docker, df and systemctl commands): one neglected, one well run.
set -Eeuo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATLAS_ROOT="$(cd "${TEST_DIR}/.." && pwd)"
SCAN="${ATLAS_ROOT}/scripts/scan.sh"

PASSED=0
FAILED=0
ok() { printf '  \033[32m✓ PASS\033[0m: %s\n' "$1"; PASSED=$((PASSED + 1)); }
no() { printf '  \033[31m✗ FAIL\033[0m: %s\n' "$1"; FAILED=$((FAILED + 1)); }
has() { if grep -qF -- "$2" <<< "$1"; then ok "$3"; else no "$3 (missing: $2)"; fi; }
hasnt() { if grep -qF -- "$2" <<< "$1"; then no "$3 (unexpected: $2)"; else ok "$3"; fi; }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
NOW=1765630800   # 2025-12-13 13:00 UTC, fixed so ages are predictable

printf '\n\033[1m=== Running Shaida Free Health Check Tests ===\033[0m\n'

# --- arguments ---------------------------------------------------------------
if "${SCAN}" --help >/dev/null 2>&1; then ok "--help exits 0"; else no "--help exits 0"; fi
set +e; "${SCAN}" --bogus >/dev/null 2>&1; code=$?; set -e
if [ "${code}" -eq 2 ]; then ok "unknown option exits 2"; else no "unknown option exits 2 (got ${code})"; fi

# --- stand-in commands ---------------------------------------------------------
make_bin() { # dir disk_pct containers_file mounts_file
  local bin="$1"; mkdir -p "${bin}"
  cat > "${bin}/docker" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "info "*) exit 0 ;;
  "ps -a") cat "$3" ;;
  "ps -q") awk -F'|' '\$3 ~ /^Up/ {print \$1}' "$3" ;;
  "inspect "*) cat "$4" ;;
  *) exit 0 ;;
esac
EOF
  cat > "${bin}/df" <<EOF
#!/usr/bin/env bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/sda1 100 $2 1 $2%% /\n'
EOF
  cat > "${bin}/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 3
EOF
  chmod +x "${bin}"/*
}

run_scan() { # root bin
  SHAIDA_SCAN_ROOT="$1" SHAIDA_SCAN_NOW="${NOW}" PATH="$2:${PATH}" "${SCAN}" --offline --no-color --out="$1/out" 2>&1
}

# --- 1. A neglected server ------------------------------------------------------
R1="${WORK}/bare"; mkdir -p "${R1}/out" "${R1}/var/www/shop/db/migrations" "${R1}/var/www/shop/uploads"
printf 'DB_PASSWORD=x\nPAYSTACK_SECRET_KEY=y\n' > "${R1}/var/www/shop/.env"
printf 'EXAMPLE=1\n' > "${R1}/var/www/shop/.env.example"
printf 'create table orders (id int);\n' > "${R1}/var/www/shop/db/migrations/20240101_orders.sql"
printf 'shop-db|postgres:16-alpine|Up 3 weeks\nshop-web|shop:latest|Up 3 weeks\nold-site|blog:1|Exited (0) 7 weeks ago\nshop-migrate|shop:latest|Exited (0) 3 weeks ago\n' > "${WORK}/c1"
printf '/shop-db volume:shop_pgdata:/var/lib/postgresql/data\n/shop-web volume:shop_uploads:/app/uploads bind:/var/www/shop/.env:/app/.env\n' > "${WORK}/m1"
make_bin "${WORK}/bin1" 92 "${WORK}/c1" "${WORK}/m1"

out1="$(run_scan "${R1}" "${WORK}/bin1")"
has "${out1}" "Critical" "neglected server is graded Critical"
has "${out1}" "No database backups found and no backup job scheduled" "no backups and no job is reported"
has "${out1}" "No copy of the backups leaves this server" "missing offsite copy is reported"
has "${out1}" "has ever been test-restored" "missing restore tests are reported"
has "${out1}" "1 app settings file (.env)" "the .env is found and .env.example is ignored"
has "${out1}" "1 app data folder or volume (uploads" "the uploads volume counts; the database volume does not"
has "${out1}" "Disk is 92% full" "a nearly full disk is reported"
has "${out1}" "old-site (Exited (0) 7 weeks ago)" "a stopped site container is reported"
hasnt "${out1}" "shop-migrate" "one-shot migration containers are not reported as stopped"
hasnt "${out1}" "Newest database backup" "a migration .sql file is not mistaken for a backup"

html1="$(ls "${R1}"/out/shaida-scan-*.html 2>/dev/null | head -1)"
if [ -n "${html1}" ] && grep -q '<title>Backup health check' "${html1}"; then ok "HTML report is written"; else no "HTML report is written"; fi
if [ -n "${html1}" ] && [ "$(stat -c %a "${html1}" 2>/dev/null || stat -f %Lp "${html1}")" = "600" ]; then ok "report is private (mode 600)"; else no "report is private (mode 600)"; fi
if [ -n "${html1}" ] && ! grep -q ' style="' "${html1}"; then ok "HTML report has no inline styles"; else no "HTML report has no inline styles"; fi
if [ -n "${html1}" ] && grep -qF 'shop_uploads → /app/uploads' "${html1}" && ! grep -qE '>gt;|<lt;' "${html1}"; then ok "HTML escaping is intact"; else no "HTML escaping is intact"; fi
printf '/shop-web volume:a<b>&c:/app/files\n' > "${WORK}/m1x"; make_bin "${WORK}/bin1x" 50 "${WORK}/c1" "${WORK}/m1x"
mkdir -p "${R1}/outx"; SHAIDA_SCAN_ROOT="${R1}" SHAIDA_SCAN_NOW="${NOW}" PATH="${WORK}/bin1x:${PATH}" "${SCAN}" --offline --no-color --out="${R1}/outx" >/dev/null 2>&1
if grep -qF 'a&lt;b&gt;&amp;c' "${R1}"/outx/*.html && ! grep -qF 'a<b>' "${R1}"/outx/*.html; then ok "markup in server data is escaped"; else no "markup in server data is escaped"; fi
if ls "${R1}"/out/shaida-scan-*.txt >/dev/null 2>&1 && grep -q "Fix first:" "${R1}"/out/shaida-scan-*.txt; then ok "text report lists fixes"; else no "text report lists fixes"; fi

# --- 2. A well-run server -------------------------------------------------------
R2="${WORK}/good"; mkdir -p "${R2}/out" "${R2}/etc/cron.d" "${R2}/var/backups/shop" "${R2}/usr/local/bin" "${R2}/var/www/shop"
printf 'DB_PASSWORD=x\n' > "${R2}/var/www/shop/.env"
printf '0 */6 * * * root /usr/local/bin/backup-shop.sh\n30 3 * * * root /usr/local/bin/restore-check.sh\n' > "${R2}/etc/cron.d/shop-backup"
cat > "${R2}/usr/local/bin/backup-shop.sh" <<'EOF'
#!/bin/sh
docker exec shop-db pg_dump -U shop shop | gzip | age -r age1example > /var/backups/shop/shop-$(date +%Y%m%d%H%M).sql.gz.age
tar czf - /var/www/shop/.env /var/lib/docker/volumes/shop_uploads | age -r age1example > /var/backups/shop/files.tar.gz.age
rclone copy /var/backups/shop offsite:backups/shop
EOF
printf '#!/bin/sh\npg_restore --list x\n' > "${R2}/usr/local/bin/restore-check.sh"
printf 'backup' > "${R2}/var/backups/shop/shop-202512130600.sql.gz.age"
touch -d "@$((NOW - 7 * 3600))" "${R2}/var/backups/shop/shop-202512130600.sql.gz.age"
printf 'shop-db|postgres:16|Up 2 days\nshop-web|shop:1|Up 2 days\n' > "${WORK}/c2"
printf '/shop-db volume:shop_pgdata:/var/lib/postgresql/data\n/shop-web volume:shop_uploads:/app/uploads\n' > "${WORK}/m2"
make_bin "${WORK}/bin2" 41 "${WORK}/c2" "${WORK}/m2"

out2="$(run_scan "${R2}" "${WORK}/bin2")"
has "${out2}" "Newest database backup is 7 h old" "a recent backup and its age are found"
has "${out2}" "Backups are copied off this server" "rclone copy counts as offsite"
has "${out2}" "Offsite copies are encrypted" "age counts as encryption"
has "${out2}" "and a backup job appears to include them" "settings files are seen as covered"
has "${out2}" "a backup job appears to cover files" "app files are seen as covered"
has "${out2}" "no sign of a scheduled test" "a restore mention without a drill is only partial credit"
has "${out2}" "At risk" "partial restore testing keeps the grade below Good"
hasnt "${out2}" "Critical" "well-run server is not Critical"

# --- 3. A stale backup ----------------------------------------------------------
touch -d "@$((NOW - 20 * 86400))" "${R2}/var/backups/shop/shop-202512130600.sql.gz.age"
out3="$(run_scan "${R2}" "${WORK}/bin2")"
has "${out3}" "is 20 days old. Backups seem to have stopped" "a 20-day-old backup is reported as stopped"

printf '\n  Results: %d passed, %d failed\n' "${PASSED}" "${FAILED}"
[ "${FAILED}" -eq 0 ]
