-- Accounts, single-use email tokens, and opaque sessions.
--
-- Timestamps are ISO-8601 UTC strings. That keeps SQLite ordering identical to
-- chronological ordering and lets Go, the admin CLI, and backups read values
-- without a timestamp codec.
--
-- The auth service is the only migration authority. See services/auth/README.md.

CREATE TABLE accounts (
    id                INTEGER PRIMARY KEY AUTOINCREMENT,
    email             TEXT NOT NULL COLLATE NOCASE UNIQUE,
    password_hash     TEXT NOT NULL,
    email_verified_at TEXT,
    created_at        TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    updated_at        TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    CHECK (length(trim(email)) > 2),
    CHECK (instr(email, '@') > 1),
    CHECK (length(password_hash) > 0)
) STRICT;

-- Verification and reset tokens are stored only as hashes. Each token row is
-- single-use: handlers must set used_at in the same transaction that consumes
-- it. Initial policy is 24 hours for verification and 1 hour for reset.
CREATE TABLE email_tokens (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    kind       TEXT NOT NULL CHECK (kind IN ('verify_email', 'reset_password')),
    token_hash TEXT NOT NULL UNIQUE CHECK (length(token_hash) >= 32),
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    expires_at TEXT NOT NULL,
    used_at    TEXT,
    CHECK (expires_at > created_at)
) STRICT;

CREATE INDEX email_tokens_account_kind_idx
    ON email_tokens(account_id, kind, expires_at);

-- Session tokens are opaque random values stored only as hashes. An account
-- may have at most one unrevoked session. Logout and expiry must set revoked_at
-- before a new login inserts a row; the absolute lifetime is checked by the
-- service. This partial unique index makes the one-active-session rule a
-- database invariant rather than a convention.
CREATE TABLE sessions (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id   INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    token_hash   TEXT NOT NULL UNIQUE CHECK (length(token_hash) >= 32),
    created_at   TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    expires_at   TEXT NOT NULL,
    last_seen_at TEXT,
    revoked_at   TEXT,
    CHECK (expires_at > created_at)
) STRICT;

CREATE UNIQUE INDEX sessions_one_active_per_account
    ON sessions(account_id)
    WHERE revoked_at IS NULL;

CREATE INDEX sessions_expiry_idx
    ON sessions(expires_at)
    WHERE revoked_at IS NULL;

-- An expired session no longer blocks a new login. The login handler still
-- checks expiry and sets revoked_at for logout; this trigger is the database
-- backstop for the "one active session" invariant when the old row has simply
-- aged out.
CREATE TRIGGER sessions_revoke_expired_before_insert
BEFORE INSERT ON sessions
WHEN EXISTS (
    SELECT 1
    FROM sessions
    WHERE account_id = NEW.account_id
      AND revoked_at IS NULL
      AND expires_at <= strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
)
BEGIN
    UPDATE sessions
    SET revoked_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
    WHERE account_id = NEW.account_id
      AND revoked_at IS NULL
      AND expires_at <= strftime('%Y-%m-%dT%H:%M:%fZ', 'now');
END;
