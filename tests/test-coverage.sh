#!/usr/bin/env bash
# ==============================================================================
# Shaida Test Suite — Coverage (what runs here that is not backed up) and dead containers
# ==============================================================================
# Uses recorded `docker inspect` shapes, so it needs no Docker.
set -Eeuo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATLAS_ROOT="$(cd "${TEST_DIR}/.." && pwd)"
printf "\n\033[1m=== Coverage Tests ===\033[0m\n"
# Not under /tmp: coverage ignores /tmp mounts (scratch space, not app data).
WORK="$(mktemp -d "${HOME}/.shaida-coverage-test.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
mkdir -p "${WORK}/srv/shop/uploads" "${WORK}/srv/blog/media"

if python3 -I - "${ATLAS_ROOT}/scripts/lib" "${WORK}" << 'PY'
import sys
sys.path.insert(0, sys.argv[1])
work = sys.argv[2]
import coverage

def c(name, image, mounts=(), env=(), project=None, state=None, restart="unless-stopped", restarts=0):
    labels = {"com.docker.compose.project": project} if project else {}
    return {
        "Name": "/" + name,
        "Config": {"Image": image, "Env": list(env), "Labels": labels},
        "Mounts": [dict(m) for m in mounts],
        "State": state or {"Status": "running", "Running": True, "ExitCode": 0},
        "HostConfig": {"RestartPolicy": {"Name": restart}},
        "RestartCount": restarts,
    }

pg_data = {"Type": "volume", "Name": "shop_pg", "Destination": "/var/lib/postgresql/data"}
running = [
    c("shop_db", "postgres:16", [pg_data], ["POSTGRES_DB=shop"], "shop"),
    c("shop_web", "shop:latest", [{"Type": "volume", "Name": "shop_uploads", "Destination": "/app/uploads"},
                                  {"Type": "volume", "Name": "shop_cache", "Destination": "/app/cache"},
                                  {"Type": "volume", "Name": "a" * 64, "Destination": "/tmp/x"}], project="shop"),
    c("blog_db", "mariadb:11", [{"Type": "volume", "Name": "blog_mysql", "Destination": "/var/lib/mysql"}], ["MARIADB_DATABASE=blog"], "blog"),
    c("blog_web", "wordpress", [{"Type": "bind", "Source": f"{work}/srv/blog/media", "Destination": "/var/www/html/wp-content"}], project="blog"),
    c("redis", "redis:7", [{"Type": "volume", "Name": "redis_data", "Destination": "/data"}], project="shop"),
    c("adminer", "adminer", project="tools"),
    c("api", "api:1", project="api", state={"Status": "running", "Running": True, "ExitCode": 0, "Health": {"Status": "unhealthy"}}),
]
dead = [
    c("worker", "worker:1", project="shop", state={"Status": "exited", "Running": False, "ExitCode": 137, "FinishedAt": "2026-12-15T03:10:00Z"}),
    c("loop", "loop:1", project="shop", state={"Status": "restarting", "Restarting": True, "ExitCode": 1}, restarts=41),
    c("migrate", "shop:latest", project="shop", restart="no", state={"Status": "exited", "Running": False, "ExitCode": 0}),
]
config = {
    "shop": {"database": {"type": "postgres", "container": "shop_db"}, "files": {"volumes": ["shop_uploads"]}},
    "old": {"database": {"type": "mysql", "container": "old_db"}},
    "paused": {"database": {"type": "mysql", "container": "paused_db", "backup": False}},
}
r = coverage.build(running, running + dead, config)

assert r["databases"] == {"total": 2, "covered": 1}, r["databases"]
names = {(u["kind"], u["name"]) for u in r["uncovered"]}
assert names == {("database", "blog_db"), ("folder", f"{work}/srv/blog/media")}, names     # caches, redis, anonymous volumes left out
assert r["volumes"] == {"total": 2, "covered": 1}, r["volumes"]
assert r["stopped"] == ["old_db"], r["stopped"]                                         # backup: false is not expected to run
unwell = {u["name"]: u["state"] for u in r["containers"]["unwell"]}
assert unwell == {"api": "unhealthy", "worker": "exited", "loop": "restarting"}, unwell   # a clean one-off job is fine
print("ok")

# A folder under a configured path counts as covered.
config["blog"] = {"files": {"paths": [f"{work}/srv/blog"]}, "database": {"type": "mariadb", "container": "blog_db"}}
r = coverage.build(running, running, config)
assert not r["uncovered"], r["uncovered"]
PY
then
  printf "  \033[32m✓ PASS\033[0m: finds uncovered databases and folders, stopped and unwell containers; ignores caches and clean one-off jobs\n"
else
  printf "  \033[31m✗ FAIL\033[0m: coverage\n"
  exit 1
fi
