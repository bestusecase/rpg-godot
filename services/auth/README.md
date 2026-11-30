# Auth / portal service

Go service that owns accounts, email tokens, sessions, characters, town state,
content-version metadata, and the public dead archive for online and offline
play. It uses a CGO-free SQLite driver (`modernc.org/sqlite`) so Linux and
Windows CI need only the Go toolchain.

This ticket (#77) delivers the service foundation: the HTTPS health endpoint,
online/offline configuration, versioned migrations, and the full schema. The
registration, verification, login, reset, logout, and session-validation HTTP
operations land in later tickets (#91–#93). The `email` and `clock` seams are
already in place for those handlers and their tests.

## Layout

```
services/auth/
├── cmd/portal/                 # entry point, env/flags, graceful shutdown
├── internal/config/            # online/offline config and validation
├── internal/database/          # SQLite open, WAL, migrations, schema checks
│   └── migrations/*.sql        # embedded, versioned migration authority
├── internal/health/            # public JSON health handler
├── internal/portal/            # HTTPS server lifecycle
├── internal/email/             # Provider interface + recording fake
└── internal/clock/             # Clock interface + fake/real
```

## Configuration

Flags override environment variables, which override defaults.

| Setting | Env | Flag | Default |
| --- | --- | --- | --- |
| Mode | `AUTH_MODE` | `-mode` | `offline` |
| Listen address | `AUTH_ADDR` | `-addr` | online `127.0.0.1:8081`, offline `127.0.0.1:8091` |
| Data directory | `AUTH_DATA_DIR` | | `data` |
| Database path | `AUTH_DB_PATH` | `-db` | `<data dir>/<mode>/auth.db` |
| TLS certificate | `AUTH_TLS_CERT_FILE` | `-tls-cert` | unset |
| TLS key | `AUTH_TLS_KEY_FILE` | `-tls-key` | unset |
| Shutdown grace period | `AUTH_SHUTDOWN_TIMEOUT` | | `10s` |

`-version` prints the build version and exits.

### Online vs offline

Both modes use the same binary, schema, migrations, and health contract, but
they are deliberately separate worlds:

- **Online** defaults to loopback and a separate database under `data/online/`.
  On the VPS, bind the backend to loopback and let Caddy terminate public TLS;
  the loopback hop is plaintext and never exposed. Passing
  `AUTH_TLS_CERT_FILE` and `AUTH_TLS_KEY_FILE` makes the loopback listener speak
  TLS as well, but the service never binds a non-loopback address. Caddy is the
  only public entry point.
- **Offline** defaults to `data/offline/` and may serve plaintext HTTP only on
  a loopback address. The launcher runs it locally for single-player, so no
  public traffic exists. Offline may still be given a TLS pair.
- Setting `AUTH_DB_PATH` overrides the mode-specific path entirely. The operator
  then owns isolation; never point online and offline at the same file.
- There is no synchronization or character transfer between the databases.

Start the service from this directory:

```sh
go run ./cmd/portal -mode offline -db /tmp/offline-auth.db

# Online, with a local certificate pair:
go run ./cmd/portal \
  -mode online \
  -addr 127.0.0.1:8081 \
  -tls-cert /etc/rpg-godot/auth.crt \
  -tls-key /etc/rpg-godot/auth.key
```

## Health

`GET /health` (and `GET /healthz`) returns JSON over the configured listener.
When healthy it returns HTTP 200:

```json
{
  "status": "ok",
  "service": {
    "name": "auth-portal",
    "version": "dev",
    "status": "ok"
  },
  "database": {
    "status": "ok"
  },
  "schema": {
    "status": "ok",
    "current_version": 3,
    "latest_version": 3
  }
}
```

The handler pings SQLite and compares the applied version in
`schema_migrations` with the newest embedded migration. It returns HTTP 503 and
`"status": "degraded"` when:

- the database cannot be pinged (`database.status` is `"error"`), or
- the schema cannot be read (`schema.status` is `"unavailable"`), or
- the applied version is below the binary (`schema.status` is `"behind"`), or
- the database is newer than the binary (`schema.status` is `"ahead"`).

The response deliberately contains no file paths or driver errors; diagnostics
go to the structured server log.

## Migrations and cross-process rules

**The auth service is the only migration authority.** The Godot dedicated
server, deploy worker, backups, and any read-only tooling must never create or
alter auth tables. A Godot process that needs the auth database reads
`schema_migrations` at startup and refuses to run when its expected version
does not match.

Rules:

1. **Single writer.** Run exactly one auth process per database file. SQLite
   supports many readers but one writer; the auth service is that writer.
2. **WAL and busy timeout.** `Open` sets WAL, `foreign_keys=ON`,
   `busy_timeout=5000`, and `synchronous=NORMAL` on every connection. WAL lets
   readers observe a consistent snapshot while the service writes.
3. **Migration lock.** Each migration starts with `BEGIN IMMEDIATE`, which takes
   SQLite's write lock before the version check. Two service processes starting
   together serialize; the second sees the recorded version and skips it.
4. **One transaction per migration.** The migration SQL and its
   `schema_migrations` row commit together. A syntax error, constraint failure,
   or crash rolls the whole migration back.
5. **Checksums.** Every embedded file is SHA-256 hashed. Reapplying an unchanged
   migration is a no-op. If an already-applied file changes, startup fails with
   a checksum mismatch instead of silently diverging.
6. **Startup ordering.** Migrate before accepting traffic. The health endpoint
   would otherwise report `schema.status = "behind"` and return 503.
7. **Backups before code deploys.** Take a SQLite snapshot before applying a
   new binary's migrations so a failed migration or health check can restore
   the previous database and build.
8. **Separate databases.** Online and offline migrations run independently
   against their own files. Never copy a live database between modes.

`schema_migrations` is bootstrapped by the migration runner before the embedded
migrations; it records `version`, `name`, `checksum`, and `applied_at`.

### Schema summary

| Table | Purpose |
| --- | --- |
| `accounts` | Case-insensitive unique email, password hash, verification time |
| `email_tokens` | Hashed, single-use verification/reset tokens with expiry |
| `sessions` | Hashed opaque tokens, expiry enforced by the session handler (initial policy 24 hours), one unrevoked session per account |
| `living_characters` | Up to three per account, case-insensitive unique name, saved state |
| `dead_characters` | Public archive of name and death time, capped at 50 |
| `world_state` | Transactional key/value state such as the town respawn deadline |
| `content_versions` | Immutable content packs with at most one active version |
| `schema_migrations` | Applied version, name, checksum, and timestamp |

Uniqueness, foreign keys, character limits, session limits, and the 50-record
archive cap are enforced by the schema (indexes, checks, and triggers) as well
as by the future service handlers. A new session insert first revokes any
expired unrevoked session for that account, so an expired login does not block
a fresh one. A 51st dead-archive insert deletes the oldest record in the same
statement.

## Tests

```sh
go vet ./...
go test ./...
```

The suite uses real temporary SQLite files and an `httptest` TLS server. It
covers migration apply/reapply/checksum and concurrent-start behavior, table
and WAL/foreign-key setup, case-insensitive email and character-name
uniqueness, the three-character limit, one-active-session enforcement,
transactional rollback, the dead-archive
cap, content-version activation, world state, online/offline configuration
isolation, TLS validation, the health contract, and the fake email/clock seams.
