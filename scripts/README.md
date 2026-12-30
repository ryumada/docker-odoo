---
title: Scripts and Utilities Guide
category: Guide
description: Documentation for helper scripts and utilities.
context: Scripts
maintainer: ryumada
---

This directory contains utilities to help docker-odoo deployment.

> Most of these utilities are installed automatically when you run the main `setup.sh` script from the root of the repository. The instructions below are for manual installation or for understanding how they work.

<details>
<summary>

# Backup Data

</summary>

This utilities will backup Odoo database and its datadir into a zip file. This zip file can be restored using Odoo Database Manager.

See the example file to create the data backup utility (`./scripts/example/backupdata.sh.example`).

  1. Copy the example file. This will export the service name from your cloned respository dirname.
      ```bash
      export SERVICE_NAME=$(basename "$PWD")
      cp ./scripts/example/backupdata.sh.example ./scripts/backupdata-$SERVICE_NAME.sh
      ```

  2. Edit your example file with your favorite text-editor (`vim` or `nano`, etc)
      ```bash
      vi ./scripts/backupdata-$SERVICE_NAME.sh
      ```

  3. You need to find (`ctrl + f`) the `enter` word to see which value should be changed

  4. Save the file and change the permission.
      ```bash
      sudo chmod 755 ./scripts/backupdata-$SERVICE_NAME.sh
      ```

  5. Create a soft-link to system-wide bin
      ```bash
      sudo ln -s $PWD/scripts/backupdata-$SERVICE_NAME.sh /usr/local/sbin/backupdata-$SERVICE_NAME
      ```

  6. Done, you can try to run the command.
      ```bash
      backupdata-$SERVICE_NAME
      ```

### Lightweight Backup Flags (Manual Mode)

You can pass flags to exclude heavy chatter or web assets, or prune orphaned disk files before packaging:
```bash
# Exclude chatter attachments (dedup-safe: keeps records, images, and binary fields)
backupdata-$SERVICE_NAME --exclude-chatter

# Exclude regenerable web asset bundles (CSS/JS)
backupdata-$SERVICE_NAME --exclude-assets

# Prune unreferenced physical files from filestore before archiving
backupdata-$SERVICE_NAME --clean-orphans

# Combine options
backupdata-$SERVICE_NAME --exclude-chatter --exclude-assets --clean-orphans
```

</details>

<details>
<summary>

# Filestore Manager

</summary>

This utility analyzes, lists, audits, and safely cleans Odoo filestore attachments and orphaned files without breaking database integrity.

Run directly from the repository root:

```bash
# 1. Storage breakdown by category, top models, and excludable savings
./scripts/filestore-manager.sh summary

# 2. List attachments with ownership, model, size, and category
./scripts/filestore-manager.sh list --category chatter --limit 20
./scripts/filestore-manager.sh list --model sale.order
./scripts/filestore-manager.sh list --csv /tmp/attachments.csv

# 3. Clean orphaned physical files (files on disk not referenced in ir_attachment)
./scripts/filestore-manager.sh clean-orphans --dry-run
./scripts/filestore-manager.sh clean-orphans -y

# 4. Clean regenerable web assets (CSS/JS bundles; Odoo rebuilds them on demand)
./scripts/filestore-manager.sh clean-assets

# 5. Clean missing attachment records after restoring a lightweight backup
./scripts/filestore-manager.sh clean-missing --category chatter -y
```

</details>

<details>
<summary>

# Upgrade Modules Offline

</summary>

Stops Odoo, upgrades modules in a one-off container, then starts Odoo again. Use it when an upgrade inside the running container (`upgrade_modules.sh`) fails with `canceling statement due to lock timeout`, or for large upgrades. Odoo is unavailable to users while it runs. Back up the database first.

```bash
# Upgrade installed modules (comma-separated, no spaces)
sudo ./scripts/upgrade_modules_offline.sh <DB_NAME> sale,stock

# Leave Odoo stopped after a clean upgrade
sudo ./scripts/upgrade_modules_offline.sh <DB_NAME> sale,stock --no-start
```

- Module names that are not installed are refused before Odoo is stopped.
- If the upgrade exits with an error or logs an `ERROR` or `CRITICAL` line, Odoo stays stopped. The script prints the errors, the log file, and the command to start Odoo.
- Over SSH, run it inside `tmux` or `screen`: a lost connection ends the script and Odoo stays stopped.

</details>

<details>
<summary>

# Odoo View Manager

</summary>

Shows, disables or enables Odoo views by external ID, directly in the database. It works while Odoo is running or stopped. Running workers reload by themselves.

```bash
sudo ./scripts/odoo-view-manager.sh status  -d <DB_NAME> module.view_id
sudo ./scripts/odoo-view-manager.sh disable -d <DB_NAME> module.view_id
sudo ./scripts/odoo-view-manager.sh enable  -d <DB_NAME> module.view_id
```

Example: a module upgrade fails with `Field "..." does not exist in model "..."` because another module overwrote one of its views.

```bash
sudo ./scripts/odoo-view-manager.sh disable -d <DB_NAME> module.view_id
sudo ./scripts/upgrade_modules_offline.sh <DB_NAME> module --no-start
sudo ./scripts/odoo-view-manager.sh enable -d <DB_NAME> module.view_id
sudo docker compose up -d --no-build odoo
```

Odoo does not validate the view when it is enabled this way. Open the form afterwards.

</details>

<details>
<summary>

# Odoo Worker Monitor

</summary>

Shows each Odoo process's virtual memory (VMS, what Odoo enforces) and RSS against `LIMIT_MEMORY_SOFT` / `LIMIT_MEMORY_HARD`, the requests each HTTP worker has served against `LIMIT_REQUEST`, and the limit and timeout events in the Odoo log. Read-only and stateless: processes are read from the host's `/proc` (nothing runs inside the container), requests and events from the active Odoo log.

```bash
# Snapshot table (events of the last 24h)
sudo ./scripts/odoo-worker-monitor.sh

# Redraw every 5 seconds
sudo ./scripts/odoo-worker-monitor.sh --watch 5

# JSON for SudoDevOps Deployment Control, events since a given time (UTC)
sudo ./scripts/odoo-worker-monitor.sh --json --since 2026-12-23T03:00:00Z
```

- **Roles:** `master`, `gevent` (its command line has `gevent`), `http` and `cron` (from the `Worker WorkerHTTP/WorkerCron (pid) alive` log lines). A worker whose start is no longer in the active log shows as `unknown_worker`.
- **Limits** come from the running master's command line, i.e. what Odoo uses now. `config_drift` lists the `.env` values that differ from them (a restart is pending). Gevent uses `limit_memory_soft_gevent` / `limit_memory_hard_gevent` when set, otherwise the worker limits. `rlimit_as` is the hard limit applied to the process (Odoo sets it after a worker's first request).
- **Requests** are the `werkzeug` access lines of each worker since it started. `~` (JSON `count_partial`) marks a worker older than the active log: the count is a lower bound. Cron workers have no request count.
- **Events:** `soft_limit`, `gevent_soft_limit`, `hard_limit` (`MemoryError`), `max_request`, `cpu_timeout`, `real_timeout`, each with the last 5 matching lines.
- **Status** (exit code 0): `ok`, `container_down`, `threaded_mode` (`WORKERS=0`, Odoo does not enforce memory limits), `debug_mode` (debugpy), `log_unreadable` (memory still reported). Exit 2 = bad arguments, 4 = `.env` missing.
- Large VMS with a much smaller RSS is reserved address space (malloc arenas), not RAM in use: `MALLOC_ARENA_MAX` lowers it.
- The log scan stops at 512 MiB (`WORKER_MONITOR_MAX_SCAN_MB`). Tested by `./tests/test_odoo_worker_monitor.sh`.

</details>

<details>
<summary>

# Database Cloner

</summary>

This utilies will clone the database from the current deployment to it's dev (development), stg (staging), tst (testing), or other deployment.

See the example file to create the database cloner utility (`./scripts/example/databasecloner.sh.example`).

  1. Copy the example file. This will export the service name from your cloned respository dirname.
      ```bash
      export SERVICE_NAME=$(basename "$PWD")
      cp ./scripts/example/databasecloner.sh.example ./scripts/databasecloner-$SERVICE_NAME.sh
      ```

  2. Edit your example file with your favorite text-editor (`vim` or `nano`, etc)
      ```bash
      vi ./scripts/databasecloner-$SERVICE_NAME.sh
      ```

  3. You need to find (`ctrl + f`) the `enter` word to see which value should be changed

  4. Save the file and change the permission.
      ```bash
      sudo chmod 755 ./scripts/databasecloner-$SERVICE_NAME.sh
      ```

  5. Create a soft-link to system-wide bin
      ```bash
      sudo ln -s $PWD/scripts/databasecloner-$SERVICE_NAME.sh /usr/local/sbin/databasecloner-$SERVICE_NAME
      ```

  6. Done, you can try to run the command.
      ```bash
      databasecloner-$SERVICE_NAME
      ```

</details>

<details>
<summary>

# Restore Snapshot

</summary>

To use restore snapshot, make sure the main directory (`../`) is has the same name of the archive file. For example, `snapshot-docker-odoo.tar.zst` the main directory name should be `docker-odoo` removing the `snapshot-` prefix and `.tar.zst` suffix.

Before you run the restore snapshot script, you need to prepare [snapshot utilities first](#snapshot-utilities).

```bash
# Full snapshot restore (replaces database, filestore, and environment/config files)
./scripts/restore-snapshot.sh

# Fast data-only restore (restores database + filestore only, skips config/environment overwrite and container restart)
./scripts/restore-snapshot.sh --data-only

# Fast data-only restore with specific file and skip confirmation
./scripts/restore-snapshot.sh --data-only ~/snapshot-docker-odoo.tar.zst -y
```

A restore stops with PostgreSQL's own error instead of reporting success when anything goes wrong: a dump that does not end with pg_dump's "dump complete" line is refused before the filestore or the database is touched, the old database is dropped with any open sessions closed (a running Odoo in data-only mode used to make the drop fail silently), every SQL error fails the restore, and the restored database must contain installed Odoo modules. A data-only restore extracts exactly what it uses, chosen from the archive's own list of files: the dump, the filestore, the manifest, the git metadata and every bundled directory under `git/` and `odoo-base/` (whole, never file by file); configuration and custom directories are left out. Data-only and full restores both stop before changing anything when `git_hashes.json` lists a bundled directory the archive does not contain. The only errors tolerated, with a warning, are comments on objects only a superuser owns (`must be owner of extension`, `must be owner of schema public`), which are normal when restoring as the deployment's database user. When anything went wrong, the full PostgreSQL log is kept in `~/.odoo-tmp/<service>/restore-<db>-<time>.log`. Tested by `./tests/test_restore_snapshot.sh` against a throwaway PostgreSQL (safe anywhere: one `mktemp` folder, 127.0.0.1 only, nothing under `/var/lib/odoo` is touched).

</details>

<details>
<summary>

# List Snapshot

</summary>

Lists available Odoo snapshot archives stored on Google Drive using Google Service Account credentials.

```bash
# List snapshots for the current project
./scripts/list-snapshot.sh

# List all snapshots across all projects/services
./scripts/list-snapshot.sh --all

# Output listing in JSON format
./scripts/list-snapshot.sh --json
```

</details>

<details>
<summary>

# Download Snapshot

</summary>

Downloads an Odoo snapshot archive directly from Google Drive by File ID, sharing URL, filename, or `latest`.

```bash
# Download the latest snapshot for this project
./scripts/download-snapshot.sh latest

# Download using Google Drive File ID
./scripts/download-snapshot.sh 1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OIvE2up0Y

# Download using Google Drive sharing URL
./scripts/download-snapshot.sh "https://drive.google.com/file/d/1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OIvE2up0Y/view"

# Interactive selection menu
./scripts/download-snapshot.sh
```

By default, `download-snapshot.sh` saves the file to `~/<filename>` and creates `~/snapshot-<service>.tar.zst`, allowing immediate restoration with `./scripts/restore-snapshot.sh`.

</details>

<details>
<summary>

# Validate Snapshot

</summary>

Restore drill that proves a snapshot can really be recovered. It runs in throwaway Docker containers on an internal network with no outbound access, and never touches the production server or its database.

**Where it runs.** When `SNAPSHOT_REMOTE_HOST` is set in `.env`, you start the validator on the main VPS as usual, but the drill runs on the Secondary VPS, over the same SSH connection the snapshot tool uses (`SNAPSHOT_REMOTE_USER`, `SNAPSHOT_REMOTE_PORT`, `SNAPSHOT_REMOTE_KEY`). The download, Docker and the restore all happen there; the main VPS only shows the live log and keeps the report. Nothing is installed on the Secondary VPS: the validator is sent over SSH for each run and removed afterwards. It needs rootless Docker for that user (see **Secondary VPS setup** below), `zstd`, `git`, `python3` and `curl` there, `gcloud` for GCS, and read access to your git repositories (GitLab Reporter). Without `SNAPSHOT_REMOTE_HOST`, or with `--local`, the drill runs on the host you start it on.

**Secondary VPS setup (once).** Drills use **rootless Docker** for the SSH user (`SNAPSHOT_REMOTE_USER`, e.g. `odoo-backupper`): that user gets its own Docker daemon and never gets root. Do not add it to the `docker` group instead: that membership is equivalent to root on the VPS, and anyone with the main VPS's SSH key would have it. Set it up from the main VPS with a sudo admin account of the Secondary VPS:

```bash
./scripts/setup-validator-docker.sh -a sysadmin --check   # what is missing (nothing is changed)
./scripts/setup-validator-docker.sh -a sysadmin           # set it up (asks for the admin password)
echo "secret" | ./scripts/setup-validator-docker.sh -a sysadmin --password-stdin
./scripts/setup-validator-docker.sh --check               # read-only check as the drill user, with its snapshot key
```

It reads `SNAPSHOT_REMOTE_HOST`, `SNAPSHOT_REMOTE_USER` and `SNAPSHOT_REMOTE_PORT` from `.env`, and only does what is missing (running it again is safe): installs `docker-ce-rootless-extras` (or `rootlesskit` with Ubuntu's `docker.io`), `uidmap`, `dbus-user-session` and `slirp4netns`; gives the user subordinate UID/GID ranges; adds the AppArmor profile Ubuntu 23.10+ needs for rootless user namespaces; delegates CPU, memory and process limits to user services (so drills can be limited); turns on lingering; runs `dockerd-rootless-setuptool.sh install` as the user; and checks that its Docker answers. It needs Docker Engine and cgroup v2 on the VPS, and never restarts the user's services while a drill is running. `--remove-docker-group` also takes the user out of the `docker` group. On the Secondary VPS itself: `sudo ./scripts/setup-validator-docker.sh --local -u odoo-backupper`.

`./setup.sh` checks this automatically when `ENABLE_SNAPSHOT` and `SNAPSHOT_REMOTE_HOST` are set and the snapshot key works: if something is missing it offers to set it up (it asks for the admin account; leave it empty to skip), or adds a TODO when run non-interactively. The validator also checks it before each drill and names the missing step.

Its images, containers and the drill's database live in `~odoo-backupper/.local/share/docker`, so that disk needs room for the restored database (the disk reserve check watches it automatically).

**Validator inbox (Secondary VPS).** With the inbox on (`SNAPSHOT_VALIDATOR_INBOX=true`, or left empty, the default, while `SNAPSHOT_REMOTE_HOST` names a Secondary VPS: set and not this machine; see *Defaults* below), a remote snapshot is not deleted from the Secondary VPS after its upload: it is handed to `~/.odoo-validator/inbox/<service>/` there (the home of `SNAPSHOT_REMOTE_USER`), so a drill can restore it without downloading it again. The archive is **moved**, never copied; a snapshot that is kept on the Secondary VPS anyway (its upload failed, or there is no cloud upload) is hard-linked into the inbox instead, so it takes no extra disk, and it is skipped if the inbox is on another disk. Only the newest pending snapshot per deployment stays: a new one replaces the older pending job. Nothing is handed off when the inbox's disk has less free space than the disk reserve (`VALIDATOR_DISK_RESERVE_GB`, default 5, or what the next snapshot needs there, see `stats.json` below); the snapshot is then cleaned up as before. Default off: turn it on together with the drill worker (`VALIDATOR_WORKER=true`, see **Drill worker** below), or the inbox only ever holds one snapshot per deployment that nobody drills. Layout, for the worker (`snap_inbox_handoff` in `scripts/lib/snapshot_storage.sh`):

```text
~/.odoo-validator/inbox/            0700
  <service>/                        0700
    <archive>/                      one pending job; appears complete (renamed from .incoming-*)
      <archive>                     snapshot-<service>-YYYYMMDD-HHMMSS.tar.zst (the Drive name when uploaded there)
      <archive>.sha256              names <archive>
      job.json                      {"schema": 1, "service", "archive", "sha256", "handed_off_at" (UTC),
                                     "source_host", "drive": {"name", "file_id"} | null,
                                     "gcs": {"object", "generation"} | null, "kept_copy": path | null}
    .incoming-* / .removing-*       work in progress, not jobs
```

A drill (`validate-snapshot.sh --inbox <service>`) takes a job by renaming its folder to `.taken-<archive>-<pid>` in the same folder (one `mv` on the same disk); a job already taken is never touched by the snapshot tool, so a running drill is safe from a new snapshot. After a pass or a fail the job is deleted; after an error (nothing proven) it goes back to the inbox for the next try, unless a newer snapshot is waiting by then; a job whose drill was killed is handled the same way by the next drill. `drive` and `gcs` say where the uploaded copy is, so the drill can record its result next to it (`--publish`). Tested by `./tests/test_validator_inbox.sh`.

Checks, in order: checksum (`.sha256`), the whole archive decompresses, required files are present, the Odoo version in `manifest.json` (read from `version_info`, then compared with the restored database's `base` module: a mismatch is a warning, and the report's `odoo_version` is the database's), every git repository can be re-cloned at its recorded commit (or is bundled; only the commit itself is fetched, and the report says per repository whether it was found by id or in the history and how long it took), `dump.sql` restores completely (end-of-dump marker, zero SQL errors) into a matching Postgres version and looks like a usable Odoo database (core tables, users, keys and indexes), every stored attachment exists in the filestore with the right size, and then Odoo itself runs on the restored copy (the boot check, below). Older snapshots (before the October 2026 snapshot refactor), which keep `dump.sql`, `manifest.json` and the filestore in `backupdata-<service>.zip` inside the archive, are checked the same way: the zip is taken out, every file in it is checked against its CRC, and the report says `"format": "older: backupdata-<service>.zip inside the archive"`.

```bash
# Drill a local snapshot file
./scripts/validate-snapshot.sh --file ~/snapshot-docker-odoo.tar.zst

# Drill the newest Google Drive snapshot of a service and record the result next to it
./scripts/validate-snapshot.sh --drive docker-odoo --publish

# Drill one specific Google Drive snapshot
./scripts/validate-snapshot.sh --drive docker-odoo --name snapshot-docker-odoo-20261104-010000.tar.zst --publish

# Drill a snapshot in Google Cloud Storage
./scripts/validate-snapshot.sh --gcs gs://my-bucket/snapshot-docker-odoo.tar.zst --publish

# With a Secondary VPS, --file is a path ON the Secondary VPS (relative paths start in its home folder),
# e.g. a snapshot kept there because its upload failed
./scripts/validate-snapshot.sh --file .odoo-snapshots/docker-odoo/archives/snapshot-docker-odoo.tar.zst

# Drill on this host even though SNAPSHOT_REMOTE_HOST is set
./scripts/validate-snapshot.sh --local --file ~/snapshot-docker-odoo.tar.zst

# Drill the snapshot waiting in the validator inbox on the Secondary VPS (no download)
./scripts/validate-snapshot.sh --inbox docker-odoo --publish

# The drill worker (what its hourly cron runs): drills the newest snapshot when one is due
./scripts/validate-snapshot-worker.sh --status   # last drills, when the next is due, what it would drill
./scripts/validate-snapshot-worker.sh            # drill now if due
./scripts/validate-snapshot-worker.sh --force    # drill now, even if not due or already proved
```

| Exit code | Meaning |
|---|---|
| `0` | Passed: the snapshot is recoverable (with `--publish`, the record was written) |
| `1` | Failed: the snapshot itself is broken |
| `2` | Could not finish for reasons outside the snapshot (Docker, network, Drive/GCS, unreachable git remote, not enough disk, interrupted, SSH to the Secondary VPS failed or was lost). Nothing was proven either way |
| `3` | Usage or configuration error (for example an invalid `VALIDATOR_*` value, or a Secondary VPS missing a required tool or the rootless Docker setup; the log names the step) |
| `4` | Passed, but `--publish` could not write the record, so retention will not protect this snapshot |
| `5` | Nothing to drill: no snapshot waiting in the inbox (`--inbox`), or the snapshot is the one `--unless-checksum` names. No report is written |

- Each run writes a JSON report to `.odoo-validator/reports/` in the home folder of the deployment's owner (the owner of this checkout, as the snapshot tool uses), plus `latest-<service>.json`, whoever runs it: as root (`sudo`) the files are handed to the owner. Another user's runs fall back to their own home, with a warning. `VALIDATOR_WORK_DIR` overrides it. `VALIDATOR_REPORTS_KEEP` (default `30`, `0` keeps all) prunes older reports for the same deployment after each default report is written (skipped with `--report`). A drill that ran on the Secondary VPS has its report copied back to the main VPS, marked with `"remote"`; the copy on the Secondary VPS is temporary.
- Remote drills: the Drive service account key or token is read on the main VPS and sent over SSH stdin into a private (0600) folder on the Secondary VPS, never on a command line, and removed when the drill ends (a folder left behind by a lost session is removed by the next drill). GCS drills use the Secondary VPS's own `gcloud` login, like the snapshot tool. If the main VPS stops the validator (Ctrl-C, `kill`, lost connection), the drill on the Secondary VPS notices within a few seconds, stops and removes its containers.
- With `--publish`, a passed drill uploads `<snapshot>.validated.json` next to the snapshot, and retention then keeps the newest validated snapshot even beyond `MAX_SNAPSHOT_BACKUPS`. The record lists the result of every check. It is only written when the git check really ran (not with `--no-git-check` or without `git_hashes.json`); otherwise the drill exits `4`. A **failed** drill removes an existing record, so a snapshot that no longer restores stops being protected. Exit code `2` never touches records.
- Prefer `GDRIVE_SERVICE_ACCOUNT_KEY` in `.env` over `--token`: command-line arguments are visible to other users of the host. Drive tokens are never put on command lines by the scripts themselves.
- The drill reads one fixed copy of the snapshot: the archive is held open for the whole run, and a GCS object is downloaded at a fixed generation. If the snapshot is replaced while the drill runs, no record is written for the new file.
- Git remotes come from the snapshot, so they are treated as untrusted: only real commit ids are accepted, and only the transports in `VALIDATOR_GIT_ALLOW_PROTOCOL` (default `https:ssh`) are used. The validator's user needs read access (deploy key or GitLab Reporter) to every repository.
- One drill runs at a time per host (queue `odoo-snapshot-validator`, separate from the snapshot queue), at the lowest CPU and I/O priority. The disk reserve keeps free disk for snapshots: a drill does not start below it and is stopped if free space falls below it while running. It is `VALIDATOR_DISK_RESERVE_GB` (default 5), raised automatically on the Secondary VPS to what the largest recent snapshot staged there took, +25%: after each remote snapshot the snapshot tool writes `~/.odoo-snapshots/<service>/stats.json` there (`dump_bytes`, `archive_bytes`, `peak_bytes` = the free space it took at its fullest point, with the staged dump, new filestore files and the archive, and `need_bytes`, the larger of the peak and dump + archive). Only files from the last 30 days count (`SNAP_STATS_MAX_AGE_DAYS`), and only for the disk the snapshots are staged on. The report's `disk` stage says which reserve applied (`reserve_bytes`, `reserve_from`); `0` turns the reserve off, stats included. Tested by `./tests/test_snapshot_stats.sh`. Leftovers of a drill that was killed are removed when the next drill starts. The room the restored database needs comes from the snapshot's `manifest.json`: the snapshot tool records the database size, PostgreSQL version, stored attachments and filestore size in its `sudodevops` block (`scripts/lib/odoo_sizes.sh`, also used by `disk_free_monitor.sh`, for a local database or one on another host); anything it could not measure is `null`, never `0`. Older snapshots without that block are estimated from the dump size. Tested by `./tests/test_odoo_sizes.sh`.
- **Boot check (phase 2).** After the filestore check, Odoo starts on the restored copy, in throwaway containers on the drill's internal network (no outbound access), so nothing it does reaches production, customers or the internet:
  1. `code`: odoo-base and every repository are checked out at the commits the git check proved (a cache of fetched objects per remote in `.odoo-validator/cache/git` keeps later drills small); bundled folders come from the archive. Mounted read-only where production has them (`/opt/odoo/odoo-base`, `/opt/odoo/git`, ...).
  2. `image`: the deployment's own image when it is pushed to a registry (`DOCKER_BUILD_MODE` 2 or 3: `ODOO_IMAGE_NAME:CURRENT_IMAGE_VERSION` from the snapshot's `.env`, logging in with its `DOCKER_PUSHPULL_USERNAME` / `DOCKER_PULL_KEY` into a throwaway Docker config, the key on stdin only). Otherwise, or when the pull fails (a warning), the image is built on the drill host from `dockerfile.example` (its system packages and pip part; entrypoint, utilities, fonts, LibreOffice and wkhtmltopdf are left out) with the snapshot's `requirements.txt` (else odoo-base's, as `setup.sh` does) and its `PYTHON_VERSION`, `APT_ADDITIONAL_PACKAGES`, `PIP_ADDITIONAL_PACKAGES` and `POSTGRESQL_VERSION`. Built images are reused while those inputs are the same (`odoo-drill/<service>:build-<hash>`); each deployment keeps the image of this drill and of the previous one. The first build takes a few minutes and needs internet access on the drill host.
  3. `boot`: the drill's own configuration (production's `odoo.conf` is only read for `addons_path`: no mail server, admin password or database host from production), its own database role, then `odoo-bin neutralize` (Odoo 16+; older versions: crons and mail servers switched off in SQL), then Odoo with `workers = 0`, `max_cron_threads = 0` and `server_wide_modules = base,web` (no queue_job runner). It **fails** (exit `1`, snapshot not recoverable) when the registry does not load, an installed module is missing its code, is not installable or does not import, Odoo stops, or `/web/login` does not answer 200. Any other ERROR/CRITICAL line is a **warning** listed in the report, unless `VALIDATOR_BOOT_STRICT=true` in that deployment's `.env` makes it a failure too. A neutralize, image or container problem is exit `2` (nothing proven).
  
  Reports and records say how far the drill got: `"level": "boot"` when Odoo ran, `"level": "database"` with `--no-boot` / `VALIDATOR_BOOT=false`, `--no-git-check`, or a drill that stopped before. Settings: `VALIDATOR_BOOT`, `VALIDATOR_BOOT_STRICT`, `VALIDATOR_BOOT_TIMEOUT` (900 s), `VALIDATOR_BUILD_TIMEOUT` (3600 s), `VALIDATOR_ODOO_MEMORY` (2g). Tested by the `boot` suite of `./tests/test_validate_snapshot.sh` (a stand-in `odoo-bin` that logs what real Odoo logs).

**Drill worker (automatic drills).** With the worker on (`VALIDATOR_WORKER=true`, or left empty, the default, while snapshots are on: see *Defaults* below), `./setup.sh` installs `/etc/cron.d/validate-snapshot-<service>`: every hour (minute 47, as root at low priority), `scripts/validate-snapshot-worker.sh` checks whether a drill of this deployment is due and, if so, runs `validate-snapshot.sh --publish` (on the Secondary VPS when `SNAPSHOT_REMOTE_HOST` is set, as for manual drills). Its log is `/var/log/odoo/_utilities/validate-snapshot-<service>.log` (rotated weekly); `/usr/local/sbin/validate-snapshot-worker-<service> --status` shows the last drills, when the next one is due and what it would drill.
- **When.** The clock starts at the start of the last drill of the deployment, manual drills included (from its reports in `.odoo-validator/reports`). After a pass or a fail ("snapshot broken"), the next drill waits `VALIDATOR_MIN_INTERVAL_HOURS` (default 24, whole hours from 1 to 8760). After an error (nothing proven: Docker, network, build, ...) it waits only a quarter of that, at least 1 hour, so it is retried soon without hammering the server. A deployment never drilled is due at once. Ticks are hourly, so a drill can start up to an hour after it is due.
- **What.** First the snapshot waiting in the validator inbox on the Secondary VPS (`--inbox`, with `SNAPSHOT_REMOTE_HOST` and the inbox on): no download, and always a new snapshot. When there is none (inbox off, the hand-off was skipped for disk, local mode), the newest snapshot where the snapshot tool stores them: Google Drive, else GCS (`gs://GCS_BUCKET_NAME/snapshot-<service>.tar.zst`), else the copy kept on the Secondary VPS, else the newest folder in this host's `~/.odoo-snapshots/<service>/archives`. That one is skipped, before anything is downloaded, when its `.sha256` names the snapshot the last pass or fail already proved (`--unless-checksum`): a deployment that sends no new snapshots is not drilled again and again, and a broken snapshot is not drilled again until a new one replaces it. Each such skip replaces a recheck note, `~/.odoo-validator/checks/<service>.json` (the proven sha256, that drill's result and start, and when it was checked; never a report), so Deployment Control keeps the last pass current while the newest snapshot is still that one. Nothing to drill is not an error.
- **Safety.** One worker run per deployment at a time (a drill can wait hours in the drill queue; the next ticks just skip, lock `/tmp/odoo-snapshot-validator-worker.<service>.lock`), and the drills themselves still queue one at a time per drill host. Without `SNAPSHOT_REMOTE_HOST`, the drill runs on this host (Docker here), which the log points out. Set `VALIDATOR_WORKER=false` and re-run `./setup.sh` to remove the cron job (an empty value is automatic, not off); the worker also stops at once by itself when it is off (`--force` runs it anyway). `uninstall-snapshot.sh` removes it with the snapshot tool.
- **Defaults.** `VALIDATOR_WORKER` and `SNAPSHOT_VALIDATOR_INBOX` are empty in `.env.example`, meaning *automatic*, and an explicit `true` or `false` always wins (anything else is refused). Empty `VALIDATOR_WORKER`: on whenever `ENABLE_SNAPSHOT` is on, with or without a Secondary VPS (without one, the drills restore and boot Odoo on this host, at the lowest priority; `./setup.sh` warns). Empty `SNAPSHOT_VALIDATOR_INBOX`: on when `SNAPSHOT_REMOTE_HOST` names a Secondary VPS, off when it is empty or this machine (`localhost`, a loopback address, this host's name or one of its addresses, also through an `ssh_config` alias). Free disk is not part of the decision: the hand-off and every drill check the disk reserve when they run. `./setup.sh` and `validate-snapshot-worker.sh --status` say which way each one went and why; setup, the worker, the snapshot tool and `read-drill-reports.sh` all decide with `scripts/lib/drill_defaults.sh`. Existing `.env` files keep their values (`./scripts/update-env-file.sh` never changes a value), so a deployment created from the old template keeps its explicit `false` until you empty it or set `true`. Tested by `./tests/test_drill_defaults.sh`.
- Reports and exit codes are the drill's own (above); nothing to drill (`5`) is `0` for the worker. Tested by the `worker` suite of `./tests/test_validate_snapshot.sh` (and the worker section of `remote`).

**Drill status in Deployment Control.** `scripts/read-drill-reports.sh` (no arguments) prints this deployment's drill reports, the worker's recheck note (`recheck`), and the drill keys of `.env` (`VALIDATOR_*`, `SNAPSHOT_VALIDATOR_INBOX`, `SNAPSHOT_REMOTE_HOST`; other values only as described here) as one JSON document. `gdrive_set` says whether a Google Drive key or token is set in `.env` (true or false, never the token; null when `.env` cannot be read): while it is, a failed upload makes the drill badge Broken. `registry` holds the container registry settings for its Docker Pull Keys and Docker Push Keys lists: `DOCKER_BUILD_MODE`, `ODOO_IMAGE_NAME` and `DOCKER_PUSHPULL_USERNAME` as `setup.sh` reads them, and only true or false for `DOCKER_PUSH_KEY` and `DOCKER_PULL_KEY`. `custom_files` holds the name, size and time of each file in `CUSTOM_SECRETS_FILES` for its Custom Secret Files list, never the content. Deployment Control's hourly collection runs it over SSH with `sudo`, which its own `setup.sh` allows without a password and without arguments (`/opt/*/scripts/read-drill-reports.sh ""` in `/etc/sudoers.d/99-odoo-deployment`); run as root, it reads everything as the deployment owner, never as root. Tested by `./tests/test_read_drill_reports.sh` (run it with `sudo` too, for the owner switch).

**Tests.** `./tests/test_validate_snapshot.sh [local|formats|version|storage|credentials|rootless|setup|boot|worker|remote|all]` (from the repo root; `TVS_KEEP=1` keeps the work folder, `TVS_VERBOSE=1` shows the log under a failed check). They are safe on a real VPS or dev machine: everything happens in one `mktemp` folder that is removed at the end, the validator runs from a copy of `scripts/` with an empty `.env` (your real `.env`, Secondary VPS and Drive credentials are never read), queue locks go to that folder (`QUEUE_LOCK_DIR`), Docker, `df` and `gcloud` are fakes (a "container" is a throwaway local Postgres on 127.0.0.1), Google Drive is a local mock, and the remote suite starts its own `sshd` on 127.0.0.1 without touching `~/.ssh`. Linux only; needs `python3`, `zstd`, `tar`, `git`, `curl`, `openssl`, `flock`, the PostgreSQL server binaries (`PG_BIN` to choose them), and `ssh`/`sshd` for the remote suite (skipped with the reason if a login is not possible). Run them as a normal user to cover everything: as root, the `rootless` suite and the drill-host steps of the `setup` suite are skipped. `formats` covers older snapshots (`backupdata-<service>.zip` inside the archive); `version` covers how the snapshot tool reads the Odoo version from `odoo/release.py` and how the validator checks it; `setup` covers `setup-validator-docker.sh` (`--check` against a stubbed system; setup mode itself is left to a test VPS). Support files are in `tests/validate_snapshot/`.

**Secrets on command lines.** No script passes a secret as a command argument, where any user on the server can read it with `ps`: the Odoo master password reaches `curl` on its stdin (`printf '%s' "$ADMIN_PASSWD" | curl -F "master_pwd=<-" ...`, or `--data-urlencode "master_pwd@"<(printf ...)` for urlencoded calls), Google Drive tokens and service-account assertions go through a pipe (`-H @<(printf 'Authorization: Bearer %s\n' ...)`, `--data-urlencode "assertion@"<(...)`, and the token check POSTs the token instead of putting it in the URL), and the PostgreSQL password is handed to Docker through the environment (`PGPASSWORD="$db_pass" docker run ... -e PGPASSWORD ...`, also for `docker exec`). Keep new scripts to these forms: `./tests/test_secret_args.sh` scans every script for secrets in arguments and checks, with the real `curl` and `docker` clients against local stand-ins, that each form still delivers the exact value (a password with `;type=`, `<`, `@`, quotes and `&` included; the old `-F "master_pwd=$X"` form broke on those). It is safe anywhere: one `mktemp` folder, servers on 127.0.0.1 only, and Docker talks to a stand-in API that runs nothing.

</details>

<details>
<summary>

# Upload Snapshot

</summary>

Uploads a local Odoo snapshot archive to Google Drive using Google Service Account credentials or OAuth2 token configured in `.env`.

```bash
# Upload automatically detected snapshot for the current project
./scripts/upload-snapshot.sh

# Upload a specific snapshot file
./scripts/upload-snapshot.sh ~/snapshot-docker-odoo-20260826.tar.zst

# Upload with overridden Google Drive folder ID
./scripts/upload-snapshot.sh --folder-id "1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OIvE2up0Y"
</details>

<details>
<summary>

# Upload Temporary Snapshots

</summary>

Uploads all temporary Odoo snapshot files and directories (stored in `~/.odoo-snapshots/.../archives` or `~/.odoo-tmp` when scheduled snapshot uploads fail due to key issues or connection errors) to the configured backup storage (Google Drive, Google Cloud Storage) based on `.env`. Once uploaded successfully, the local temporary files are automatically cleaned up.

```bash
# Upload all temporary snapshots for current service
./scripts/upload-temp-snapshots.sh

# Dry-run preview without uploading or deleting
./scripts/upload-temp-snapshots.sh --dry-run

# Upload temporary snapshots for all services
./scripts/upload-temp-snapshots.sh --all

# Upload temporary snapshots for a specific service name
./scripts/upload-temp-snapshots.sh --service fluidco-16

# Keep local temporary snapshots after successful upload
./scripts/upload-temp-snapshots.sh --keep-local
```

</details>

<details>
<summary>

# Cleanup Snapshot

</summary>

Inspects and cleans up older Odoo snapshots on Google Drive based on retention policy.

```bash
# List snapshots with total size and retention status without deleting
./scripts/cleanup-snapshot.sh -l

# Dry-run deletion simulation
./scripts/cleanup-snapshot.sh --dry-run

# Delete snapshots keeping the latest 10
./scripts/cleanup-snapshot.sh --keep 10 --force

# The snapshots kept on this host (not uploaded): list, simulate, clean up
./scripts/cleanup-snapshot.sh --local --list
./scripts/cleanup-snapshot.sh --local --dry-run
sudo ./scripts/cleanup-snapshot.sh --local --keep 3
```

**Snapshots kept on this host.** A snapshot that is not uploaded (no cloud storage set, or the upload failed) stays in `~/.odoo-snapshots/<service>/archives/snapshot-<service>.tar.zst-YYYYMMDD-HHMMSS/` with its `.sha256`. After each local snapshot, the snapshot tool keeps the newest `SNAPSHOT_LOCAL_MAX_BACKUPS` of them (default 5 in `.env.example`; empty keeps all), plus the newest one that passed a restore drill (`validate-snapshot.sh --file ... --publish` writes its `.validated.json` there). It never deletes a folder that holds any other file (reported instead) or an archive a process has open, such as a running drill or `upload-temp-snapshots.sh` (seen through `/proc`; run the manual cleanup with `sudo` so other users' processes are seen too). These are the only copies of those snapshots, so the limit is at least 1 and the manual cleanup asks before deleting. Snapshots on the Secondary VPS are not affected: there each deployment keeps a single `archives/snapshot-<service>.tar.zst`, replaced by the next one. Tested by `./tests/test_local_retention.sh`.

</details>

<details>
<summary>

# Generate Snapshot SSH Key

</summary>

Generates an ed25519 SSH key pair named `snapshot-$THIS_VPS_HOSTNAME-$TARGET_VPS_HOSTNAME` in `~/.ssh`, updates `.env`, and outputs the public key for manual installation on the Secondary VPS.

```bash
# Generate key interactively or using .env SNAPSHOT_REMOTE_HOST
./scripts/generate-snapshot-ssh-key.sh

# Specify target VPS host directly
./scripts/generate-snapshot-ssh-key.sh --target-host backup-vps.example.com
```

</details>

<details>
<summary>

# Generate Deploy RC SSH Key

</summary>

Generates an ed25519 SSH key pair named `deploy_rc-$THIS_VPS_HOSTNAME-$TARGET_VPS_HOSTNAME` in `~/.ssh`, updates `PRD_SSH_KEY` in `.env`, and outputs the public key for installation on the Remote Production VPS. Supports automatic remote provisioning via remote sudo admin.

```bash
# Generate key interactively or using .env PRD_SSH_HOST
./scripts/generate-deploy-rc-ssh-key.sh

# Provision automatically via remote administrator (prompts for password once via stdin, or pipe it)
./scripts/generate-deploy-rc-ssh-key.sh -a sysadmin

# Non-interactive provisioning via piped stdin
echo "$ADMIN_PASSWORD" | ./scripts/generate-deploy-rc-ssh-key.sh -a sysadmin --password-stdin

# Specify target VPS host directly
./scripts/generate-deploy-rc-ssh-key.sh --target-host prd-vps.example.com -a sysadmin
```

</details>

<details>
  <summary>

  # Snapshot Utilities

  </summary>

  See the example file to create the snapshot utility (`./scripts/example/snapshot.sh.example`).

  1. Copy the example file. This will export the service name from your cloned repository dirname.
      ```bash
      export SERVICE_NAME=$(basename "$PWD")
      cp ./scripts/example/snapshot.sh.example ./scripts/snapshot-$SERVICE_NAME.sh
      ```

  2. Edit your example file with your favorite text-editor (`vim` or `nano`, etc)
      ```bash
      vi ./scripts/snapshot-$SERVICE_NAME.sh
      ```

  3. You need to find (`ctrl + f`) the `enter` word to see which value should be changed

  4. Save the file and change the permission.
      ```bash
      sudo chmod 755 ./scripts/snapshot-$SERVICE_NAME.sh
      ```

  5. Create a soft-link to system-wide bin
      ```bash
      sudo ln -s $PWD/scripts/snapshot-$SERVICE_NAME.sh /usr/local/sbin/snapshot-$SERVICE_NAME
      ```

  6. Add a new crontab to run your script (You can skip this step and continue to step 7 if you don't want to use cron for automatic snapshot).
      ```bash
      export SERVICE_NAME=$(basename "$PWD")
      cat << EOF > ~/snapshot-$SERVICE_NAME
      SHELL=/bin/bash
      PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin

      27 */4 * * * root "/usr/local/sbin/snapshot-$SERVICE_NAME"

      EOF

      sudo mv ~/snapshot-$SERVICE_NAME /etc/cron.d/snapshot-$SERVICE_NAME
      sudo chown root:root /etc/cron.d/snapshot-$SERVICE_NAME
      sudo chmod 644 /etc/cron.d/snapshot-$SERVICE_NAME
      sudo systemctl restart cron
      ```

      > ⚠️ Replace `$SERVICE_NAME` to the value of your root repository name (`basename "$PWD"`).

  7. Rotate the logfile.
      > ⚠️ Make sure you are in the root repository.
      ```bash
      export SERVICE_NAME=$(basename "$PWD")
      sudo cat << EOF > ~/snapshot-$SERVICE_NAME
      /var/log/odoo/_utilities/snapshot-$SERVICE_NAME.log {
          rotate 4
          su root syslog
          olddir /var/log/odoo/_utilities/snapshot-$SERVICE_NAME.log-old
          weekly
          missingok
          #notifempty
          nocreate
          createolddir 775 odoo root
          renamecopy
          compress
          compresscmd /usr/bin/xz
          compressoptions -ze -T 0
          delaycompress
          dateext
          dateformat -%Y%m%d-%H%M%S
      }

      EOF

      sudo chown root:root ~/snapshot-$SERVICE_NAME
      sudo chmod 644 ~/snapshot-$SERVICE_NAME
      sudo mv ~/snapshot-$SERVICE_NAME /etc/logrotate.d/snapshot-$SERVICE_NAME
      ```

  8. You can setup Google Cloud Storage for automatic rotate snapshot file or use `logrotate` on Ubuntu.

  <details>
  <summary>

  ## Setup Google Cloud Storage as the storage of your snapshot

  </summary>

  Setup `google-cloud-cli` to move your backup file to Google Cloud using `gcloud storage`
  1. Prepare the key from service account for our server access to gcloud storage
     <details>
     <summary>
     The steps to prepare the service account
     </summary>

     1. Go to this page to get `gcs-backupper` key: https://console.cloud.google.com/iam-admin/serviceaccounts
     2. Then, click on your service account (example: gcs-backupper@ryumada.iam.gserviceaccount.com). You will be directed to the detail page of that service account.
     3. Click on the `Keys` tab.
     4. Create a new key by clicking `Add Key` button.
     5. Then click `Create new key` menu.
     6. Download the key as json file and move it to your server.
     7. Move your key file to that directory and set the owner of the keyfile to the user.

      </details>

  2. Install `google-cloud-cli` from GCP Official docs
     <details>
     <summary>
     Follow this docs for the guide:
     </summary>

     [Install the gcloud CLI  |  Google Cloud CLI Documentation](https://cloud.google.com/sdk/docs/install)
     </details>

  3. Activate the service account (auth using the json key)
     <details>
     <summary>
      The steps to activate the service account
     </summary>

     1. Move the `json` key file to the server using `scp`

         ```bash
         scp -P $YOUR_SSH_PORT /path/to/your/gcloud_service_account.json odoo@your-server-ip:/opt/.keys/gcloud_service_account.json
         ```

     2. Create a `keys` directory in `/opt` and set up the least permission to the storage.

        ```bash
        sudo mkdir /opt/.keys

        sudo chown $USER:$USER /opt/.keys
        # denied access for other user
        sudo chmod 750 /opt/.keys

        sudo chown $USER:$USER /opt/.keys/gcloud_service_account.json
        sudo chmod 440 /opt/.keys/gcloud_service_account.json
        ```

     3. Use Linux user that used for runnig the backup utility, normally the user is `odoo`

        ```bash
        sudo su odoo
        ```

     4. Activate the service account

        ```bash
        gcloud auth activate-service-account --key-file $JSON_KEY_FILE
        ```

        [gcloud auth activate-service-account  |  Google Cloud CLI Documentation](https://cloud.google.com/sdk/gcloud/reference/auth/activate-service-account)
     </details>

   4. Test your service account

      ```bash
      gcloud storage ls gs://$YOUR_GCS_BUCKET/
      ```

      The command will list objects available on `$YOUR_GCS_BUCKET` bucket.

      If the command show the list of files, it means that your service account is successfully authenticated.

   5. Setup object lifecycle and versioning to your bucket

      See this documentation to know how it's works:
      - https://cloud.google.com/storage/docs/lifecycle
      - https://cloud.google.com/storage/docs/object-versioning

  </details>

</details>

<details>
<summary>

# VSCode Server

</summary>

This utility installs and manages a systemd service for running VSCode Web Server (`code serve-web`) to assist in debugging Odoo deployments.

### Setup & Usage

1. Enable in `.env`:
    ```bash
    ENABLE_VSCODE_SERVER=Y
    VSCODE_SERVER_PORT=8000
    VSCODE_DIRECT_DOWNLOAD_URL=
    ```

2. Run `setup.sh` or run the installer script directly:
    ```bash
    sudo ./scripts/installer/install-code_server.sh
    ```

3. Restart service and retrieve authentication token:
   Executing the installer or the system-wide restart command will restart the service, extract the token from `journalctl`, and save it to your home directory:
    ```bash
    sudo /usr/local/sbin/restart-code_server
    cat ~/vscode-server-token.txt
    ```

4. Nginx HTTPS Proxy setup (optional):
   See `nginx-configurations/nginx_sites_available_vscode.example` for the reverse proxy template with WebSocket and CORS support.

5. Uninstalling / Disabling:
   Set `ENABLE_VSCODE_SERVER=` in `.env` and re-run `setup.sh`, or execute:
    ```bash
    sudo ./scripts/installer/uninstall-code_server.sh
    ```

</details>
