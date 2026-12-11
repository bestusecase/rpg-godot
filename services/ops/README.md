# Ops status and control CLI

`ops` is the operator surface for the RPG Godot stack. It reports the
authoritative connected-player count, service health, autosave freshness,
migration status, the active content version, and data-deploy state in one
stable document. It also starts, stops, and restarts locally supervised
services, rolls content back through the data-deploy worker, and creates
encrypted off-site SQLite backups with a restore drill.

The connected-player count is fail-closed. If the game server cannot be reached,
or its admin document does not contain a player count, the report prints
`"connected_players": null`, `"connected_players_known": false`, and exits with
code `2`. It never substitutes zero for unknown.

The report also distinguishes `liveness` (the ops probe ran) from `readiness`
(auth, game, database, and worker are usable). `readiness.checks` names each
surface. A degraded or unknown readiness always exits non-zero; it is never
rendered as healthy.

## Commands

```sh
# One snapshot against the documented loopback defaults.
ops status

# Machine-readable output for deployment scripts.
ops status --json

# Resolve health, database, and deploy settings from one file.
ops status --config /etc/rpg-godot/ops.json --json

# Raise/recover deduplicated email alerts (systemd OnFailure and operators).
ops alert crash rpg-godot-auth --json
ops alert recover rpg-godot-auth --json

# Health timer mode: probe, alert on degradation, recover when healthy again.
ops status --config /etc/rpg-godot/ops.json --notify --json

# Local process control. The CLI forks the configured command, records its PID,
# and signals that PID. No game RPC or HTTP endpoint can start a service.
ops start --config /etc/rpg-godot/ops.json auth
ops restart --config /etc/rpg-godot/ops.json server
ops stop --config /etc/rpg-godot/ops.json worker

# Content rollback delegates to the data-deploy worker, which owns state.json
# and its cross-process lock. Running it again rolls forward.
ops rollback content --config /etc/rpg-godot/ops.json --json

# Encrypted off-site snapshot now, then prove the newest object restores into
# a scratch database. Both exit nonzero and alert on failure.
ops backup --config /etc/rpg-godot/ops.json
ops backup restore-drill --config /etc/rpg-godot/ops.json

# Restore a specific object instead of the newest one.
ops backup restore-drill --config /etc/rpg-godot/ops.json \
  --backup-from auth-20261201T031500Z-daily.rpgbak

# Empty-server code deploy. Refused unless the authoritative player count is
# known and zero. --yes is required before any destructive step.
ops deploy code --config /etc/rpg-godot/ops.json \
  --release-dir /srv/rpg-releases/v0.2.0 --yes

# Inspect the append-only journal, then roll an interrupted deploy back.
ops deploy status --config /etc/rpg-godot/ops.json
ops deploy recover --config /etc/rpg-godot/ops.json --yes
```

Flags may appear before or after the service name, deploy target, or rollback
target. `--force` on `stop`/`restart` kills a process that ignores the graceful
stop signal.

## Code deploy and rollback

`ops deploy code` is the code-deploy orchestrator. It is fail-closed:

1. **Guard.** Probe the game server's loopback admin socket once. Any connected
   player refuses the deploy. An unreachable socket or a document without a
   player count is treated as **occupied**, not as zero.
2. **Autosave.** Wait for a completed town autosave with no pending or
   in-flight write. A player joining during this wait refuses the deploy.
3. **Snapshot.** Write a consistent SQLite snapshot with `VACUUM INTO`, verify
   `PRAGMA integrity_check`, and compare its schema version with the live
   database. A raw file copy would miss uncheckpointed WAL frames.
4. **Off-site backup.** Encrypt that snapshot, upload it to the configured
   destination, and rotate older objects. A failure aborts before any service
   stops. This step is mandatory; a missing key or destination refuses the
   deploy.
5. **Stop.** Stop the game server first, then auth. No player can enter auth
   during the gap.
6. **Install.** Back up the installed binaries and atomically install the
   server and auth artifacts from the release directory.
7. **Migrate.** Run the new auth binary with `-migrate-only` against the
   stopped database. The auth service remains the only migration authority.
8. **Start.** Start auth, then the game server.
9. **Health.** Probe the auth health endpoint and game admin socket and assert
   the expected `build`, `protocol`, and `content_version`.

A migration failure or a failed health check restores the previous binaries
**and** the SQLite snapshot, starts the services, and verifies the restored
identity. A failed rollback is reported as `failed`, never as a successful
deploy. Every destructive step is written and fsynced to the journal before it
runs.

The release directory may contain a signed `release-manifest.json`, the Linux
server artifact named by its `server` entry, and an optional `portal` auth
artifact. When a manifest is present, selected artifacts are checked against
its recorded size and SHA-256, and the expected build/protocol/content come
from it; `--expected-build`, `--expected-protocol`, and
`--expected-content-version` override those values for rehearsals.

`ops deploy code` exits `0` when the new build is healthy, `1` when the deploy
failed (including a failed rollback), `2` when it refused because players may be
connected, and `3` for usage or configuration errors. `deploy recover` exits
`0` when recovery succeeds and `1` when it does not.

`ops backup` and `ops backup restore-drill` exit `0` on success, `1` on a
backup, decryption, scratch-restore, or retention failure, and `3` for usage or
configuration errors. A nonzero backup exit is also an alert.

The journal is append-only JSON Lines. `deploy status` prints the latest
operation and its stages. If a deploy is interrupted, `deploy code` refuses to
start another one and points at `deploy recover`, which uses the recorded
snapshot and binary backups. The journal records paths, never credentials or
secrets.

## Encrypted off-site backups

`ops backup` takes a WAL-consistent snapshot, verifies `PRAGMA
integrity_check`, and records identity counts for accounts, living characters,
the dormant `dead_characters` table, town state (`world_state`), content
versions, the active content version, and the database schema version. A raw
copy of only the `.db` file would miss committed rows still in the `-wal`
sidecar; the command uses the same `VACUUM INTO` consistency mechanism as the
deploy rollback snapshot.

The snapshot is encrypted **before** it is written to the destination and the
plaintext staging file is removed immediately afterwards. The container is
AES-256-CTR with an HMAC-SHA256 authentication tag over the header and
ciphertext (encrypt-then-MAC), using keys derived from one 32-byte master key.
The header records a non-secret key fingerprint so a restore drill can fail
fast with "wrong key or corrupt backup". This uses only the Go standard
library.

The key is supplied only through:

- `RPG_BACKUP_KEY` in the process environment, or
- `deployment.backup.key_file` (`RPG_BACKUP_KEY_FILE` also works when the
  config path is empty), or
- a direct value from an embedder for tests.

The key is never read from `ops.json`, never written to the journal or a
report, and `Key` has no JSON representation. Reports expose only the
fingerprint.

The destination is configurable:

- `local` copies into `deployment.backup.local_dir`. It is for tests and
  rehearsal, not a substitute for an off-site copy.
- `s3` uses a path-style or virtual-host S3-compatible bucket with AWS
  Signature Version 4, implemented with the standard library. Credentials come
  from the environment (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optional
  `AWS_SESSION_TOKEN`); they are never in `ops.json`.

Retention defaults to 30 days. Rotation runs under an exclusive
`.backup.lock` in the work directory, lists only objects named
`auth-<UTC timestamp>-<operation>.rpgbak`, and deletes objects whose filename
timestamp is older than the window. Unparseable objects are left alone and the
newest backup is always kept, so a clock anomaly cannot empty the bucket.
Deploy preflight, the daily timer, and restore drills share the lock; the
preflight therefore cannot race the daily backup's rotation.

### Code-deploy preflight

`ops deploy code` always runs the off-site backup after the WAL snapshot and
**before** stopping the game server or auth. A deploy without a configured key
or destination aborts at preflight; it never proceeds with only a local
snapshot. The deploy journal records the backup object name, destination, key
fingerprint, and size (never key material). The local plaintext snapshot
remains for rollback, and the encrypted object is what leaves the host.

### Restore drill

`ops backup restore-drill`:

1. selects the newest remote object, or the one named by `--backup-from`, and
   downloads it to the work directory under the backup lock;
2. authenticates and decrypts it into a fresh `drill-*` scratch directory;
3. opens the scratch database read-only, runs `PRAGMA integrity_check`, and
   counts accounts, living characters, dormant `dead_characters` rows,
   `world_state`, and content versions;
4. compares every count, the schema version, the active content version, the
   SHA-256, and the size against the encrypted manifest;
5. removes the scratch database and reports `scratch_restore: true` plus the
   observed counts on success.

Any mismatch is listed with both values, for example
`characters: manifest 17, restored 16`. A wrong key, a corrupt container, or a
failed scratch restore exits `1` and invokes the alert hook.

### Failure alerts, dedupe, and recovery

Every failed backup, restore drill, code deploy, auth request, or service exit
writes one redacted JSON event to stderr (journald under systemd) and sends
email through the shared provider. `ops alert crash <service>` is the systemd
`OnFailure` entry point; `ops status --notify` is the health-timer entry point.
The optional `deployment.backup.alert_webhook_url` (or
`RPG_BACKUP_ALERT_WEBHOOK`) and `deployment.backup.alert_command` still receive
the same document.

The event carries the event name, service, message, timestamp, and non-secret
context such as destination, operation, or stage. It never carries the backup
key, S3/SMTP credentials, passwords, session/game/reconnect tokens, join codes,
cookies, or database rows.

Set `RPG_ALERT_EMAIL`, `RPG_SMTP_*`, and
`RPG_ALERT_STATE_FILE=/var/lib/rpg-godot/alerts.json` in
`/etc/rpg-godot/alert.env`. Auth and ops point at the same state file. A
repeated unresolved fingerprint inside `RPG_ALERT_DEDUPE_WINDOW` (default
`15m`) increments a count without sending another email. A healthy health probe
sends one recovery message for auth/game/worker crashes and auth errors; a
successful backup or deploy clears its own failure lane. Without
`RPG_ALERT_EMAIL`, alerts remain in journald and no email is sent.

## Structured logs

Ops, backup, and deploy emit JSON Lines with `time`, `level`, `service`,
`event`, and optional diagnostic fields. The deploy journal is still the
append-only on-disk audit trail. Secrets are redacted before serialization;
key IDs, object names, and fingerprints stay visible. Set `RPG_LOG_LEVEL` to
`debug`, `info`, `warn`, or `error`.

## Configuration

The config file is optional for `status` (defaults and flags are enough) and
required for process control. Relative paths resolve against the config file's
directory.

```json
{
  "schema_version": 1,
  "status": {
    "auth_url": "http://127.0.0.1:8081",
    "game_admin": "127.0.0.1:9101",
    "database_path": "/srv/rpg-godot/online/auth.db",
    "deploy_data_dir": "/srv/rpg-deploy",
    "deploy_binary": "/usr/local/bin/data-deploy",
    "auth_timeout": "3s",
    "game_timeout": "3s",
    "database_timeout": "3s",
    "worker_stale_after": "2m",
    "autosave_stale_after": "45s"
  },
  "deployment": {
    "release_dir": "/srv/rpg-releases/v0.2.0",
    "manifest_path": "/srv/rpg-releases/v0.2.0/release-manifest.json",
    "server_artifact": "/srv/rpg-releases/v0.2.0/RpgGodotServer-linux-x86_64",
    "auth_artifact": "/srv/rpg-releases/v0.2.0/portal",
    "server_binary": "/usr/local/bin/rpg-godot-server",
    "auth_binary": "/usr/local/bin/portal",
    "snapshot_dir": "/var/lib/rpg-godot/snapshots",
    "backup_dir": "/var/lib/rpg-godot/builds",
    "journal_path": "/var/lib/rpg-godot/deploy-journal.jsonl",
    "auth_service": "rpg-godot-auth.service",
    "game_service": "rpg-godot-server.service",
    "deploy_timeout": "2m",
    "autosave_timeout": "45s",
    "health_timeout": "30s",
    "backup": {
      "work_dir": "/var/lib/rpg-godot/backups",
      "destination": "s3",
      "local_dir": "",
      "s3": {
        "endpoint": "https://s3.example.com",
        "region": "us-east-1",
        "bucket": "REPLACE-WITH-PRIVATE-BUCKET",
        "prefix": "rpg-godot/backups",
        "path_style": true
      },
      "key_file": "/etc/rpg-godot/backup.key",
      "retention_days": 30,
      "alert_webhook_url": "",
      "alert_command": [],
      "timeout": "15m"
    }
  },
  "services": {
    "auth": {
      "command": ["/usr/local/bin/portal", "-mode", "online", "-addr", "127.0.0.1:8081"],
      "workdir": "/srv/rpg-godot",
      "env": {"AUTH_TLS_CERT_FILE": "/etc/rpg-godot/auth.crt"},
      "pid_file": "/run/rpg-godot/auth.pid",
      "log_file": "/var/log/rpg-godot/auth.log",
      "stop_timeout": "10s"
    },
    "server": {
      "command": [
        "/usr/local/bin/rpg-godot-server.x86_64", "--headless",
        "--path", "/srv/rpg-godot", "--",
        "--server", "--port=9100", "--admin-port=9101",
        "--auth-url=http://127.0.0.1:8081", "--server-id=vps-1"
      ],
      "workdir": "/srv/rpg-godot",
      "pid_file": "/run/rpg-godot/server.pid",
      "log_file": "/var/log/rpg-godot/server.log",
      "stop_timeout": "10s"
    },
    "worker": {
      "command": [
        "/usr/local/bin/data-deploy", "run",
        "--repo", "git@github.com:bestusecase/rpg-godot.git",
        "--data-dir", "/srv/rpg-deploy"
      ],
      "pid_file": "/run/rpg-godot/worker.pid",
      "log_file": "/var/log/rpg-godot/worker.log",
      "stop_timeout": "10s"
    }
  }
}
```

Environment overrides exist for CI and one-off shells:
`RPG_OPS_CONFIG`, `RPG_OPS_AUTH_URL`, `RPG_OPS_GAME_ADMIN`,
`RPG_OPS_DB_PATH`, `RPG_OPS_DEPLOY_DATA_DIR`, `RPG_OPS_DEPLOY_BINARY`,
`RPG_OPS_WORKER_STALE_AFTER`, `RPG_OPS_AUTOSAVE_STALE_AFTER`,
`RPG_OPS_RELEASE_DIR`, and `RPG_OPS_DEPLOY_JOURNAL`. Backup path overrides are
`RPG_OPS_BACKUP_WORK_DIR`, `RPG_OPS_BACKUP_DESTINATION`,
`RPG_OPS_BACKUP_LOCAL_DIR`, and `RPG_OPS_BACKUP_KEY_FILE`; the key value itself
is read from `RPG_BACKUP_KEY` or `RPG_BACKUP_KEY_FILE`.

## JSON contract

`status --json` prints one object. The shape is versioned by `schema_version`.

```json
{
  "schema_version": 1,
  "generated_at": "2026-12-01T12:00:00Z",
  "overall": "ok",
  "exit_code": 0,
  "connected_players": 2,
  "connected_players_known": true,
  "auth": {
    "status": "ok",
    "url": "http://127.0.0.1:8081",
    "version": "dev",
    "database": "ok",
    "schema": {"status": "ok", "current_version": 9, "latest_version": 9}
  },
  "game_server": {
    "status": "ok",
    "admin_address": "127.0.0.1:9101",
    "connected_players": 2,
    "connected_players_known": true,
    "max_players": 4,
    "connections": 2,
    "build": "0.1.0",
    "protocol": 1,
    "server_id": "vps-1",
    "pid": 1234,
    "uptime_seconds": 842.5,
    "town_restored": true,
    "content": {"status": "ok", "version": "1.8.0", "schema_version": 1, "source_commit": "local"},
    "autosave": {
      "status": "ok",
      "character_interval_seconds": 10,
      "character_last_saved_at": "2026-12-01T11:59:58Z",
      "character_age_seconds": 2.0,
      "character_saves": 120,
      "town_interval_seconds": 5,
      "town_last_saved_at": "2026-12-01T11:59:59Z",
      "town_age_seconds": 1.0,
      "town_saves": 44,
      "town_pending": false,
      "town_in_flight": false
    }
  },
  "worker": {
    "status": "ok",
    "last_poll_at": "2026-12-01T11:59:30Z",
    "poll_age_seconds": 30,
    "stale_after_seconds": 120
  },
  "database": {
    "status": "ok",
    "path": "/srv/rpg-godot/online/auth.db",
    "schema": {"status": "ok", "current_version": 9, "latest_version": 9},
    "content": {"status": "none", "active_version": null},
    "autosave": {
      "last_character_save_at": "2026-12-01T11:59:58Z",
      "last_town_save_at": "2026-12-01T11:59:59Z",
      "active_leases": 2,
      "living_characters": 17
    }
  },
  "migrations": {"status": "ok", "current_version": 9, "latest_version": 9},
  "autosave": {
    "status": "ok",
    "source": "game_server",
    "character": {"status": "ok", "interval_seconds": 10, "last_saved_at": "2026-12-01T11:59:58Z", "age_seconds": 2, "writes": 120},
    "town": {"status": "ok", "interval_seconds": 5, "last_saved_at": "2026-12-01T11:59:59Z", "age_seconds": 1, "writes": 44}
  },
  "content": {
    "status": "ok",
    "active_version": "1.8.0",
    "source": "game_server",
    "game_server_version": "1.8.0",
    "deploy_version": "1.8.0"
  },
  "deploy": {
    "status": "ok",
    "data_dir": "/srv/rpg-deploy",
    "sequence": 3,
    "active": {
      "branch": "main", "version": "1.8.0",
      "commit": "0123456789abcdef0123456789abcdef01234567",
      "path": "/srv/rpg-deploy/packs/0123456789abcdef0123456789abcdef01234567",
      "valid": true, "activated_at": "2026-12-01T12:00:00Z"
    },
    "previous": null,
    "staged": [],
    "main": null,
    "last_poll_at": "2026-12-01T11:59:30Z"
  },
  "services": {
    "auth": {"configured": true, "pid": 1230, "running": true, "pid_file": "/run/rpg-godot/auth.pid"},
    "server": {"configured": true, "pid": 1234, "running": true, "pid_file": "/run/rpg-godot/server.pid"}
  },
  "errors": []
}
```

Contract rules:

- `connected_players` is the **only** authoritative player count. It comes from
  the game server's loopback admin socket, is `null` when unknown, and is never
  inferred from leases or database rows.
- `connected_players_known` is `true` only when the admin exchange succeeded and
  the document contained an integer `players` field. A successful exchange
  without that field is still unknown.
- `autosave` mirrors the game server telemetry. Character autosave is `stale`
  when a connected player exists and the newest durable character write is
  older than `autosave_stale_after`. With zero players it is `idle`.
- `worker.status` is `ok`, `stale`, `unknown`, or `not_configured`.
- `content.active_version` prefers the running game server, then the deploy
  worker's active pack, then an active `content_versions` row. `source` says
  which observation won.
- `deploy` is the data-deploy v1 status document, including `active`,
  `previous`, and every `staged` pack.
- `services` is local PID-file liveness for configured services. A stopped
  configured service makes the overall report degraded.
- `errors` is always an array. `staged` is always an array.

### Exit codes

| Code | Meaning |
| --- | --- |
| `0` | Every probed surface is healthy and the player count is known. |
| `1` | At least one surface is degraded or unavailable, but the player count is known. |
| `2` | The connected-player count is unknown or unavailable. **Fail closed.** |
| `3` | Usage or configuration error. |
| `4` | A service-control command failed. |

Text mode prints the same facts with stable labels and ends with `exit: <code>`.
Scripts should parse `--json`; the text form is for human operators.

## Admin CLI

`ops admin` is the operator-only administration surface. It is invoked from an
SSH shell on the host, never through the game WebSocket protocol and never
through a public auth HTTP route. The auth service remains the only **service**
writer and the only migration authority; the admin CLI is a second,
operator-invoked writer that uses `BEGIN IMMEDIATE` so SQLite serialises it
against the running service. Stop auth before a live database restore.

### Administrators are an explicit allowlist

Administration is granted only by email, only through this CLI. Registration has
no trigger, flag, or fallback that grants privilege, so the first registrant is
never an administrator.

```sh
# Bootstrap on an empty table: the local operator creates the first owner.
ops admin grant owner@example.com --actor owner@example.com --role owner \
  --db /srv/rpg-godot/online/auth.db

# Later grants require an active owner.
ops admin grant support@example.com --actor owner@example.com --role operator \
  --db /srv/rpg-godot/online/auth.db
ops admin grants --actor owner@example.com --db /srv/rpg-godot/online/auth.db
ops admin revoke support@example.com --actor owner@example.com \
  --db /srv/rpg-godot/online/auth.db
```

`--actor` (or `RPG_OPS_ADMIN_ACTOR`) is the email recorded in every audit row.
Roles are `owner` and `operator`: owners manage grants, delete accounts, and
run live restores; operators can inspect, recover, reset town state, inspect the
dormant archive rows, and run deploy/backup/service commands. The final owner cannot be
revoked, which prevents an accidental permanent lockout.

### Commands

| Command | Purpose |
| --- | --- |
| `admin grant <email> [--role owner\|operator]` | Add an explicit allowlist grant. The first grant is an owner bootstrap. |
| `admin revoke <email>` | Revoke a grant, retaining its history. |
| `admin grants [--include-revoked]` | Show the active allowlist (or history). |
| `admin account show <email>` | Inspect verification, characters, sessions, and leases. |
| `admin account recover <email>` | Revoke sessions and unused game tokens; optionally verify email or force a reset. |
| `admin account delete <email> --yes` | Delete an account under the documented cascade policy. |
| `admin town reset` | Clear `world_state.town_timeline` while the server is empty. |
| `admin archive list` / `admin archive show <id\|name>` | Operator-only read of the dormant historical `dead_characters` rows (nothing writes them any more). |
| `admin audit list` | Show the newest admin audit rows. |
| `admin deploy status` | Delegate to `ops deploy status` and audit it. |
| `admin backup [create\|restore-drill]` | Delegate to `ops backup ...` and audit it. |
| `admin restore [backup] --yes` | Live restore after stopping services; keeps a safety copy. |
| `admin service start\|stop\|restart <name>` | Delegate to local PID-file service control and audit it. |

Recovery writes a forced password-reset code only to a new `0600` file named by
`--reset-link-file`; the raw code never appears in stdout, logs, or audit rows.
The service keeps lockout/rate-limit windows in memory, so recovery reports that
there is no persistent lockout row and an auth restart clears those windows.

### Account-deletion cascade policy

`ops admin account delete <email> --yes` performs one transaction:

1. **Deleted:** living characters, character selections, online leases,
   sessions, game handoff tokens, email/reset tokens, and per-account
   character-audit rows. These all disappear through the auth schema's
   `ON DELETE CASCADE` foreign keys, and the command verifies the counts are
   zero before committing.
2. **Retained:** dormant historical `dead_characters` rows. They contain only a
   display name and death time — no email, account id, or other personally
   identifying field — and are neither created nor removed by account deletion.
3. **Retained:** the `admin_audit_log` row. It deliberately has no foreign key
   to `accounts`, so deleting an account cannot erase the record of who deleted
   it, which account was targeted, and whether the action succeeded.

Character and account deletion never write `dead_characters` rows. Player death
is temporary: the character, roster slot, and lease are kept and the player
respawns at a waypoint, so no live code path writes that table.

Every successful and denied admin action writes
`admin_audit_log(occurred_at, actor, actor_role, action, target_kind, target,
result, detail)`. The action is never exposed through a game RPC. Secret values
are written only to the operator's reset file; output goes through the same
redaction rules as the rest of the services.

### Town reset safety

`ops admin town reset` probes the loopback game admin socket first. It refuses
when a player is connected **or** when the connected count is unknown, then
deletes the durable `town_timeline` row. The Godot server restores a fresh
default town on its next load; if it is already running, restart it after the
reset so it reloads the cleared timeline. `--force` is the explicit override; it
still cannot be reached over a game RPC.

### Live restore

```sh
sudo systemctl stop rpg-godot-server rpg-godot-auth
ops admin restore --actor owner@example.com --yes \
  --config /etc/rpg-godot/ops.json
sudo systemctl start rpg-godot-auth rpg-godot-server
```

The restore verifies the decrypted database against its embedded manifest,
copies the current database to `<db>.pre-restore-<UTC timestamp>` (0600), removes
stale `-wal`/`-shm` sidecars, and atomically installs the restored file. The CLI
refuses while a configured auth or game service is alive unless `--force` is
given. A backup taken before the admin migration does not contain the allowlist;
re-bootstrap after restoring such a backup.

## Network and privilege boundary

There is no new public listener.

- **Game admin socket.** The dedicated server accepts a loopback-only TCP
  listener only when started with `--admin-port`. A non-loopback `--admin-bind`
  is refused at startup. The only command is read-only `status`; there is no
  stop, start, reload, or gameplay command. The response framing is one line:
  request `{"command":"status"}\n`, response
  `RPG_GODOT_ADMIN {"ok":true,"command":"status","status":{...}}\n`.
  The game WebSocket protocol remains unchanged.
- **Auth health.** The CLI reads the existing public health contract
  (`GET /health`). It adds no auth endpoint.
- **Auth database.** `ops status` opens SQLite with `PRAGMA query_only(1)` and a
  single connection. `ops admin` is the only write exception: it is run locally
  over SSH, uses `BEGIN IMMEDIATE`, and never opens a socket. The auth service
  remains the only migration authority and the only **service** writer.
- **Data-deploy.** The CLI reads `state.json`, which the worker replaces
  atomically. Rollback invokes the data-deploy binary, so the worker's file lock
  and swap rules remain the only write path.
- **Service control.** Start/stop/restart are local `fork` + PID-file + signal
  operations. They are never exposed over game RPC, HTTP, or the admin socket.
  The operator must already have local process-control privileges.

The admin socket default is disabled (`-1`). Enable it explicitly:

```sh
./rpg-godot-server.x86_64 --headless -- \
  --server --port=9100 --admin-port=9101 --admin-bind=127.0.0.1 \
  --auth-url=http://127.0.0.1:8081
```

## Systemd health timer

The online deployment runs `ops status --config /etc/rpg-godot/ops.json --json`
from `rpg-godot-healthcheck.timer` once a minute. The timer's oneshot unit
propagates the CLI exit code, so a degraded surface or an unknown player count
marks the health unit failed and is visible in `systemctl` and journald. The
timer never substitutes a default status. See
[`docs/DEPLOYMENT.md`](../../docs/DEPLOYMENT.md#health-checks).

## Tests

```sh
cd services/ops
gofmt -l .        # must print nothing
go vet ./...
go test ./...
go build ./...
GOOS=windows go build ./...
```

Unit tests cover config resolution, deploy-state parsing, migration/autosave/
content verdicts, fail-closed admin responses, process start/stop/restart,
rollback delegation, and the code-deploy state machine. The deploy tests use a
fake systemd supervisor, fake migration and health commands, and a temporary
SQLite database to prove:

- refusal while a player is connected,
- refusal when the admin socket is unavailable or the count is missing,
- a successful empty-server deploy with build/protocol/content assertions,
- migration-failure rollback of both binaries and the database snapshot,
- health-failure rollback and a failed rollback not being reported as success,
- snapshot consistency with uncheckpointed WAL frames,
- a required encrypted off-site backup before any service is stopped,
- journal-based recovery of an interrupted deploy.

The backup tests use a temporary seeded SQLite database and a generated
32-byte test key to prove:

- the snapshot includes committed rows that exist only in the WAL,
- an encrypted container decrypts to the same database (round trip),
- a restore drill into a scratch database validates accounts, characters,
  the dormant dead-character count, town state, content versions, content
  version, schema version, hash, and size,
- a wrong key and a corrupt container both fail clearly and invoke the alert
  hook,
- a manifest/count mismatch is reported with both values,
- 30-day rotation deletes only objects outside the window under the lock and
  never removes the newest backup,
- concurrent backups are refused while the lock is held,
- reports and errors never contain the key,
- the S3 destination round-trips Put/Get/List/Delete against a fake endpoint,
  and the SigV4 signer matches AWS's published example.

The admin tests apply the real embedded auth migrations to a temporary SQLite
file and drive the actual CLI parser. They verify the CLI-visible state after
each command: the first registrant is not privileged, the first explicit grant
is an owner bootstrap, operators cannot grant or delete, recovery revokes
sessions and writes a 0600 reset code without leaking it, deletion removes
living characters/sessions/leases while retaining dormant dead-character
rows, town reset fails closed on an unknown player count and clears only when
empty (or forced), the dormant archive list/show and audit rows are populated,
and delegated deploy/backup/service commands append their own audit rows. A
live-restore test also proves the target is replaced and the pre-restore
database is preserved.

The integration test starts the **real** auth/portal
binary, the **real** Godot dedicated server (with the real admin socket), and a
real SQLite database, then proves:

- a healthy report includes a known zero player count,
- an unreachable admin socket exits `2` with `connected_players: null`,
- stopping the real server makes status fail closed,
- starting and restarting the real server work through PID files,
- stopping auth degrades the report without losing the known player count,
- rollback swaps the real data-deploy state document,
- migration versions match the binary's embedded latest version,
- autosave, content version, and deploy status are populated from live state.

CI runs this in `.github/workflows/ops.yml` with the pinned Godot toolchain.
