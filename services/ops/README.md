# Ops status and control CLI

`ops` is the operator surface for the RPG Godot stack. It reports the
authoritative connected-player count, service health, autosave freshness,
migration status, the active content version, and data-deploy state in one
stable document. It also starts, stops, and restarts locally supervised
services and rolls content back through the data-deploy worker.

The connected-player count is fail-closed. If the game server cannot be reached,
or its admin document does not contain a player count, the report prints
`"connected_players": null`, `"connected_players_known": false`, and exits with
code `2`. It never substitutes zero for unknown.

## Commands

```sh
# One snapshot against the documented loopback defaults.
ops status

# Machine-readable output for deployment scripts.
ops status --json

# Resolve health, database, and deploy settings from one file.
ops status --config /etc/rpg-godot/ops.json --json

# Local process control. The CLI forks the configured command, records its PID,
# and signals that PID. No game RPC or HTTP endpoint can start a service.
ops start --config /etc/rpg-godot/ops.json auth
ops restart --config /etc/rpg-godot/ops.json server
ops stop --config /etc/rpg-godot/ops.json worker

# Content rollback delegates to the data-deploy worker, which owns state.json
# and its cross-process lock. Running it again rolls forward.
ops rollback content --config /etc/rpg-godot/ops.json --json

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
4. **Stop.** Stop the game server first, then auth. No player can enter auth
   during the gap.
5. **Install.** Back up the installed binaries and atomically install the
   server and auth artifacts from the release directory.
6. **Migrate.** Run the new auth binary with `-migrate-only` against the
   stopped database. The auth service remains the only migration authority.
7. **Start.** Start auth, then the game server.
8. **Health.** Probe the auth health endpoint and game admin socket and assert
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

The journal is append-only JSON Lines. `deploy status` prints the latest
operation and its stages. If a deploy is interrupted, `deploy code` refuses to
start another one and points at `deploy recover`, which uses the recorded
snapshot and binary backups. The journal records paths, never credentials or
secrets.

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
    "health_timeout": "30s"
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
`RPG_OPS_RELEASE_DIR`, and `RPG_OPS_DEPLOY_JOURNAL`.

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
    "schema": {"status": "ok", "current_version": 8, "latest_version": 8}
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
    "schema": {"status": "ok", "current_version": 8, "latest_version": 8},
    "content": {"status": "none", "active_version": null},
    "autosave": {
      "last_character_save_at": "2026-12-01T11:59:58Z",
      "last_town_save_at": "2026-12-01T11:59:59Z",
      "active_leases": 2,
      "living_characters": 17
    }
  },
  "migrations": {"status": "ok", "current_version": 8, "latest_version": 8},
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
- **Auth database.** The CLI opens SQLite with `PRAGMA query_only(1)` and a
  single connection. The auth service remains the only migration authority and
  the only writer.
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
- journal-based recovery of an interrupted deploy.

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
