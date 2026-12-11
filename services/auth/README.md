# Auth / portal service

Go service that owns accounts, email tokens, sessions, characters, town state,
and content-version metadata for online and offline play. It uses a CGO-free
SQLite driver (`modernc.org/sqlite`) so Linux and Windows CI need only the Go
toolchain.

It covers password reset and recovery (#93) on top of registration,
verification, resend, login, logout, session validation, and short-lived game
handoff tokens (#91 and #92), the living-character roster (#94), and
authenticated character entry with durable gameplay state (#95). Player
death is temporary: the dedicated server keeps the character, its roster slot,
and its online lease, and the player respawns at a waypoint, so this service
exposes no death or archive endpoint. The `email`, `clock`, and
`game session` seams drive the handlers and their tests.

## Layout

```
services/auth/
├── cmd/portal/                 # entry point, env/flags, graceful shutdown
├── internal/account/           # accounts, sessions, login, game handoff tokens
├── internal/alerts/            # auth error + panic email alerts
├── internal/api/               # public account/session HTTP handlers
├── internal/config/            # online/offline config and validation
├── internal/database/          # SQLite open, WAL, migrations, schema checks
│   └── migrations/*.sql        # embedded, versioned migration authority
├── internal/health/            # public JSON health handler
├── internal/portal/            # HTTPS server lifecycle
├── internal/password/          # PBKDF2-HMAC-SHA256 encoded hashes
├── internal/ratelimit/         # fixed-window limits behind the clock seam
├── internal/email/             # shared Provider, SMTP transport, recording fake
├── internal/gamesession/       # Authenticated entry, online lease, durable state
├── internal/releases/          # read-only signed release manifest/artifact handler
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
| Release asset directory | `AUTH_RELEASE_DIR` | `-release-dir` | unset (release serving disabled) |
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
- The player launcher starts offline mode as `-mode offline -db
  <offline dir>/auth.db -addr 127.0.0.1:8091` and strips `AUTH_JOIN_CODE` from
  the child environment. Offline registration therefore skips the join code,
  but login and character entry still fail until email verification succeeds.
  The launcher's offline account session is a separate file from the online
  session. `./offline_parity_test.go` exercises the isolated databases and the
  same roster, entry, persistence, and town outcomes in both modes.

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
    "current_version": 9,
    "latest_version": 9
  }
}
```

`GET /health` and `GET /health/ready` are readiness probes. They include an
explicit `readiness` object with per-dependency `checks`:

```json
{
  "status": "ok",
  "liveness": "ok",
  "readiness": {"status": "ok", "checks": {"service": "ok", "database": "ok", "schema": "ok"}},
  "service": {"name": "auth-portal", "version": "dev", "status": "ok"},
  "database": {"status": "ok"},
  "schema": {"status": "ok", "current_version": 9, "latest_version": 9}
}
```

`GET /health/live` returns 200 without touching the database, so a liveness
probe cannot fail because SQLite is slow or locked. The handler pings SQLite
and compares the applied version in `schema_migrations` with the newest
embedded migration. The readiness endpoint returns HTTP 503 and
`"status": "degraded"` when:

- the database cannot be pinged (`database.status` is `"error"`), or
- the schema cannot be read (`schema.status` is `"unavailable"`), or
- the applied version is below the binary (`schema.status` is `"behind"`), or
- the database is newer than the binary (`schema.status` is `"ahead"`).

The response deliberately contains no file paths or driver errors; diagnostics
go to the structured server log.

Readiness is fail-closed: ops treats any non-`ok` readiness, a degraded auth
service, or an unreadable database as a non-zero health result.

## Logs and alerts

Auth writes JSON Lines to stderr with `time`, `level`, `service: "rpg-godot-auth"`,
`event`, and optional diagnostics. The shared redacting logger removes
passwords, verification/reset tokens, session/game/reconnect/run tokens, join
codes, API keys, Authorization headers, cookies, URL credentials, and
`password=`-style assignments. Request bodies are never logged.

Unexpected API failures and recovered HTTP panics raise one deduplicated email
through `internal/alerts`. Set `/etc/rpg-godot/alert.env`:

```sh
RPG_ALERT_EMAIL=ops@example.test
RPG_ALERT_STATE_FILE=/var/lib/rpg-godot/alerts.json
RPG_ALERT_DEDUPE_WINDOW=15m
RPG_SMTP_ADDR=smtp.example.test:587
RPG_SMTP_USERNAME=...
RPG_SMTP_PASSWORD=...
RPG_SMTP_FROM=alerts@example.test
RPG_SMTP_TLS=starttls
```

The same SMTP transport serves verification/reset mail and operational alerts.
Without `RPG_SMTP_ADDR`, transactional mail stays in the documented delayed
state and operational alerts remain journald-only. The ops health timer owns
recovery messages so a crash loop produces one alert and one recovery after the
service is stable, not one pair per restart.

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
the player can retry with resend. Without `RPG_SMTP_ADDR`, the portal uses
`email.Unconfigured`, so all registrations report delayed email.

### Verify

`POST /api/v1/verify`

```json
{ "token": "verification-code-from-the-email" }
```

Success is HTTP 200 with `{"status":"verified"}`. The token is looked up by
SHA-256 hash, checked for expiry, consumed conditionally, and the account's
`email_verified_at` is set in the same transaction. A second use, expired token,
or unknown token returns HTTP 400 with the same generic message.

When `AUTH_PUBLIC_URL` names the public portal base URL, the verification email
also carries a `GET /verify?token=…` link. That browser route consumes the same
single-use token and renders a small HTML result page, so a player can verify
without copying the code. The page sends `Referrer-Policy: no-referrer`, loads
no external resources, and the link is safe to open only once. Leave
`AUTH_PUBLIC_URL` unset to keep the code-only message. An email client that
prefetches links can consume the token; the player then requests a new email
and uses the code line.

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

### Password reset

`POST /api/v1/reset-request`

```json
{ "email": "player@example.com" }
```

Success is HTTP 202 and is identical for a registered address, an unknown
address, and a case variant of either:

```json
{
  "status": "accepted",
  "message": "If that address belongs to an account, a password-reset email is on its way."
}
```

The response deliberately omits the delivery state, because reporting
`delivery: "delayed"` only for known addresses would disclose registration.
A fresh token is issued only for a registered account. **Reset policy:**
issuing a new token marks every older unused reset token for that account as
used, so only the newest email works. Reset tokens are 32 random bytes from
`crypto/rand`, stored only as a SHA-256 hash, single-use, and expire one hour
after issue.

`POST /api/v1/reset-complete`

```json
{
  "token": "reset-code-from-the-email",
  "password": "new-eight-to-256-character-password"
}
```

Success is HTTP 200 with `{"status":"password_reset"}`. The token is looked up
by SHA-256 hash, checked for expiry, consumed conditionally, the password hash is
replaced, and **every existing session for the account is revoked** in the same
transaction. Unused game handoff tokens for the account are revoked too, so a
stolen session cannot survive the change. A second use, expired token, unknown
token, or reused token returns HTTP 400 with the same generic message.

The launcher window drives both endpoints (see
[`docs/LAUNCHER.md`](../../docs/LAUNCHER.md#window-password-recovery)). Because
the service revokes every session, the launcher drops its own saved session
after a successful reset and signs in again with the new password.

### Login

`POST /api/v1/login`

```json
{
  "email": "player@example.com",
  "password": "eight-to-256-characters"
}
```

Success is HTTP 200. The response contains the raw opaque session token, its
absolute expiry, and the account identity the launcher needs:

```json
{
  "status": "authenticated",
  "token": "opaque-session-token",
  "expires_at": "2026-03-02T10:00:00Z",
  "account_id": 1,
  "email": "player@example.com",
  "session_id": 7
}
```

A wrong password, an unknown email, an unverified account, and a syntactically
unusable address all return the same HTTP 401
`{"status":"invalid_credentials","error":"email or password is incorrect"}`.
The service verifies the supplied password against a throwaway PBKDF2 hash when
the address is unknown, so the expensive work and observable response do not
reveal whether the account exists or is verified.

A correct login for an account that already has an unexpired session returns
HTTP 409 with stable status `already_online` and creates no new session. The
old session stays active; the player must log out first or wait for the absolute
24-hour expiry.

### Logout

`POST /api/v1/logout` with `Authorization: Bearer <session-token>`.

Logout revokes the presented session and any outstanding unused game handoff
tokens for that session. It is idempotent. Missing, unknown, expired, and
already-revoked tokens all receive the same HTTP 200
`{"status":"logged_out"}` response, so the endpoint does not reveal token
validity.

### Session validation

`POST /api/v1/session` (also `/api/v1/session/validate`) with
`Authorization: Bearer <session-token>`. Success is HTTP 200:

```json
{
  "status": "valid",
  "account_id": 1,
  "email": "player@example.com",
  "session_id": 7,
  "expires_at": "2026-03-02T10:00:00Z"
}
```

Unknown, revoked, expired, and unverified sessions return HTTP 401 with
`{"status":"invalid_session"}`. Session, logout, and game-token endpoints also
accept the token as `{"token":"..."}` in the JSON body when no bearer header is
present; query strings and URLs never carry tokens.

### Game handoff token

`POST /api/v1/game-token` with a valid session bearer token exchanges the
session for a short-lived, single-use token:

```json
{
  "status": "issued",
  "token": "opaque-game-token",
  "expires_at": "2026-03-01T10:01:00Z"
}
```

The token lifetime is 60 seconds. It is stored only as a SHA-256 hash and is
bound to the issuing account and session. `POST /api/v1/game-token/consume`
accepts `{"token":"..."}` (or the token as a bearer credential) and returns the
account identity once:

```json
{
  "status": "accepted",
  "account_id": 1,
  "email": "player@example.com",
  "session_id": 7
}
```

Consumption checks the game token's own expiry, single-use state, and explicit
revocation, but not the account session's current validity. An already-connected
game therefore keeps its handoff when the 24-hour session expires. After expiry
`Authenticate`, the session endpoint, and a new game-token request all fail, so
a reconnect requires a fresh login. Explicit logout is different: it revokes
unused game tokens for that session, while already-consumed tokens and session
expiry do not. Reusing or consuming a revoked token returns generic HTTP 401
`{"status":"invalid_game_token"}`.

### Errors and rate limits

For registration, verification, and resend, an invalid join code returns 403
and an invalid email or password length returns 400. Login is deliberately
different: every credential failure, including a malformed address or a wrong
password, returns the same generic 401 `invalid_credentials` body. Malformed
JSON returns 400. Rate limiting returns 429 with `Retry-After`. Internal errors
return 500 with a generic message; the cause goes to the structured log without
request bodies or secrets.

Fixed-window limits use the injected clock seam and are per process:

| Operation | Per IP | Per email/account |
| --- | --- | --- |
| Registration | 10 / 15 min | 3 / 15 min |
| Verification | 30 / 15 min | 5 / 15 min |
| Resend | 5 / 15 min | 3 / 15 min |
| Reset request | 5 / 15 min | 3 / 15 min |
| Reset completion | 20 / 15 min | 10 / 15 min |
| Login | 20 / 15 min | 10 / 15 min |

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

### Session lifecycle and verified-session gate

Email verification is required before character entry. The account service
exposes the session operations the launcher, character API, and game handshake
share:

- `Login` verifies the password, rejects unverified accounts with the generic
  credentials error, refuses a second unexpired session with
  `ErrSessionActive`, and calls the same issuance path as `IssueSession`.
- `IssueSession(accountID)` refuses an account whose `email_verified_at` is
  null, refuses a second unexpired session, and stores only the SHA-256 hash of a
  32-byte random token. Sessions have a 24-hour absolute lifetime.
- `ValidateSession(token)` joins the session to its account and returns the
  principal plus absolute expiry. `Authenticate(token)` returns just the
  principal. Both reject unknown, revoked, expired, or **unverified** accounts.
- `Logout(token)` revokes the session and its outstanding unused game tokens.
  It is a no-op for unknown or already-revoked session tokens.
- `IssueGameToken(sessionToken)` validates the session and issues a 60-second
  single-use hashed token. `ConsumeGameToken(token)` consumes it once, rejects
  used/expired/revoked tokens, and returns the bound account/session principal
  without re-checking session expiry.

Character HTTP handlers call `Authenticate` before loading or mutating
characters. The game handshake uses `ConsumeGameToken`. The tests prove an unverified account cannot
receive a session, a session row injected for an unverified account cannot pass
the gate, explicit logout revokes an unused game token, and session expiry alone
does not revoke one that was already issued.

## Character API

Character endpoints are `POST`, require a verified session bearer token, and
return the same `Cache-Control: no-store` JSON envelope as the account API.
They are authenticated through `account.Service.Authenticate`, so an unknown,
revoked, expired, or unverified session returns HTTP 401
`{"status":"invalid_session"}` before any roster row is read.

An account owns at most three **living** characters. Created order is the list
order, and the account has at most one saved selection. Creating the first
character selects it automatically; later creations never steal an existing
selection.

### List

`POST /api/v1/characters/list` with an empty JSON body (`{}`) or a bearer token
and no body:

```json
{
  "status": "ok",
  "characters": [
    {
      "id": 7,
      "name": "Élodie",
      "body_color": "#aabbcc",
      "created_at": "2026-03-01T10:00:00Z"
    }
  ],
  "selected_id": 7,
  "limit": 3
}
```

`selected_id` is `0` when no character is selected. `characters` is always an
array, never `null`.

### Create

`POST /api/v1/characters/create`

```json
{ "name": "Élodie", "body_color": "#aabbcc" }
```

Success is HTTP 201:

```json
{
  "status": "created",
  "character": { "id": 7, "name": "Élodie", "body_color": "#aabbcc", "created_at": "2026-03-01T10:00:00Z" },
  "selected_id": 7,
  "message": "Character created."
}
```

Name rules: 3–16 characters after trimming, Unicode letters, numbers, ASCII
spaces, hyphens, and apostrophes only. Control characters are rejected anywhere
in the input. Names are unique case-insensitively across all accounts. The
display form keeps the player's casing; a case-folded `name_normalized` value
carries the uniqueness index. Body colours are `#rgb`, `#rrggbb`,
`#rrggbbaa`, or a 4–24 letter colour name, stored lowercased.

### Select

`POST /api/v1/characters/select`

```json
{ "character_id": 7 }
```

Success is HTTP 200 with `{"status":"selected","character":{...},"selected_id":7}`.
A character owned by another account returns HTTP 404
`character_not_found`; the response does not disclose which case occurred.

### Delete

`POST /api/v1/characters/delete`

```json
{ "character_id": 7, "name": "Élodie" }
```

`name` is the confirmation the player typed. The service compares it to the
stored display name after trimming and case folding, so the player may differ in
case but must still supply the full name. On success the character row is
deleted, its saved selection disappears through the foreign-key cascade, and a
`character_audit_log` row records the account, character id, name, and time in
the same transaction. Response:

```json
{
  "status": "deleted",
  "name": "Élodie",
  "selected_id": 0,
  "message": "Character deleted. The slot is free for a new character."
}
```

Deletion never writes a `dead_characters` row. Nothing in the service writes
that table any more; a deliberate deletion only frees the slot.

### Character errors

| HTTP | `status` | Meaning |
| --- | --- | --- |
| 400 | `invalid_character_name` | Name length or alphabet is outside the rules |
| 400 | `invalid_body_color` | Colour is not a supported hex value or name |
| 400 | `name_mismatch` | Typed confirmation does not match the stored name |
| 401 | `invalid_session` | Session is unknown, revoked, expired, or unverified |
| 404 | `character_not_found` | No such character for this account |
| 409 | `duplicate_character_name` | Another character already uses the name, ignoring case |
| 409 | `character_limit` | The account already owns three living characters |
| 429 | `rate_limited` | Too many roster mutations; `Retry-After` is set |

Roster mutations share a per-account fixed window of 30 changes per 15 minutes.
Listing is not limited. The schema trigger and unique indexes remain the
backstop for the three-character cap and case-insensitive names under races;
the service maps those database errors to the same stable statuses.

## Administration and account deletion

There is **no self-service account-deletion endpoint**. A POST to any account
deletion-looking route returns 404. Deletion and recovery are operator-only
commands in the ops service (`ops admin`), run from an SSH shell and guarded by
an explicit email grant and an audit row. The auth service has no admin HTTP
route and no game RPC for them.

Migration `009_admin.sql` adds:

- `admin_users`: the explicit email allowlist. Registration never writes it and
  no trigger grants privilege, so the first registrant is never an
  administrator. The first grant is an explicit owner bootstrap by the local
  operator; later grants require an active owner. Revocation keeps history and
  at most one active row exists per address.
- `admin_audit_log`: who, what, target, result, and timestamp for every admin
  action. It has no foreign key to `accounts`, so deleting an account cannot
  erase its own audit trail.

**Account-deletion cascade policy.** One admin transaction deletes the account
row and, through foreign-key cascades, its living characters, character
selections, online leases, sessions, game handoff tokens, email/reset tokens,
and per-account character-audit rows. The command verifies those tables are
empty for the account before committing. Public `dead_characters` rows are
**retained**: they are dormant historical data containing only a display name and
death time, with no email, account id, or other personally identifying field.
Account deletion neither creates nor removes them.

**Recovery.** An operator can revoke sessions and unused game tokens, mark the
email verified, and/or force a password reset. A forced reset code is written
only to a new `0600` file chosen by the operator; the raw code is never printed
in command output, logs, or the audit row. Rate-limit/lockout windows are held
in memory by the auth process, so there is no persistent lockout row to clear;
restarting auth clears those windows.

## Game session API

The dedicated Godot server is the gameplay authority, but this service is the
only writer of the auth database. The operator-only `ops admin` CLI is the one
deliberate exception: it writes only the admin/account changes documented
above, inside `BEGIN IMMEDIATE` transactions, and never from a network
listener. It reaches these endpoints over loopback with
`--auth-url=`. The game server never opens SQLite.

All game endpoints are `POST`, return `Cache-Control: no-store`, and use the
same generic JSON envelope as the account API. Character entry, save, switch,
and leave authenticate with the per-character run token. The town timeline
endpoints are service-internal and rely on the listener being loopback-only;
they carry no account credential because the town is global.

### Enter

`POST /api/v1/game/enter`

```json
{
  "game_token": "single-use-game-handoff-token",
  "character_id": 7,
  "protocol": 1,
  "server_id": "vps-1"
}
```

`character_id` may be omitted or `0` to use the account's saved selection. The
service rejects an incompatible `protocol` **before** consuming the one-shot
game token. It then consumes the token, enforces one online character per
account, and attaches the character in one transaction. Success is HTTP 200:

```json
{
  "status": "entered",
  "token": "opaque-run-token",
  "expires_at": "2026-03-01T10:02:00Z",
  "account_id": 1,
  "session_id": 7,
  "character": {
    "id": 7,
    "name": "Ayla",
    "body_color": "#aabbcc",
    "created_at": "2026-03-01T10:00:00Z",
    "state": {
      "health": 63.5,
      "position": [44.0, 0.05, 11.0],
      "equipped_weapon_id": "bow",
      "skill_cooldowns": {"evasive_shot": 1796114833307},
      "dodge_charges": 1,
      "dodge_recharge_at_ms": 1796114828307,
      "dodge_cooldown_at_ms": 1796114825507,
      "deaths": 4,
      "played_seconds": 321.5
    }
  }
}
```

The opaque run token is scoped to this one online character. Only its SHA-256
hash is stored in `active_game_characters`. It is presented as
`Authorization: Bearer <run token>` for save, switch, and leave. The account
session token never travels to the game server.

A second entry for an account whose lease is still live returns HTTP 409
`{"status":"character_online"}`. The policy is reject, not replace. An expired
lease is replaced, so a crashed game server cannot lock a player out for more
than the two-minute lease window. A clean disconnect releases the lease
immediately.

### Character lobby token lifecycle

`POST /api/v1/game/lobby` consumes a game token and returns the roster, a
`lobby_token`, and `expires_in_ms`. The lobby endpoints (`/game/lobby/list`,
`create`, `select`, `delete`, `enter`) present that token as
`Authorization: Bearer <lobby token>`; no endpoint exists beyond these.

The token lives in process memory and is timed only by the injected clock. One
constant, `gamesession.LobbyTTL` (five minutes), is the lifetime: the lobby
enforces it, reports it as `expires_in_ms`, and the game server adopts it as its
lobby timeout. A refused token returns HTTP 401 with one stable `status`:

| `status` | Meaning |
| --- | --- |
| `lobby_expired` | The TTL elapsed on the injected clock |
| `lobby_logged_out` | The account logged out |
| `lobby_reset` | A password reset revoked every lobby |
| `invalid_lobby_token` | Unknown: never issued here, already used by `lobby/enter`, pruned, or issued by another auth instance |

Expired and revoked entries are kept for one more TTL so a stale token keeps its
precise reason, then pruned on the same clock. A second auth instance has its own
memory, so its tokens are unknown here; no instance-aware token format exists.

### Save

`POST /api/v1/game/save` with a run token and `{"state":{...}}`. The service
transactionally writes health, position, the equipped weapon stable ID,
absolute skill cooldown deadlines, dodge charges and timing, and lifetime
metadata, then renews the lease. Success is HTTP 200 `{"status":"saved",
"character":{...}}` with the post-write row.

Validation rejects out-of-range health or position, malformed stable IDs, more
than 64 skill cooldowns, implausible dodge values, and negative lifetime fields
with HTTP 400 `{"status":"invalid_game_state"}`. Unknown JSON keys (combo
counters, animation phases, input buffers, velocity) are ignored and never
stored. An unknown, expired, or released run token returns HTTP 401
`{"status":"invalid_game_token"}`.

### Switch

`POST /api/v1/game/switch` with a run token, `{"character_id": 8, "state":{...}}`.
In one transaction the service saves the outgoing character, verifies the
selected character belongs to the same account, and repoints the lease. Either
both changes commit or neither does; a failed switch never leaves the outgoing
body unsaved or the account attached to a character it does not own. Success is
HTTP 200 `{"status":"switched","character":{...}}`.

### Leave

`POST /api/v1/game/leave` with a run token and final `{"state":{...}}`. Saves the
final state and deletes the online lease in one transaction. Success is HTTP 200
`{"status":"left","character":{...}}`.

### Death

There is no death endpoint. Death is a temporary, per-player event handled by
the dedicated server (see `docs/NETWORKING.md`): the living character, its
roster slot, and its online lease stay in place, the player respawns at a town
waypoint, and the lifetime `deaths` counter is persisted through the ordinary
save. `POST /api/v1/game/death` and the former public archive endpoints
(`/api/v1/archive`, `/api/v1/archive/list`) are no longer routed.

### Town timeline

`POST /api/v1/game/town/load` and `POST /api/v1/game/town/save` persist the
durable shared town timeline. They are service-internal: the auth listener is
loopback-only, and only the dedicated game server calls them. No account token
is involved because the town is global rather than owned by a character.

```json
// load request
{"server_id": "vps-1"}
// load response (found)
{"status":"ok","found":true,
 "town":{"version":1,"phase":"countdown","respawn_at_ms":1796114833307,
         "enemies":[{"slot":0,"content_id":"summoner",
                     "post":[8.0,0.05,1.0],"alive":false,"health":0.0}]}}
// save request
{"server_id":"vps-1",
 "town":{"version":1,"phase":"countdown","respawn_at_ms":1796114833307,
         "enemies":[...]}}
// save response
{"status":"saved"}
```

The whole document is one `world_state` row under the key `town_timeline`.
`Save` validates the version, phase, absolute deadline, and every roster slot,
then upserts the row in one transaction: the deadline and roster cannot commit
separately. `Load` returns `found:false` when the row does not exist yet (a
first run). Actor IDs and live positions are runtime state and are rejected by
omission: unknown JSON fields are ignored and never stored. Malformed state
returns 400 `invalid_town_state`; a newer snapshot version returns 409
`unsupported_town_state_version`. This adds no new table or migration: the
versioned document reuses the `world_state` table created by migration `003`.

## Release assets

Set `AUTH_RELEASE_DIR` (or `-release-dir`) to an operator-owned directory of
published release files. The service mounts it read-only at `/releases/` on the
same loopback listener, so Caddy or another public proxy can expose
`/releases/*` without a second process.

```sh
go run ./cmd/portal -mode online -release-dir /srv/rpg-godot/releases
```

```sh
# Signed manifest and its detached signature.
curl -fsS https://auth.example.com/releases/release-manifest.json
curl -fsS https://auth.example.com/releases/release-manifest.json.sig

# Client, server, and launcher artifacts named by the manifest.
curl -fLO https://auth.example.com/releases/RpgGodot-linux-x86_64
```

The handler:

- serves only `GET` and `HEAD`, and only regular files (no directory listing),
- rejects empty paths, directory paths, and `..` traversal segments,
- sets `Content-Type: application/json` for `.json` and `.sig`,
  `application/vnd.microsoft.portable-executable` for `.exe`,
  `text/plain; charset=utf-8` for `.sha256`/`.txt`, and
  `application/octet-stream` otherwise,
- sets `Cache-Control: no-cache, max-age=0, must-revalidate` for the mutable
  manifest, signature, and checksum files, and
  `Cache-Control: public, max-age=3600` for artifacts, and
- adds `X-Content-Type-Options: nosniff`.

Release signing and verification are documented in
[`docs/RELEASES.md`](../../docs/RELEASES.md). The handler does not verify
signatures; it only serves the already-signed files. Verification happens in
the launcher and in the release workflow.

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
| `game_handoff_tokens` | Hashed, single-use, revocable 60-second game tokens bound to an account/session |
| `living_characters` | Up to three per account, case-insensitive unique name, durable gameplay state, lifetime metadata |
| `character_selections` | One saved character per account, removed with the character |
| `active_game_characters` | One online lease per account: hashed run token, server, protocol, expiry |
| `character_audit_log` | Immutable deletion records |
| `dead_characters` | Dormant historical data from the retired permanent-death design: name, death time, and an internal character id. Nothing writes or serves it; existing rows are kept untouched |
| `world_state` | Transactional key/value state such as the town respawn deadline |
| `content_versions` | Immutable content packs with at most one active version |
| `admin_users` | Explicit administrator allowlist and role grants, with revocation history |
| `admin_audit_log` | Immutable operator action trail; no foreign key to accounts so deletion cannot erase it |
| `schema_migrations` | Applied version, name, checksum, and timestamp |

Uniqueness, foreign keys, character limits, and session limits are enforced by
the schema (indexes, checks, and triggers) as well as by the service handlers.
A new session insert first revokes any expired unrevoked session for that
account, so an expired login does not block a fresh one. Migration `008` and
its legacy `dead_characters` constraints stay in the migration history because
applied migrations are checksummed and immutable; they carry no product
behaviour.

## Tests

```sh
go vet ./...
go test ./...
```

The suite uses real temporary SQLite files, real `httptest` HTTP and TLS
listeners, a fake clock, and `email.Fake`. The HTTPS integration journey in
`internal/api/https_integration_test.go` drives one account through
registration, email verification, login, session validation, password reset,
and character creation over TLS. It covers migration
apply/reapply/checksum and concurrent-start behavior, table and WAL/foreign-key setup, case-insensitive email and
character-name uniqueness, the three-character limit, one-active-session
enforcement, transactional rollback, content-version
activation, world state, online/offline configuration isolation, TLS validation,
and the health contract.

Account coverage includes join-code policy (online required, offline optional),
password length and encoded PBKDF2 storage, salted hashes, case-insensitive
duplicate registration with identical observable responses, single-use 24-hour
verification tokens, resend invalidating older tokens, delayed-email states,
per-IP and per-account rate limits driven by the fake clock, non-disclosing
resend responses, and the verified-session gate (including an unverified session
row that `Authenticate` rejects). Password-reset coverage uses the same fake
email provider and clock to prove generic request responses, hashed single-use
one-hour tokens, older-token invalidation, expiry rejection, old-password
rejection, session revocation, and per-IP/per-account limits for both request
and completion.

Character coverage includes Unicode, apostrophe, hyphen, whitespace, and
control-character name validation, case-insensitive duplicates (ASCII and
Unicode), the three-character cap, body-colour validation, list order, saved
selection, automatic selection of the first character, typed-name deletion
(including case-insensitive matching and rejection), slot reuse after deletion,
per-account deletion audit rows, ownership isolation between accounts, and the
per-account mutation limit. HTTP coverage adds stable status strings and 401
responses for every roster endpoint.

Login coverage includes generic 401 responses for unknown, wrong-password, and
unverified accounts (with an observed password-verification call on the unknown
path), the 409 `already_online` second login, hashed 24-hour session rows,
idempotent non-disclosing logout, session validation, per-IP and per-account
login limits with `Retry-After`, hashed single-use 60-second game tokens, logout
revoking unused game tokens, and the active-game-survives-session-expiry rule
(with the contrast that only explicit logout revokes an unused token).

Game-session coverage proves protocol rejection before token consumption, one
online character per account, lease expiry and replacement, durable save/reload
across a second service instance (a restart), atomic switch that saves the
outgoing row, untouched rows after rejected state, ownership isolation, and the
absence of transient columns. HTTP coverage adds the
enter/save/switch/leave statuses, unknown-key dropping,
invalid-state rejection, and invalid run tokens.

Town-timeline coverage opens a real SQLite file, saves a cleared roster and
absolute deadline, closes and reopens the database (a simulated restart), and
proves the same deadline and every roster slot's alive/health state come back
unchanged. It also proves the stored deadline stays absolute rather than being
reset, a later save replaces the whole document atomically, malformed states are
rejected, and the HTTP load/save endpoints round-trip the versioned document.

Release-handler coverage writes a fake signed release directory (manifest,
detached ed25519 signature, and artifact), serves it through
`/releases/`, verifies the downloaded signature with the test key, and asserts
the JSON/octet-stream content types, mutable-manifest versus cacheable-artifact
headers, `nosniff`, `HEAD` behavior, method rejection, missing files,
directories, and path traversal rejection. Configuration coverage proves
`AUTH_RELEASE_DIR` is optional but must point at an existing directory.

The admin schema test proves migration `009_admin.sql` creates the allowlist and
audit tables, and the HTTP coverage asserts that account-deletion-looking routes
return 404, so self-service deletion cannot be added accidentally.
