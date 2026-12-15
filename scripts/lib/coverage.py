#!/usr/bin/env python3
"""
Shaida coverage: what runs on this server that is NOT backed up, and what has died.

Backups only protect what apps.yml lists. A database added last month, a new upload
volume, a second app on the same server: nothing fails, they are simply never copied.
This compares what is running with what is configured:

  databases   every container running a PostgreSQL, MySQL, MariaDB or MongoDB image
  volumes     named volumes and data folders mounted by other containers (caches,
              queues, certificates and anonymous volumes are left out, as in discover)
  stopped     databases apps.yml backs up whose container is not running
  containers  containers that are restarting, unhealthy, or exited with an error

Read-only: it only runs `docker ps` and `docker inspect`.

  coverage.py [--config apps.yml] [--json]
"""

import json
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import discover  # noqa: E402


def _configured(config_apps):
    containers, volumes, paths = set(), set(), []
    for app in (config_apps or {}).values():
        if not isinstance(app, dict):
            continue
        db = app.get("database") or {}
        if isinstance(db, dict) and db.get("container") and db.get("backup", True) is not False:
            containers.add(str(db["container"]))
        files = app.get("files") or {}
        if isinstance(files, dict):
            volumes.update(str(v) for v in files.get("volumes") or [])
            paths.extend(os.path.normpath(str(p)) for p in files.get("paths") or [])
    return containers, volumes, paths


def _under(path, roots):
    path = os.path.normpath(path)
    return any(path == r or path.startswith(r.rstrip("/") + "/") for r in roots)


def build(running, all_containers, config_apps):
    """running: `docker inspect` of running containers; all_containers: of every container."""
    want_db, want_vol, want_paths = _configured(config_apps)
    names = {c.get("Name", "").lstrip("/") for c in running}

    databases, uncovered = [], []
    for c in running:
        image = (c.get("Config") or {}).get("Image", "")
        engine = discover.engine_of(image)
        name = c.get("Name", "").lstrip("/")
        if engine and discover.db_server_score(c) > 0:
            covered = name in want_db
            databases.append({"container": name, "engine": engine, "covered": covered})
            if not covered:
                uncovered.append({"kind": "database", "name": name, "detail": f"{engine} ({image})", "project": discover.project_of(c)})

    volumes, seen = [], set()
    for c in running:
        if discover.engine_of((c.get("Config") or {}).get("Image", "")):
            continue
        for m in c.get("Mounts") or []:
            dest = m.get("Destination", "")
            if dest.startswith(discover.DB_DATA_PATHS):
                continue
            if m.get("Type") == "volume":
                name = m.get("Name", "")
                if re.fullmatch(r"[0-9a-f]{64}", name) or discover.NOISE_VOLUME.search(name) or name in seen:
                    continue
                seen.add(name)
                covered = name in want_vol
                volumes.append({"kind": "volume", "name": name, "covered": covered})
                if not covered:
                    uncovered.append({"kind": "volume", "name": name, "detail": f"mounted at {dest} in {c.get('Name', '').lstrip('/')}", "project": discover.project_of(c)})
            elif m.get("Type") == "bind":
                src = m.get("Source", "")
                if (not src.startswith("/") or src.startswith(discover.SKIP_BIND_PREFIXES) or "docker.sock" in src
                        or discover.NOISE_PATH.search(src) or src in seen or not os.path.isdir(src)):
                    continue
                seen.add(src)
                covered = _under(src, want_paths)
                volumes.append({"kind": "folder", "name": src, "covered": covered})
                if not covered:
                    uncovered.append({"kind": "folder", "name": src, "detail": f"mounted at {dest} in {c.get('Name', '').lstrip('/')}", "project": discover.project_of(c)})

    stopped = sorted(c for c in want_db if c not in names)

    unwell = []
    for c in all_containers:
        st = c.get("State") or {}
        name = c.get("Name", "").lstrip("/")
        health = (st.get("Health") or {}).get("Status")
        if st.get("Restarting"):
            unwell.append({"name": name, "state": "restarting", "detail": f"restarted {c.get('RestartCount', 0)} times"})
        elif st.get("Running") and health == "unhealthy":
            unwell.append({"name": name, "state": "unhealthy", "detail": "its health check is failing"})
        elif st.get("Status") in ("exited", "dead") and st.get("ExitCode", 0) != 0:
            # One-off jobs that finished cleanly (exit 0) are not a problem.
            policy = ((c.get("HostConfig") or {}).get("RestartPolicy") or {}).get("Name") or "no"
            if policy != "no" or discover.project_of(c) != name:
                unwell.append({"name": name, "state": "exited", "detail": f"exit code {st.get('ExitCode')} at {str(st.get('FinishedAt', ''))[:16].replace('T', ' ')} UTC"})

    return {
        "databases": {"total": len(databases), "covered": sum(d["covered"] for d in databases)},
        "volumes": {"total": len(volumes), "covered": sum(v["covered"] for v in volumes)},
        "uncovered": uncovered[:100],
        "stopped": stopped,
        "containers": {"running": len(running), "unwell": unwell[:50]},
    }


def all_containers():
    ids = discover.docker("ps", "-aq").split()
    return json.loads(discover.docker("inspect", *ids)) if ids else []


def collect(config_path):
    """The coverage block for the heartbeat, or None when Docker cannot be read."""
    try:
        running = discover.running_containers()
        everything = all_containers()
    except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired):
        return None
    return build(running, everything, discover.load_config_apps(config_path))


def main(argv):
    config, as_json = None, False
    args = argv[1:]
    i = 0
    while i < len(args):
        if args[i] == "--config" and i + 1 < len(args):
            config, i = args[i + 1], i + 2
        elif args[i] == "--json":
            as_json, i = True, i + 1
        else:
            sys.stderr.write(__doc__)
            return 2
    report = collect(config)
    if report is None:
        sys.stderr.write("coverage: cannot read Docker on this host\n")
        return 1
    if as_json:
        print(json.dumps(report, indent=2))
        return 0
    d, v = report["databases"], report["volumes"]
    print(f"Databases backed up: {d['covered']} of {d['total']}")
    print(f"Volumes and data folders backed up: {v['covered']} of {v['total']}")
    for u in report["uncovered"]:
        print(f"  NOT BACKED UP  {u['kind']:8} {u['name']}  ({u['detail']}, project {u['project']})")
    for s in report["stopped"]:
        print(f"  STOPPED        database container {s} is configured but not running")
    for c in report["containers"]["unwell"]:
        print(f"  {c['state'].upper():14} {c['name']}: {c['detail']}")
    if report["uncovered"]:
        print("To add them: shaida discover (then --write), or edit config/apps.yml.")
    return 1 if report["uncovered"] or report["stopped"] else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
