-- Living characters and the public dead archive.
--
-- Characters belong to exactly one account. Names are unique case-insensitively
-- through SQLite's NOCASE collation (ASCII folding at the database layer; the
-- service additionally normalizes Unicode names before insert). Death moves a
-- character out of living_characters and into dead_characters atomically in the
-- service transaction.

CREATE TABLE living_characters (
    id                INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id        INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    name              TEXT NOT NULL COLLATE NOCASE UNIQUE,
    body_color        TEXT NOT NULL,
    health            REAL NOT NULL DEFAULT 100.0 CHECK (health >= 0),
    position_x        REAL NOT NULL DEFAULT 0,
    position_y        REAL NOT NULL DEFAULT 0,
    position_z        REAL NOT NULL DEFAULT 0,
    equipped_weapon_id TEXT,
    cooldowns_json    TEXT NOT NULL DEFAULT '{}',
    dodge_charges     INTEGER NOT NULL DEFAULT 2 CHECK (dodge_charges >= 0),
    dodge_recharge_at TEXT,
    created_at        TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    updated_at        TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    CHECK (length(trim(name)) BETWEEN 3 AND 16),
    CHECK (length(body_color) BETWEEN 4 AND 32)
) STRICT;

CREATE INDEX living_characters_account_idx
    ON living_characters(account_id);

-- The three-character limit is a database backstop. The service also checks it
-- before insert and returns a friendly error.
CREATE TRIGGER living_characters_max_three
BEFORE INSERT ON living_characters
WHEN (SELECT COUNT(*) FROM living_characters WHERE account_id = NEW.account_id) >= 3
BEGIN
    SELECT RAISE(ABORT, 'account already has three living characters');
END;

-- The public archive intentionally contains only name and death time. It has
-- no email, account id, cause, killer, or location, so it can be exposed to
-- every player without extra filtering.
CREATE TABLE dead_characters (
    id      INTEGER PRIMARY KEY AUTOINCREMENT,
    name    TEXT NOT NULL,
    died_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    CHECK (length(trim(name)) BETWEEN 3 AND 16)
) STRICT;

CREATE INDEX dead_characters_died_at_idx
    ON dead_characters(died_at DESC, id DESC);

-- Keep the global archive bounded at 50 records. When the 51st record arrives,
-- the oldest record is deleted in the same statement/transaction as the insert.
CREATE TRIGGER dead_characters_cap_50
AFTER INSERT ON dead_characters
BEGIN
    DELETE FROM dead_characters
    WHERE id NOT IN (
        SELECT id
        FROM dead_characters
        ORDER BY died_at DESC, id DESC
        LIMIT 50
    );
END;
