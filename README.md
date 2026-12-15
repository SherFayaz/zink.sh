# zink.sh

Soon we will updated it.

**Lean, self-hosted Odoo hosting for your own Ubuntu servers.** Create Odoo instances, attach git repositories, deploy on push, get HTTPS, backups, staging and self-healing, from a single command and with nothing else running on the server.

```bash
curl -fsSL https://raw.githubusercontent.com/fgtechnologysol/zink.sh/main/install.sh | sudo bash
```

> **Status: alpha (v0.1.0).** The logic is covered by automated tests (see [Testing](#testing)), but zink has **not yet been run against a real server**. Try it on a disposable Ubuntu VM first and treat the [assumptions](#assumptions-to-verify-on-a-real-server) as a checklist. Not affiliated with Odoo S.A.

## Why it is lean

There is no dashboard, API server, database, Redis or Ansible to run. zink is one Bash script plus an optional ~150-line Python webhook. Its state is plain files in `/etc/zink`. Each instance runs natively (no Docker) as its own Linux user, with a systemd unit, a `uv`-managed Python venv, a PostgreSQL role reached over a unix socket (no database passwords), and an nginx site.

## Quick start

```bash
sudo zink init --email you@example.com          # once per server (the installer does this for you)

sudo zink create acme --version 17.0 --domain odoo.acme.com --production
sudo zink repo add acme custom git@github.com:acme/odoo-addons.git      # prints a read-only deploy key
sudo zink repo add acme web https://github.com/OCA/web.git --branch 17.0
sudo zink modules install acme my_module,web_responsive
sudo zink webhook enable hooks.acme.com         # prints the GitHub webhook settings; now `git push` deploys
```

## What makes deploys fast and safe

| | |
|---|---|
| **Fetch before downtime** | `git fetch` and dependency checks happen while the instance keeps serving. Downtime is only checkout, upgrade and restart. |
| **Upgrade only what changed** | zink diffs the old and new commits, maps changed files to Odoo modules and runs `-u` on just those, never a blanket `-u all`. |
| **Skip unchanged dependencies** | Requirements are hashed; `uv pip install` runs only when they change. `uv` shares one wheel cache across all instances. |
| **Automatic rollback** | If the upgrade fails, or the instance is not healthy after restart (`/web/health`), code is reset to the previous commits and the service comes back. |
| **Pre-deploy backup** | Production instances are backed up before every deploy, so `zink rollback NAME --with-db` can restore data too. |
| **Queued pushes** | Webhook deploys wait on a per-instance lock instead of colliding. |

## Everything it does

```
zink create NAME --version 17.0 [--domain D] [--production]
zink repo add|list|remove          addons, OCA, Enterprise; per-repo deploy keys
zink deploy NAME [--modules a,b] [--core] [--no-backup]     zink rollback NAME [--with-db]
zink domain add|remove|list        nginx + Let's Encrypt (webroot, auto-renew, HTTP/2, HSTS)
zink config show|set|edit|history|restore     odoo.conf overrides, versioned; managed keys are locked
zink backup|backups|restore        pg_dump + incremental filestore; retention; optional rclone sync
zink staging NAME                  neutralised copy of production as NAME-stg
zink logs NAME [-f] [-e] [-g re]   journald, filterable (errors only, grep, since)
zink shell | odoo-shell | psql     as the instance user
zink tune [--apply]                re-balance workers and memory for this machine
zink health                        run every minute by a systemd timer
zink status | list | info | start | stop | restart | remove | production
```

### Efficiency details

- **Incremental backups.** Filestore snapshots use `rsync --link-dest`: unchanged files are hard links, so each daily snapshot costs only what changed. `ZINK_BACKUP_REMOTE` (any rclone remote: S3, SFTP, Hetzner Storage Box, ...) is synced afterwards and only new files are uploaded. Dumps are verified with `pg_restore -l`.
- **Instant staging.** `zink staging` clones the filestore with hard links (zero extra disk, takes seconds), copies the database, then runs `odoo-bin neutralize` so mail, crons and integrations are off. Odoo filestore files are content-addressed and immutable, so sharing inodes is safe.
- **Auto-tuned resources.** Workers, cron threads and memory limits are computed from CPU count, RAM and the number of instances (about 70% of RAM split between them, capped at 2×cores+1). Non-production instances are capped at 2 workers. Override anything with `zink config set`.
- **Self-healing.** A health timer probes every running instance; three consecutive failures restart it and send an alert (`ZINK_ALERT_WEBHOOK`, Slack-compatible, de-duplicated hourly). Disk usage over 90% also alerts.
- **Logs without logrotate.** Odoo logs to journald.

### Security model

- One Linux user and one PostgreSQL role per instance; the database manager is hidden (`list_db = False`, `dbfilter` pinned) and the master password is random.
- Deploy keys are per-repo, ed25519, meant to be added as **read-only**. SSH host keys are trusted on first use.
- The webhook only accepts requests with a valid HMAC-SHA256 signature, listens on localhost, and never passes payload data to a shell.
- State files holding passwords are mode 600. systemd units use `NoNewPrivileges`, `PrivateTmp`, `ProtectHome` and `ProtectSystem=full`.
- Security-sensitive `odoo.conf` keys (paths, ports, master password, database settings) cannot be overridden.

## Requirements

Ubuntu 24.04 or newer (22.04 may work), root access, ports 80/443, and DNS for any domain you add. Supports Odoo 16.0 to 19.0, Community and Enterprise. Single server for now.

## Configuration

`/etc/zink/zink.conf`: `ZINK_EMAIL`, `ZINK_KEEP` (backups kept, default 7), `ZINK_ALERT_WEBHOOK`, `ZINK_BACKUP_REMOTE`. Python versions per Odoo release can be overridden with `ZINK_PYTHON_16` ... `ZINK_PYTHON_19`.

## Testing

```bash
bash tests/test_lib.sh      # 48 checks: tuning, config rendering, addons-path order, changed-module detection, webhook routing and HMAC
bash tests/test_deploy.sh   # 30 checks: full deploy, no-op, dependency change, failed upgrade, unhealthy start, rollback (stubbed systemd/Odoo, real git)
shellcheck -x zink install.sh tests/*.sh
```

## Assumptions to verify on a real server

These come from my reading of Odoo and Ubuntu behaviour and are not yet proven by running on a server:

1. Python versions: 3.10 for Odoo 16/17, 3.11 for 18/19 (downloaded by `uv`). Adjust with `ZINK_PYTHON_*` if requirements fail to install.
2. Odoo 16 uses `longpolling_port` and `/longpolling`; 17+ use `gevent_port` and `/websocket`.
3. `/web/health` exists on all supported versions (used for health checks).
4. `odoo-bin neutralize` exists (a minimal SQL fallback is included).
5. The patched `wkhtmltopdf` 0.12.6.1-3 `jammy` package installs on your Ubuntu release.
6. `ProtectSystem=full` does not interfere with your addons.

## Roadmap

Web dashboard and API on top of the same engine · multi-server over SSH · per-instance metrics · cloud-provider integration for servers and DNS · versioned releases.

## License

MIT. See [LICENSE](LICENSE).
