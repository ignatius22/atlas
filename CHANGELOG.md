# Changelog

All notable changes to Shaida will be documented in this file.

## [Unreleased]

## [1.3.0] - 2026-12-18
### Added
- **One command from Shaida Cloud.** `--connect=<link>` (from "Add server") connects the server as it installs: the installer trades the one-time link for the server's report address and secret, writes them to `.env`, and sends a first report so the Cloud shows it connected at once. A new server uses the public key(s) the account's other servers already use, so one private key opens them all.
- **Offsite storage is asked for.** When no bucket is set, the installer asks for Cloudflare R2, AWS S3, or Backblaze B2 / another S3, checks the details by listing the bucket, and saves them. The first backup is then copied offsite and confirmed.
- The first backup and drill results reach Shaida Cloud when the install finishes, not at the next scheduled run.

## [1.2.0] - 2026-12-18
### Security
- **Installs are checked.** Each release publishes its code archive, `SHA256SUMS`, and a `get.sh` that carries the archive's SHA-256. The installer now installs the latest release by default (not the moving `master` branch) and stops if the archive does not match its checksum. Shaida Cloud shows a command that checks `get.sh` itself before running it. `--ref=<branch>` still works for development, with a warning that it is unchecked.
### Changed
- **Atlas is now Shaida.** Everything you read says Shaida: the docs, the CLI's messages, alerts and the dashboard, and the hosted dashboard is Shaida Cloud. The command is `shaida`; `atlas` keeps working. Nothing to change on a server already set up: the settings (`ATLAS_*` in `.env`), the install folder (`/opt/atlas`), the systemd units (`atlas-backup`, `atlas-drill`) and the report signature header (`X-Atlas-Signature`) keep their names for now, so upgrades and existing servers carry on as they are.
### Added
- One-line installer: `curl -fsSL https://github.com/ignatius22/atlas/releases/latest/download/get.sh -o get.sh && sudo bash get.sh`. Installs to `/opt/atlas`, discovers the apps in Docker, takes the first backup, runs the first restore drill, and enables the timers and dashboard. Writes a fresh `.env` (mode 600) with a generated dashboard token; creates the age keypair interactively and keeps only the public key (`--age-recipient` for unattended installs). Re-running upgrades in place and keeps your settings.
- MongoDB support (`database.type: mongodb`): backups with `mongodump --archive`, document counts per collection read from the archive, truncated archives rejected, restore drills on the production image, and production restore with `mongorestore --drop`. Credentials are passed in a private config file, never on a command line.
- `atlas config validate` checks `apps.yml` against the fields Shaida reads: errors for invalid names, missing containers, wrong types; warnings for keys Shaida ignores.
- `shaida status` shows every app's newest backup, offsite copy and last drill, with any problems.
- `shaida discover [--write]`: proposes `apps.yml` entries from running containers, grouped by Compose project (works with Coolify and Dokploy). Detects PostgreSQL, MySQL, MariaDB and MongoDB containers with database name and user, and upload volumes and folders on the app's other containers, skipping database data volumes, caches and the Docker socket. Never reads passwords; `--write` inserts new apps inside the `apps:` block, keeps comments, and saves a backup copy.
- External watchdog (heartbeat). After every backup and drill run, Shaida sends a status report (per app: newest backup age, offsite confirmation, last drill; no data or keys) to `ATLAS_HEARTBEAT_URL`. Problems go to `<URL>/fail` (healthchecks.io convention). Pointed at a dead-man's-switch service, this catches a server or timer that stops running, which the server cannot report itself. Optional HMAC signature (`ATLAS_HEARTBEAT_SECRET`). `shaida heartbeat status|send`. The dashboard shows whether it is set up.
- MySQL and MariaDB support (`database.type: mysql` or `mariadb`). Dumps use `--single-transaction` with routines, triggers and events, and read passwords from the container's own environment. The manifest counts rows per table from the dump's INSERT statements (single-line MySQL and multi-line MariaDB formats) and rejects dumps missing the `-- Dump completed` footer. Restore drills run on the production container's image and verify every table; production restores are supported.
- Test-restore containers are checked for readiness over TCP, so a database's temporary init server is never mistaken for the real one.
- File and Docker volume backups. Configure `files.volumes`, `files.paths` and `files.exclude` per app; Shaida writes `<app>-files-<timestamp>.tar.gz` with a manifest (file count, bytes, digest over every file's SHA-256), runs it daily by default (`files.every_hours`), and sends it through the same encryption, offsite confirmation and retention gate as database dumps. Apps without a database are supported.
- The nightly drill verifies files archives by reading every file and comparing with the manifest. `shaida restore files <app> --to=DIR` restores into a new directory and never overwrites live data.
- Dashboard shows a separate "Files and volumes" chain per app; an app is rated by the weaker of its database and files. New `/api/files` endpoint; `/api/status` reports which apps have a database.
- Restore drills that prove backups work. Each backup now writes `<archive>.manifest.json` with its tables and exact row counts, read from the dump's COPY blocks. `shaida restore drill` (and the daily `atlas-drill.timer`, 03:30 UTC) restores the newest backup into a throwaway container, checks every table's row count against the manifest, and records `<archive>.drill.json`. Failures alert via Discord/Slack and show in the dashboard as "Restore failed".
- Test restores use the production container's Postgres image (override with `database.restore_image`) instead of always `postgres:16-alpine`.
- End-to-end drill tests against real PostgreSQL; the CI matrix (14, 15, 16) now actually exercises each version.

### Security
- `bin/atlas` no longer passes arguments through `eval`; app names containing shell syntax (for example `$(...)`) could previously execute commands.

### Changed
- Documentation rewritten and consolidated: README, `docs/USER_GUIDE.md`, `RECOVERY.md`, `TROUBLESHOOTING.md`, `SECURITY.md`, `docs/DEPLOYMENT.md`, `CONTRIBUTING.md`. Removed guides that duplicated or contradicted them, and internal audit notes. The architecture diagram is now Mermaid.
- `config/apps.example.yml` shows only fields Shaida reads.
- Dashboard rebuilt from scratch in React + TypeScript (`dashboard/web`, built to `dashboard/dist`). It shows each app's chain of custody (dumped, checksummed, encrypted, offsite-confirmed, restore-tested) and a plain-language recovery verdict. The Bootstrap page and the unused Ecme template are removed.
- `/api/backups` now reports `synced` (the `.synced` durability marker) and `modified_epoch` for each backup.
- CLI version is read from the new `VERSION` file (previously hardcoded as 1.0.0).
- Dashboard reads apps only from config and discovered backup directories; hardcoded app names and placeholder "healthy" containers are removed.
- Dashboard resolves the off-site provider from `ATLAS_S3_PROVIDER` or the endpoint instead of always reporting Cloudflare R2.
- Dashboard private-key scan is cached (default 10 minutes, `ATLAS_KEY_SCAN_TTL`) and skips files over 64 KB.
- `scripts/test-offsite-backup.sh` now requires an app name.

### Removed
- `infra/nginx/production/`: live nginx configs for our own sites. They were never read from the repo (the server uses its own copies in `/etc/nginx`). Generic `nginx.conf`, snippets and the app template remain.

### Fixed
- Restore drills no longer leave a full restored copy of each database on disk. The throwaway container was removed without its anonymous data volume, so every nightly drill added one volume per app until the disk filled. Clean up volumes left by earlier versions with `docker volume ls -qf dangling=true` after checking what they are.
- `atlas config validate` never worked (it called a missing function, then a parser command that did not exist), and `shaida status` failed the same way.
- `scripts/uninstall.sh --help` ran the uninstall instead of printing help.
- The heartbeat reports only apps in `apps.yml`: an old folder in `/var/backups` no longer turns it red, and a configured app that has never been backed up is now flagged. A malformed URL is reported as such instead of as a DNS error.
- `discover` no longer proposes Redis, queue or Certbot volumes and folders for file backups, and picks the container that owns the data when several use a database image.
- `install.sh` no longer copies the source checkout's `.git` and `node_modules`, which broke a second install as a non-root user.
- When `pg_dump` or `mysqldump`/`mariadb-dump` fails, `backup.sh` now reports the tool's own error (for example `database "x" does not exist`) instead of only "decompressed SQL stream is empty".
- `atlas-backup.service` wrote `exit $rc`, which systemd expands itself (to empty) before bash runs, so a failed backup followed by a successful sync exited 0 and systemd recorded success. Shell variables in unit files are now written `$$rc`, with a test that keeps them escaped.
- Dashboard reported every database container without a Docker healthcheck as "not found / stopped" on newer Docker versions (Go template error on `.State.Health`). It now reads `docker inspect` JSON.
- `backup.sh` and `sync-offsite.sh` used lock directories in `/tmp`. A crash, `kill -9` or OOM left the directory behind and silently blocked every later backup or sync. They now use kernel locks (`flock`) on `/run/atlas/*.lock`, which the kernel releases when the process dies, as the README always described. Leftover `/tmp/atlas_*.lock.d` directories are ignored.
- Timers no longer declare `Requires=` on their service, which made every timer start or restart (including each deploy) run an extra backup or drill immediately.
- `atlas-backup.service` ran offsite sync only if every app's backup succeeded, so one stopped container blocked all apps from reaching offsite storage. Sync now always runs, and the service still reports failure.
- Backup manifests detect truncated dumps (a COPY block without its terminator) and fail the backup.
- `tests/test-systemd.sh` and `tests/test-notifications-dashboard.sh` are now executable, so `make test` passes locally.

## [1.0.0] - 2026-08-29
### Added
- Unified `shaida` CLI supporting `init`, `doctor`, `backup`, `restore`, `crypto`, and `config`.
- Asymmetric Age encryption envelope for zero-trust off-site replication.
- Ephemeral PostgreSQL restore verification drill engine.
- Declarative `atlas.yml` schema parser with container name regex enforcement.
- Infrastructure Doctor with exposed port scanning and resource pressure diagnostics.
- Comprehensive CI test matrix supporting PostgreSQL 14, 15, and 16.
