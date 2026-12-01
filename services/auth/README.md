# Auth / portal service

Go service that owns accounts, email tokens, sessions, characters, town state,
content-version metadata, and the public dead archive for online and offline
play. It uses a CGO-free SQLite driver (`modernc.org/sqlite`) so Linux and
Windows CI need only the Go toolchain.

This ticket (#91) adds registration, email verification, and resend. Login,
logout, password reset, session validation, and character HTTP operations land
in later tickets (#92–#93); the session gate they will use is already implemented
here. The `email` and `clock` seams drive the handlers and their tests.

## Layout

```
services/auth/
├── cmd/portal/                 # entry point, env/flags, graceful shutdown
├── internal/account/           # registration, verification, resend, session gate
├── internal/api/               # public account HTTP handlers
├── internal/config/            # online/offline config and validation
├── internal/database/          # SQLite open, WAL, migrations, schema checks
│   └── migrations/*.sql        # embedded, versioned migration authority
├── internal/health/            # public JSON health handler
├── internal/portal/            # HTTPS server lifecycle
├── internal/password/          # PBKDF2-HMAC-SHA256 encoded hashes
├── internal/ratelimit/         # fixed-window limits behind the clock seam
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
| Private join code | `AUTH_JOIN_CODE` | `-join-code` | required online, optional offline |
| Shutdown grace period | `AUTH_SHUTDOWN_TIMEOUT` | | `10s` |

`-version` prints the build version and exits.

The join code is a shared secret for online registration. It must be 8–256
characters, is compared in constant time, and is never logged or included in an
error. Online mode refuses to start without it. Offline mode may omit it; if an
operator configures one, offline registration must present it too. The code is
required only for registration, never for verification, login, or game
connections.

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

# Online, with a local certificate pair and the required join code:
go run ./cmd/portal \
  -mode online \
  -addr 127.0.0.1:8081 \
  -tls-cert /etc/rpg-godot/auth.crt \
  -tls-key /etc/rpg-godot/auth.key \
  -join-code "$AUTH_JOIN_CODE"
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

## Account API

All account endpoints are `POST` with a JSON body, a 16 KiB request limit, and
`Cache-Control: no-store`. They are served on the same loopback listener as
health. Public traffic still terminates at Caddy.

### Register

`POST /api/v1/register`

```json
{
  "email": "player@example.com",
  "password": "eight-to-256-characters",
  "join_code": "private-join-code"
}
```

`join_code` is required when the service requires it (always online; offline
only when configured). Success is HTTP 202:

```json
{
  "status": "accepted",
  "delivery": "sent",
  "message": "Registration accepted. If the address can be registered, a verification email is on its way."
}
```

A new address creates an unverified account and a verification token. An
existing unverified address receives a fresh token (invalidating older unused
ones). An existing verified address receives an "account already exists" notice.
All three cases return the same status, headers, and body, so the response does
not disclose whether an address is registered. The password hash is computed for
every valid request, including duplicates, so the expensive work is comparable.

`delivery` is `"sent"` or `"delayed"`. `"delayed"` means the account operation
succeeded but the email provider failed; the account and token still exist and
the player can retry with resend. Until a production email transport is wired,
the portal uses `email.Unconfigured`, so all registrations report delayed email.

### Verify

`POST /api/v1/verify`

```json
{ "token": "verification-code-from-the-email" }
```

Success is HTTP 200 with `{"status":"verified"}`. The token is looked up by
SHA-256 hash, checked for expiry, consumed conditionally, and the account's
`email_verified_at` is set in the same transaction. A second use, expired token,
or unknown token returns HTTP 400 with the same generic message.

### Resend

`POST /api/v1/resend`

```json
{ "email": "player@example.com" }
```

Success is HTTP 202 and is identical for a known unverified address, a known
verified address, and an unknown address. A fresh token is issued only for an
unverified account. **Resend policy:** issuing a new token marks every older
unused verification token for that account as used, so only the newest email
works. Verification tokens are 32 random bytes from `crypto/rand`, stored only
as a SHA-256 hash, single-use, and expire 24 hours after issue.

### Errors and rate limits

Invalid join code returns 403. Invalid email or password length returns 400.
Malformed JSON returns 400. Rate limiting returns 429 with `Retry-After`.
Internal errors return 500 with a generic message; the cause goes to the
structured log without request bodies or secrets.

Fixed-window limits use the injected clock seam and are per process:

| Operation | Per IP | Per email/account |
| --- | --- | --- |
| Registration | 10 / 15 min | 3 / 15 min |
| Verification | 30 / 15 min | 5 / 15 min |
| Resend | 5 / 15 min | 3 / 15 min |

Behind Caddy the direct peer is loopback, so the service trusts
`X-Forwarded-For` only from a loopback peer. Requests from any other address use
`RemoteAddr`. A direct non-loopback client therefore cannot spoof its limit key.

### Password storage

Passwords are 8–256 characters. The service stores only an encoded
PBKDF2-HMAC-SHA256 value:

```text
pbkdf2-sha256$600000$<base64 salt>$<base64 derived key>
```

Salts are 16 random bytes and keys are 32 bytes. Verification compares derived
keys in constant time. Plaintext passwords, join codes, raw verification tokens,
and session tokens are never logged or persisted.

### Verified-session gate

Email verification is required before character entry. The account service
exposes two helpers that the future character API must use:

- `IssueSession(accountID)` refuses an account whose `email_verified_at` is
  null, refuses a second unexpired session, and stores only the SHA-256 hash of a
  32-byte random token. Sessions have a 24-hour absolute lifetime.
- `Authenticate(token)` joins the session to its account and rejects unknown,
  revoked, expired, or **unverified** accounts.

Character HTTP handlers in the later ticket must call `Authenticate` (directly
or through a small middleware) before loading or mutating characters. The game
handshake uses the same helper. This ticket tests both halves: an unverified
account cannot receive a session, and a session row injected for an unverified
account still cannot pass the gate.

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

The suite uses real temporary SQLite files, an `httptest` server, a fake clock,
and `email.Fake`. It covers migration apply/reapply/checksum and concurrent-start
behavior, table and WAL/foreign-key setup, case-insensitive email and
character-name uniqueness, the three-character limit, one-active-session
enforcement, transactional rollback, the dead-archive cap, content-version
activation, world state, online/offline configuration isolation, TLS validation,
and the health contract.

Account coverage includes join-code policy (online required, offline optional),
password length and encoded PBKDF2 storage, salted hashes, case-insensitive
duplicate registration with identical observable responses, single-use 24-hour
verification tokens, resend invalidating older tokens, delayed-email states,
per-IP and per-account rate limits driven by the fake clock, non-disclosing
resend responses, and the verified-session gate (including an unverified session
row that `Authenticate` rejects).
