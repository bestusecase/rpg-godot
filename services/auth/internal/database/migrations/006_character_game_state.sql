-- Durable online character state and the one-character-online lease.
--
-- living_characters already owns identity (account, name, body colour), health,
-- position, the equipped weapon stable ID, the dodge charge count, and a
-- cooldowns blob. This migration adds the remaining durable gameplay fields:
--
--   * skill cooldown expiry timestamps live in cooldowns_json as a map from the
--     validated skill stable ID to an absolute Unix-epoch millisecond deadline.
--   * dodge recharge and post-dodge gate deadlines are absolute epoch
--     milliseconds so a restart does not restart a timer.
--   * lifetime metadata: played seconds and death count.
--   * last_played_at records the newest successful save.
--
-- Transient presentation state (combo counters, animation phases, input
-- buffers, velocity) is deliberately absent. The auth service ignores unknown
-- state keys, so a client or server cannot smuggle them into the database.
--
-- active_game_characters is the one-online-character lease. account_id is the
-- primary key, so the schema enforces at most one online character per account
-- in addition to the service check. The lease is renewed by each save, so a
-- crashed game server releases its character when expires_at passes.
-- run_token_hash is a hashed opaque token the game server presents for
-- save/switch/leave; the account session token never travels to the game
-- server.

ALTER TABLE living_characters
    ADD COLUMN deaths INTEGER NOT NULL DEFAULT 0 CHECK (deaths >= 0);

ALTER TABLE living_characters
    ADD COLUMN played_seconds REAL NOT NULL DEFAULT 0 CHECK (played_seconds >= 0);

ALTER TABLE living_characters
    ADD COLUMN dodge_recharge_at_ms INTEGER NOT NULL DEFAULT 0
    CHECK (dodge_recharge_at_ms >= 0);

ALTER TABLE living_characters
    ADD COLUMN dodge_cooldown_at_ms INTEGER NOT NULL DEFAULT 0
    CHECK (dodge_cooldown_at_ms >= 0);

ALTER TABLE living_characters
    ADD COLUMN last_played_at TEXT;

CREATE TABLE active_game_characters (
    account_id     INTEGER PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
    character_id   INTEGER NOT NULL REFERENCES living_characters(id) ON DELETE CASCADE,
    session_id     INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    run_token_hash TEXT NOT NULL UNIQUE CHECK (length(run_token_hash) >= 32),
    server_id      TEXT NOT NULL DEFAULT '',
    protocol       INTEGER NOT NULL CHECK (protocol > 0),
    entered_at     TEXT NOT NULL,
    renewed_at     TEXT NOT NULL,
    expires_at     TEXT NOT NULL,
    CHECK (expires_at > entered_at)
) STRICT;

CREATE INDEX active_game_characters_character_idx
    ON active_game_characters(character_id);

-- Expiry sweeps and stale-lease replacement only need the deadline.
CREATE INDEX active_game_characters_expiry_idx
    ON active_game_characters(expires_at);
