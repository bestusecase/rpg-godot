-- Short-lived game handoff tokens.
--
-- A launcher exchanges its opaque account session for a one-time game token and
-- writes only that game token into the local handoff descriptor. The Godot
-- handshake consumes the token at most once. Game tokens are bound to the
-- account and session that issued them but are deliberately not invalidated by
-- session expiry: an already-connected game keeps running when its 24-hour
-- session ages out. A reconnect must obtain a new session first.
--
-- Explicit logout is different: it revokes unused game tokens for that session
-- so a token that has not reached the game cannot be used after the player
-- signs out. Already-consumed tokens are unaffected because they already
-- belong to a connected game.
--
-- Tokens are stored only as SHA-256 hashes. The service checks expiry and marks
-- used_at or revoked_at in the same conditional update that consumes a token.

CREATE TABLE game_handoff_tokens (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    session_id INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    token_hash TEXT NOT NULL UNIQUE CHECK (length(token_hash) >= 32),
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    expires_at TEXT NOT NULL,
    used_at    TEXT,
    revoked_at TEXT,
    CHECK (expires_at > created_at)
) STRICT;

CREATE INDEX game_handoff_tokens_session_idx
    ON game_handoff_tokens(session_id, expires_at);

CREATE INDEX game_handoff_tokens_account_idx
    ON game_handoff_tokens(account_id, expires_at);

-- Cleanup and expiry sweeps only need live unused rows.
CREATE INDEX game_handoff_tokens_expiry_idx
    ON game_handoff_tokens(expires_at)
    WHERE used_at IS NULL AND revoked_at IS NULL;
