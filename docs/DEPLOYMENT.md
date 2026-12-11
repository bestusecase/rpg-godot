# Systemd and Caddy deployment

For the end-to-end operator procedure — host provisioning, DNS/TLS, email
sender and domain choices, secret storage and rotation, deploy/rollback
decisions, backup drills, incidents, and crash/reboot recovery — start with
[`RUNBOOK.md`](RUNBOOK.md). This document is the configuration reference for
the units, Caddyfile, installer, and deploy state machine.

This is the operator runbook for the online stack:

- **Caddy** is the only public listener. It obtains and renews certificates
  automatically and serves HTTPS for the portal/API and WSS for the game.
- **systemd** supervises three unprivileged services: the Godot dedicated
  server, the auth/portal service, and the data-deploy worker.
- Every backend binds a loopback address. No service except Caddy has a public
  socket, and the data-deploy worker has no socket at all.
- There is **no public deployment webhook**. Content only moves forward when the
  worker fetches Git, validates a pack, and swaps `state.json` under a file lock.

The checked-in configuration lives in [`deploy/`](../deploy/).

## Topology

| Public name | Caddy site | Upstream | Protocol |
| --- | --- | --- | --- |
| `RPG_PORTAL_DOMAIN` | portal/API | `127.0.0.1:8081` | HTTPS → plaintext loopback HTTP |
| `RPG_GAME_DOMAIN` | game | `127.0.0.1:9100` | WSS → plaintext loopback WebSocket |
| — | ops diagnostics | `127.0.0.1:9101` | loopback admin socket, read-only `status` |
| — | data-deploy | none | pull-only Git worker, no listener |
| — | failure alerts | — | systemd `OnFailure` → `ops alert` → SMTP |

Caddy's own admin API is pinned to `127.0.0.1:2019` and is used by
`systemctl reload caddy`. It is never proxied. The game admin socket rejects a
non-loopback bind at startup, and the auth service rejects a non-loopback
listen address at startup, so a misconfigured unit fails closed instead of
exposing a backend.

## What the operator must provision

1. **DNS.** Two hostnames (portal and game) pointing at the host. Caddy obtains
   certificates over ACME once these resolve.
2. **Caddy** with write access to `/var/lib/caddy` and ports 80/443. Set
   `RPG_PORTAL_DOMAIN`, `RPG_GAME_DOMAIN`, and `RPG_TLS_EMAIL` in Caddy's
   environment (for example `/etc/default/caddy` or a systemd drop-in).
3. **Binaries** at the documented paths:
   `/usr/local/bin/portal`, `/usr/local/bin/rpg-godot-server`,
   `/usr/local/bin/data-deploy`, `/usr/local/bin/ops`, and
   `/usr/local/bin/godot`.

   `ops` and `data-deploy` are operator tools built from this repository; the
   signed release covers the game server, clients, and launcher, not these
   binaries. Rebuild and reinstall them from the same revision whenever their
   packages (`services/ops`, `services/observability`, `services/data-deploy`)
   change. A code deploy only installs the server and portal, so an operator
   fix in `ops` does not reach the host by deploying a new tag.
4. **The project** at `/srv/rpg-godot`, readable by the `rpg-godot` user. The
   installer creates a writable `/srv/rpg-godot/.godot` for Godot's import
   cache when running from a checkout. The exported dedicated server embeds its
   PCK, so the unit does not pass `--path` and the server does not read the
   checkout at runtime.
5. **A private join code** and, if email delivery is enabled, the mail
   transport configuration. Replace the placeholders in
   `/etc/rpg-godot/auth.env` and `/etc/rpg-godot/alert.env`. Never commit a
   filled-in env file.
6. **A read-only Git deploy key** for the worker. Put it where the
   `rpg-godot-client` user can read it (for example an `IdentityFile` in that
   user's SSH config) and set `DATA_DEPLOY_REPO` in
   `/etc/rpg-godot/deploy.env`.
7. **An encrypted backup key and off-site destination.** Generate 32 random
   bytes into `/etc/rpg-godot/backup.key` (root:rpg-godot, `0640`), keep a
   second copy outside the VPS, and configure a private S3-compatible bucket in
   `deployment.backup` plus its credentials in `/etc/rpg-godot/backup.env`.
   Without these, `ops deploy code` refuses at preflight. See
   [Encrypted off-site backups](#encrypted-off-site-backups).
8. **A database backup** before changing binaries, because the auth service is
   the only migration authority and runs migrations at startup. The code-deploy
   preflight now takes one automatically.

## Install

```sh
sudo ./deploy/install.sh            # users, directories, units, examples
sudo ./deploy/install.sh --start    # also start the services
```

The installer is idempotent. It keeps existing env files, `ops.json`, and
`Caddyfile` unless `--force` is passed. It never writes a real secret: the
installed files contain placeholders.

It creates:

| Path | Owner:group | Mode | Purpose |
| --- | --- | --- | --- |
| `/srv/rpg-godot` | `root:rpg-godot` | `0750` | read-only game checkout |
| `/srv/rpg-godot/.godot` | `rpg-godot:rpg-godot` | `0750` | the only writable path in the checkout: Godot's import cache |
| `/var/lib/rpg-godot` | `rpg-godot:rpg-godot` | `0750` | auth data and SQLite database |
| `/var/lib/rpg-godot/snapshots` | `rpg-godot:rpg-godot` | `0750` | consistent SQLite snapshots before code deploys |
| `/var/lib/rpg-godot/backups` | `rpg-godot:rpg-godot` | `0750` | encrypted backup staging and lock |
| `/var/lib/rpg-godot/backups/offsite` | `rpg-godot:rpg-godot` | `0750` | local rehearsal destination |
| `/var/lib/rpg-godot/builds` | `rpg-godot:rpg-godot` | `0750` | previous-build backups for rollback |
| `/var/lib/rpg-godot-server` | `rpg-godot:rpg-godot` | `0750` | game server `HOME` and Godot user cache |
| `/var/lib/rpg-deploy` | `rpg-godot-client:rpg-godot` | `0750` | worker mirror, packs, `state.json` |
| `/srv/rpg-releases` | `root:rpg-godot` | `0750` | operator-prepared verified release directories |
| `/etc/rpg-godot` | `root:rpg-godot` | `0750` | env files, `alert.env`, and `ops.json` |
| `/etc/systemd/system/rpg-godot-*.service` | `root:root` | `0644` | units |
| `/etc/caddy/Caddyfile` | `root:caddy` | `0644` | public TLS/proxy config |

The deploy worker runs as `rpg-godot-client` because it executes validation
builds against fetched content. The game server runs as `rpg-godot` and reads
the activated pack through the shared `rpg-godot` group. The auth service runs
as `rpg-godot` and is the only writer of the online database.

After installing, edit the env files and start:

```sh
sudoedit /etc/rpg-godot/auth.env
sudoedit /etc/rpg-godot/server.env
sudoedit /etc/rpg-godot/deploy.env
sudoedit /etc/rpg-godot/backup.env
sudoedit /etc/rpg-godot/alert.env

sudo systemctl start rpg-godot-auth rpg-godot-deploy
sudo systemctl start rpg-godot-server
sudo systemctl start rpg-godot-healthcheck.timer
sudo systemctl start rpg-godot-backup.timer
sudo systemctl reload caddy
```

## Units

| Unit | Role | Restart policy |
| --- | --- | --- |
| `rpg-godot-auth.service` | auth/portal on `127.0.0.1:8081` | `on-failure`, `RestartSec=2s`, 5 starts / 60s |
| `rpg-godot-server.service` | game on `127.0.0.1:9100`, admin on `127.0.0.1:9101` | `on-failure`, `RestartSec=3s`, 10 starts / 60s |
| `rpg-godot-deploy.service` | pull-only content worker | `on-failure`, `RestartSec=10s`, 5 starts / 120s |
| `rpg-godot-healthcheck.service` + `.timer` | `ops status --json` every minute | oneshot, retried by the timer |
| `rpg-godot-backup.service` + `.timer` | `ops backup --json` daily | oneshot, failed run alerts and the timer retries |
| `rpg-godot-alert@.service` | `ops alert crash <unit>` via `OnFailure` | oneshot, deduplicated email |

All three long-running units:

- declare `Wants=network-online.target` and `After=network-online.target` so
  they start after boot networking is usable;
- run as an unprivileged `User=`/`Group=` with `NoNewPrivileges=yes`,
  `PrivateTmp=yes`, `ProtectSystem=strict`, `ProtectHome=yes`, and a restricted
  address-family set;
- log stdout and stderr to journald with a stable `SyslogIdentifier`;
- have a graceful `TimeoutStopSec` and a bounded start-limit window so a crash
  loop stops instead of spinning forever.

`rpg-godot-server.service` waits for `rpg-godot-auth.service` so character
entry is not attempted against a service that has not bound its socket.

### Health checks

`rpg-godot-healthcheck.timer` runs after two minutes and then every minute. It
executes `/usr/local/bin/rpg-godot-healthcheck`, which reads
`/etc/rpg-godot/ops.json` and delegates to the ops CLI with alerting enabled:

```sh
/usr/local/bin/ops status --config /etc/rpg-godot/ops.json --notify --json
```

Auth exposes `GET /health` (readiness), `GET /health/ready` (the same
readiness contract), and `GET /health/live` (process liveness without touching
SQLite). A readiness failure returns HTTP 503 and makes the ops report exit
non-zero. The game admin document carries the same split as
`health.liveness` / `health.readiness`; the ops report copies it into
`liveness`, `readiness`, and `readiness.checks`. Unknown player count remains
the fail-closed exit code `2`.

The installed `ops.json` deliberately omits the optional `services` map. That
map is for the ops CLI's own PID-file control mode; systemd owns these process
lifecycles, so probing absent PID files would report a false degradation. The
health check therefore relies on the live auth health endpoint, the game admin
socket, the database, and the deploy state — all of which the running services
publish. To use `ops start/stop/restart` instead of systemd, add a `services`
map from [`services/ops/README.md`](../services/ops/README.md) and do not
enable the units.

The ops CLI is the single health authority. It probes the auth health endpoint,
the game admin socket, the auth database, the data-deploy state, autosave
freshness, and content version. It exits `2` when the
connected-player count is unknown, `1` when a surface is degraded, and `0` when
healthy. A failed timer run is visible with:

```sh
systemctl status rpg-godot-healthcheck.service
journalctl -u rpg-godot-healthcheck.service
```

The wrapper has no retry loop and no fallback status. It fails closed.

## Caddy

[`deploy/Caddyfile`](../deploy/Caddyfile) has two sites and a global block:

- `email` sets the ACME account; automatic HTTPS is left at its default, so
  Caddy obtains and renews certificates for both names.
- `admin 127.0.0.1:2019` keeps Caddy's API loopback-only for reloads.
- The portal site pins TLS 1.2/1.3, adds HSTS and `nosniff`, compresses API
  responses, and proxies to `127.0.0.1:8081`.
- The game site pins the same TLS versions and proxies WebSocket upgrades to
  `127.0.0.1:9100` with `flush_interval -1`, no streaming read/write or
  response-header deadline, and `stream_close_delay 5m` so a reload does not
  disconnect every player at once.
- The portal site explicitly returns `404` for `/hooks*`, `/webhook*`,
  `/deploy*`, and `/api/v1/deploy*`. The worker has no HTTP listener, so there
  is nothing else a webhook could reach.

Validate and reload:

```sh
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
sudo systemctl reload caddy
```

A reload applies the new configuration without terminating existing WebSocket
tunnels immediately: the old config stays alive for the
`stream_close_delay 5m` window. If validation fails, the running config is
unchanged.

## Operator runbook

### Daily status

```sh
systemctl is-active rpg-godot-auth rpg-godot-server rpg-godot-deploy
systemctl list-timers rpg-godot-healthcheck.timer rpg-godot-backup.timer
/usr/local/bin/ops status --config /etc/rpg-godot/ops.json
```

Use `--json` for scripts. Exit code `2` means the player count is unknown: do
not treat it as zero.

### Logs

```sh
journalctl -u rpg-godot-auth -u rpg-godot-server -u rpg-godot-deploy -f
journalctl -u rpg-godot-server --since "10 min ago"
```

Every service emits JSON Lines to stdout/stderr (journald under systemd) with
`time`, `level`, `service`, `event`, and optional `correlation_id` and diagnostic
fields. The game server keeps its legacy `SERVER READY` / `SERVER JOIN` markers
for the launcher and WSS harness and adds a `service`/`event` JSON record for the
same transitions. Auth, ops, backup, deploy, and data-deploy use the shared
redacting logger.

Passwords, session/game/reconnect/run tokens, verification/reset tokens, join
codes, API keys, Authorization headers, cookies, URL credentials, and
`password=`-style assignments are replaced with `[REDACTED]` before a record or
alert email reaches a writer. Request bodies are not logged. Key IDs and
fingerprints remain visible so operators can identify a backup or release
without exposing key material.

Set `RPG_LOG_LEVEL` to `debug`, `info` (default), `warn`, or `error`. Filter by
event and service:

```sh
journalctl -u rpg-godot-auth -o cat | jq 'select(.event == "auth_panic")'
journalctl -u rpg-godot-server -o cat | jq 'select(.level == "error")'
```

### Restart one service

```sh
sudo systemctl restart rpg-godot-server
sudo systemctl restart rpg-godot-auth
sudo systemctl restart rpg-godot-deploy
```

The game server keeps the town and durable state in auth; a restart is safe.
Auth restarts invalidate no durable character state, but connected game
sessions lose their run-token requests during the gap. Restarting auth while
players are connected is acceptable but causes autosave retries; prefer a quiet
window.

### Content rollback

Rollback is a worker operation, not a web request:

```sh
/usr/local/bin/ops rollback content --config /etc/rpg-godot/ops.json
```

It delegates to data-deploy, which owns `state.json` and its lock. Run it again
to roll forward.

### Code deploy (empty server only)

Code deploys replace the Godot server and auth binaries. They are allowed only
while the authoritative player count is a known zero. Follow this sequence:

1. Build and publish a tagged release (see [`RELEASES.md`](RELEASES.md)).
2. Copy the verified release directory to the VPS, for example
   `/srv/rpg-releases/v0.2.0`. It must contain `release-manifest.json`, the
   Linux server artifact named by its `server` entry, and the `portal` auth
   binary. Keep the directory root-owned and not writable by `rpg-godot`.
3. Confirm the release identity and artifact hashes:

   ```sh
   player-launcher release verify \
     --manifest /srv/rpg-releases/v0.2.0/release-manifest.json \
     --signature /srv/rpg-releases/v0.2.0/release-manifest.json.sig \
     --artifact-dir /srv/rpg-releases/v0.2.0
   ```

4. Start the deploy only in a quiet window. The `offsite_backup` stage reads
   S3 credentials from `/etc/rpg-godot/backup.env`, which a plain `sudo` shell
   does not load. Run the command under `systemd-run` with the same env files as
   the service units so the secret carrier is present:

   ```sh
   sudo systemd-run --wait --pipe --unit=rpg-godot-code-deploy \
     --property=EnvironmentFile=/etc/rpg-godot/ops.env \
     --property=EnvironmentFile=/etc/rpg-godot/backup.env \
     --property=EnvironmentFile=/etc/rpg-godot/alert.env \
     /usr/local/bin/ops deploy code \
       --config /etc/rpg-godot/ops.json \
       --release-dir /srv/rpg-releases/v0.2.0 \
       --yes
   ```

The orchestrator performs this state machine:

| Stage | Action |
| --- | --- |
| `guard` | One admin-socket probe. Any player refuses. An unreachable socket or missing count is treated as occupied. |
| `autosave` | Wait for a completed town autosave with no pending/in-flight write. A player joining refuses. |
| `snapshot` | `VACUUM INTO` a standalone SQLite snapshot, run `PRAGMA integrity_check`, and compare schema versions. |
| `offsite_backup` | Encrypt the snapshot and upload it to the configured off-site destination, then rotate old objects. A failure aborts before any service stops. |
| `stop` | Stop `rpg-godot-server.service`, then `rpg-godot-auth.service`. |
| `backup` | Copy the installed binaries into `/var/lib/rpg-godot/builds/<operation>/`. |
| `install` | Atomically install the release server and auth binaries. |
| `migrate` | Run the new auth binary with `-migrate-only` against the stopped database. |
| `start` | Start auth, then the game server. |
| `health` | Probe `/health` and the game admin socket; assert expected build, protocol, and content version. |

On a migration or health failure the orchestrator stops the services, restores
the previous binaries and the SQLite snapshot, starts the services, and checks
the previous build's identity before reporting `rolled_back`. A rollback that
fails is reported as `failed`; it is never presented as success.

Every step is appended and fsynced to `/var/lib/rpg-godot/deploy-journal.jsonl`
before it runs. If a deploy is interrupted, a second `deploy code` refuses to
start and tells you to recover:

```sh
sudo /usr/local/bin/ops deploy status --config /etc/rpg-godot/ops.json
sudo /usr/local/bin/ops deploy recover --config /etc/rpg-godot/ops.json --yes
```

`deploy status` prints the latest operation and its stages. `deploy recover`
uses the snapshot and binary backups recorded in the journal. The journal
contains paths, never credentials or secrets.

Exit codes are `0` for a healthy new build or successful recovery, `1` when
the deploy or rollback failed, `2` when the deploy refused because players may
be connected, and `3` for usage or configuration errors. Do not override a
refusal manually; wait until the server is empty and the admin socket reports a
known zero.

The auth service also accepts `-migrate-only` with `-db <path>`. It opens no
listener, applies pending migrations, prints `schema_version=<n>`, and exits.
This is the migration step the orchestrator uses; it is not a public command.

### Encrypted off-site backups

Backups are taken in two situations:

1. **Before every code deploy.** The `offsite_backup` stage runs after the
   SQLite snapshot and before any service stops. `ops deploy code` fails at
   preflight if the key or destination is not configured.
2. **Daily.** `rpg-godot-backup.timer` runs `rpg-godot-backup.service`
   (`ops backup --config /etc/rpg-godot/ops.json --json`) with `OnCalendar=daily`,
   `Persistent=true`, and a randomised delay.

The backup is a `VACUUM INTO` snapshot, which includes committed WAL frames,
followed by `PRAGMA integrity_check`. It is encrypted before it leaves the
host: AES-256-CTR with an HMAC-SHA256 tag over the header and ciphertext, using
keys derived from one 32-byte master key. The plaintext staging file is removed
immediately after encryption; only the authenticated `.rpgbak` object is
uploaded. The header records a non-secret key fingerprint, reported as
`key_id`.

#### Key management

The key is never in the repository or `ops.json`. The installed service reads
`/etc/rpg-godot/backup.env` (root:rpg-godot `0640`) and resolves the key from:

- `RPG_BACKUP_KEY_FILE` (recommended; overrides the config path), or
- `RPG_BACKUP_KEY` (inline 32 raw bytes, 64 hex characters, or base64).

Create it once and keep a second copy **outside the VPS** (password manager,
hardware token, or sealed envelope). Backups that can only be decrypted by a
key that lived on the lost VPS are not recoverable:

```sh
sudo sh -c 'umask 0077; openssl rand 32 > /etc/rpg-godot/backup.key'
sudo chown root:rpg-godot /etc/rpg-godot/backup.key
sudo chmod 0640 /etc/rpg-godot/backup.key
```

The key is never written to the deploy journal, a report, or a log. A report
contains only `key_id`, the first 8 bytes of SHA-256(key) as hex. Rotating the
key means starting a new key file, keeping the old key available until every
backup encrypted under it has aged out of retention, and passing
`--backup-key-file <old-key>` to drill those older objects.

#### Destination and credentials

Set `deployment.backup.destination` to `s3` in `/etc/rpg-godot/ops.json` and
fill in the endpoint, region, private bucket, prefix, and path style. S3
credentials are read only from the environment in
`/etc/rpg-godot/backup.env`:

```sh
AWS_ACCESS_KEY_ID=...
AWS_SECRET_ACCESS_KEY=...
# AWS_SESSION_TOKEN=...
```

Use a bucket-scoped key limited to `PutObject`, `GetObject`, `ListBucket`, and
`DeleteObject` in that prefix. `local` is available for tests and rehearsal but
is not off-site; do not use it for the public VPS.

#### Retention

Retention is 30 days by default (`deployment.backup.retention_days`). Objects
are named `auth-<UTC timestamp>-<operation>.rpgbak`. Rotation runs under the
same exclusive `.backup.lock` as deploy preflight and restore drills. It
deletes only parseable names whose filename timestamp is older than the
window, ignores unknown objects, and always keeps the newest backup. A partial
or failed rotation marks the run failed and alerts; the new object remains.

#### Restore drill

Run a drill after the first backup, after changing the key, and on a regular
operator cadence:

```sh
sudo systemd-run --wait --pipe --unit=rpg-godot-restore-drill \
  --property=User=rpg-godot \
  --property=EnvironmentFile=/etc/rpg-godot/ops.env \
  --property=EnvironmentFile=/etc/rpg-godot/backup.env \
  /usr/local/bin/ops backup restore-drill --config /etc/rpg-godot/ops.json
```

It downloads the newest object (or `--backup-from <name>`), authenticates
before writing any plaintext, restores into a scratch directory, opens it
read-only, and verifies integrity, accounts, living characters, the dormant
`dead_characters` count, town state (`world_state`), content versions, the
active content version, schema version, hash, and size against the encrypted
manifest. It prints `scratch_restore: true` and the observed counts, then
removes the scratch database. Any mismatch prints both values and exits
nonzero.

#### Daily cron alternative

If systemd timers are unavailable, run the same CLI from root's or the service
user's crontab. Keep secrets in a root-owned env file, not on the command line:

```cron
15 3 * * * rpg-godot /usr/local/bin/ops backup --config /etc/rpg-godot/ops.json --json >> /var/log/rpg-godot/backup.log 2>&1
```

Provide variables from `/etc/rpg-godot/backup.env` through the cron daemon's
environment or a wrapper that sources the file. The CLI's exit code is the
alert trigger; configure cron mail or an external monitor on a nonzero exit.

#### Failure alerts

Every failure path writes one structured JSON event to stderr (journald under
systemd). Email is sent through the provider in `/etc/rpg-godot/alert.env` for:

- a crash or failed exit (systemd `OnFailure` runs `ops alert crash <unit>`);
- a failed backup or restore drill;
- a failed or rolled-back code deploy;
- an unexpected auth request error or recovered HTTP panic.

The optional `deployment.backup.alert_webhook_url` (or secret-friendly
`RPG_BACKUP_ALERT_WEBHOOK`) and `deployment.backup.alert_command` still receive
the same JSON document. The event contains only the event name, service,
message, timestamp, and non-secret context such as destination or operation. It
never contains the backup key, S3/SMTP credentials, tokens, cookies, or
database rows.

`RPG_ALERT_EMAIL` selects the operator mailbox, `RPG_SMTP_*` selects the relay,
and `RPG_ALERT_STATE_FILE=/var/lib/rpg-godot/alerts.json` persists deduplication
across processes. A repeated unresolved fingerprint inside
`RPG_ALERT_DEDUPE_WINDOW` (default `15m`) updates a count without sending another
message, so a crash loop cannot flood the mailbox. The health timer sends one
recovery email when auth, the game server, the worker, and the health verdict
are healthy again. A successful backup or code deploy clears its own failure
lane and sends a recovery message.

Test alert delivery without waiting for a failure:

```sh
sudo systemd-run --wait --pipe --unit=rpg-godot-alert-test \
  --property=User=rpg-godot \
  --property=EnvironmentFile=/etc/rpg-godot/ops.env \
  --property=EnvironmentFile=/etc/rpg-godot/alert.env \
  /usr/local/bin/ops alert crash rpg-godot-auth --json
sudo systemd-run --wait --pipe --unit=rpg-godot-alert-test-recover \
  --property=User=rpg-godot \
  --property=EnvironmentFile=/etc/rpg-godot/ops.env \
  --property=EnvironmentFile=/etc/rpg-godot/alert.env \
  /usr/local/bin/ops alert recover rpg-godot-auth --json
```

The first command normally sends one email; the second sends one recovery
email. Repeating immediately is suppressed by the state file.

```sh
journalctl -u rpg-godot-backup.service --since "2 days ago"
systemctl list-timers rpg-godot-backup.timer
```

### Admin operations

`ops admin` is the SSH-only administration surface. It has no public HTTP
route, no game RPC, and no new listener. The auth service remains the only
service writer and migration authority; the admin CLI is the explicit local
operator exception and uses SQLite `BEGIN IMMEDIATE` transactions.

Grant administration by email only; the first registrant is never privileged:

```sh
sudo -u rpg-godot /usr/local/bin/ops admin grant owner@example.com \
  --actor owner@example.com --role owner --config /etc/rpg-godot/ops.json
sudo -u rpg-godot /usr/local/bin/ops admin grant support@example.com \
  --actor owner@example.com --role operator --config /etc/rpg-godot/ops.json
sudo -u rpg-godot /usr/local/bin/ops admin grants \
  --actor owner@example.com --config /etc/rpg-godot/ops.json
```

The first grant on an empty `admin_users` table is an explicit owner bootstrap.
Every action writes an `admin_audit_log` row with actor, action, target, result,
and time. Set `RPG_OPS_ADMIN_ACTOR` in the operator environment when running
commands from a hardened shell instead of passing `--actor`.

#### Account recovery and deletion

```sh
# Revoke sessions and unused game tokens, then write a one-hour reset code.
sudo -u rpg-godot /usr/local/bin/ops admin account recover player@example.com \
  --actor owner@example.com --revoke-sessions --force-reset \
  --reset-link-file /var/lib/rpg-godot/reset-player.code --config /etc/rpg-godot/ops.json

# Destructive deletion requires --yes and an owner actor.
sudo -u rpg-godot /usr/local/bin/ops admin account delete player@example.com \
  --actor owner@example.com --yes --config /etc/rpg-godot/ops.json
```

Deletion removes living characters, selections, online leases, sessions, game
handoff tokens, email/reset tokens, and private character-audit rows. It
**retains** the dormant historical `dead_characters` rows (display name and
death time only, never an email or account id); nothing writes them any more.
It also retains the admin audit row. The raw reset code exists only in the operator's `0600` file and is
never printed, logged, or written to the audit row. There is deliberately no
self-service account-deletion endpoint.

#### Town reset and dormant-row inspection

```sh
# Refuses if a player is connected or the player count is unknown.
sudo -u rpg-godot /usr/local/bin/ops admin town reset \
  --actor owner@example.com --config /etc/rpg-godot/ops.json

sudo -u rpg-godot /usr/local/bin/ops admin archive list \
  --actor owner@example.com --config /etc/rpg-godot/ops.json
sudo -u rpg-godot /usr/local/bin/ops admin archive show Ayla \
  --actor owner@example.com --config /etc/rpg-godot/ops.json
sudo -u rpg-godot /usr/local/bin/ops admin audit list \
  --actor owner@example.com --config /etc/rpg-godot/ops.json
```

`admin archive list`/`show` are read-only operator views of the dormant
historical `dead_characters` rows; the game does not add new ones.

`town reset` deletes `world_state.town_timeline`; the game server rebuilds the
default town on the next load. Restart `rpg-godot-server` after the reset if it
is already running so it reloads the cleared timeline. `--force` is the only
override.

#### Live database restore

A restore drill proves a backup is usable. A live restore replaces the auth
database, so stop both writers first:

```sh
sudo systemctl stop rpg-godot-server rpg-godot-auth
sudo -u rpg-godot /usr/local/bin/ops admin restore \
  --actor owner@example.com --yes --config /etc/rpg-godot/ops.json
sudo systemctl start rpg-godot-auth rpg-godot-server
```

The command verifies the decrypted database against its encrypted manifest,
copies the current database to `<db>.pre-restore-<UTC timestamp>` (mode `0600`),
removes stale `-wal`/`-shm` sidecars, and installs the restored file
atomically. It refuses while a configured auth or game service is alive unless
`--force` is passed. A backup taken before migration `009_admin.sql` does not
contain the admin allowlist; re-bootstrap an owner grant after restoring it.

Deploy status, backup/restore-drill, and local service control are also
available under the namespace and are audited identically:

```sh
sudo /usr/local/bin/ops admin deploy status \
  --actor owner@example.com --config /etc/rpg-godot/ops.json
sudo /usr/local/bin/ops admin backup create \
  --actor owner@example.com --config /etc/rpg-godot/ops.json
sudo /usr/local/bin/ops admin service restart auth \
  --actor owner@example.com --config /etc/rpg-godot/ops.json
```

### Certificate problem

```sh
journalctl -u caddy --since "30 min ago"
curl -I https://$RPG_PORTAL_DOMAIN/health
```

Check DNS, ports 80/443, and that both hostnames resolve. Caddy renews
automatically; never copy a certificate into the repository.

### Health-check failure

1. Run the ops command manually and read `errors`.
2. If `connected_players` is `null`, the game admin socket is unreachable;
   check `rpg-godot-server` and `--admin-port=9101`.
3. If auth is degraded, check `journalctl -u rpg-godot-auth` and the database
   schema version.
4. If the worker is stale, check its Git credentials and the last poll time in
   `ops status --json`.

## Validation without a VPS

The deployment configuration is tested locally, without root, Caddy, or a
public hostname:

```sh
cd tests/deploy
gofmt -l .        # must print nothing
go vet ./...
go test ./...

# Optional if systemd is installed:
systemd-analyze verify ../../deploy/systemd/*.service ../../deploy/systemd/*.timer

# Optional if Caddy is installed:
caddy validate --config ../../deploy/Caddyfile --adapter caddyfile
```

`systemd-analyze verify` reports the unit's `ExecStart` binaries as missing on a
workstation or CI runner that has not installed them; that is expected. The Go
tests parse the same unit files and assert restart policy, start limits,
`network-online.target`, the unprivileged user, journald logging, hardening, and
loopback-only binds. CI stubs the documented binary paths before running
`systemd-analyze verify` so syntax and dependency errors still fail the build.

The Go test suite covers:

- **Fake supervision.** It parses `Restart=`, `RestartSec=`, and the start-limit
  window and simulates clean exits, crash loops, and spaced crashes, asserting
  that a clean exit is not restarted, a burst stops the service, and spaced
  failures keep restarting.
- **Caddyfile policy.** A strict parser and a golden tree assert automatic
  HTTPS, TLS 1.2/1.3, loopback-only upstreams, WebSocket upgrade forwarding and
  streaming timeouts, a loopback admin API, and the 404 webhook guard. If
  `caddy` is installed, `caddy validate` runs as an additional test.
- **Local TLS/WSS.** A generated self-signed certificate terminates TLS in a
  local reverse proxy built from the parsed Caddyfile routes. A real WebSocket
  client upgrades, exchanges a frame, and proves HTTPS works, while a plaintext
  request to the public port is rejected. Every backend address is asserted to
  be a loopback plaintext listener.

The ops module additionally covers the code-deploy state machine with a fake
systemd supervisor, fake migration and health commands, and a temporary SQLite
database. See [`services/ops/README.md`](../services/ops/README.md#tests).

The cross-service gate runs these deployment scenarios next to the real auth,
WSS, content, and launcher paths:

```sh
./scripts/integration/run.sh --category deployment
```

See [`INTEGRATION.md`](INTEGRATION.md) for the full matrix and CI wiring.

### Acceptance harness for a real VPS

The local tests above never need a public host. The separate acceptance harness
collects the read-only checks from a real deployment and writes a named
PASS/FAIL/SKIP report plus JSON:

```sh
scripts/acceptance/vps.sh --self-test     # no VPS required
scripts/acceptance/vps.sh --dry-run       # print the planned live checks
sudo systemd-run --wait --pipe --unit=rpg-godot-acceptance \
  --property=EnvironmentFile=/etc/rpg-godot/ops.env \
  --property=EnvironmentFile=/etc/rpg-godot/backup.env \
  --property=EnvironmentFile=/etc/rpg-godot/alert.env \
  /bin/bash "$PWD/scripts/acceptance/vps.sh" \
  --config /etc/rpg-godot/ops.json \
  --release-dir /srv/rpg-releases/<tag> \
  --portal-url https://<portal-host>/health \
  --game-url https://<game-host>/ \
  --json-out /var/lib/rpg-godot/acceptance/vps-<tag>.json
```

The env files are required because the report includes the encrypted backup
restore drill, which reads the S3 credentials and key path the service units
load. Running the harness from a bare root shell makes that check fail at
credential lookup.

It runs `ops status`, the player-count and content-version checks, the deploy
journal check, the code-deploy confirmation gate, an opt-in occupied-guard
check, the encrypted backup restore drill, and optional TLS, loopback, and disk
checks. It does not mutate production by default. The human-observed half is
recorded in [`acceptance/VPS_ACCEPTANCE.md`](acceptance/VPS_ACCEPTANCE.md); the
operator procedure is [`RUNBOOK.md`](RUNBOOK.md).

## Player launcher on Linux desktops

Players install the launcher with `packaging/linux/install.sh`; the per-user
install, upgrade and uninstall behaviour (XDG layout, `--prefix` override,
menu entry, icon, command link) is documented in
[`LAUNCHER.md`](LAUNCHER.md#linux-desktop-install). It is separate from the
server install above: it needs no root and touches only the user's XDG
directories, or the `--prefix` root.

Tagged releases publish it as `RpgGodotLauncher-linux-x86_64-<version>.tar.gz`
next to the signed manifest. Operators who mirror releases (the portal's
`AUTH_RELEASE_DIR`, or any static host) must copy the tarball with the other
assets: its SHA-256 is in the signed `release-manifest.json`, so a mirror cannot
alter it unnoticed. Players check the download with `player-launcher release
verify --artifact-dir .`. The package, its checks and its trust path are in
[`RELEASES.md`](RELEASES.md#launcher-builds-and-the-linux-package).

## Not exposed

- No public deployment webhook or activation HTTP endpoint.
- No public game admin socket; the only command is read-only `status`.
- No public Caddy admin API.
- No secret, generated certificate, runtime database, or `.godot/` cache in the
  repository.
