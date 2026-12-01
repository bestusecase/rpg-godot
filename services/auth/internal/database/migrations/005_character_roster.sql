-- Living-character roster support: normalized names, a saved selection, and a
-- deletion audit.
--
-- living_characters.name keeps the display form. The service additionally
-- stores a Unicode case-folded name_normalized value, which is the authority
-- for case-insensitive uniqueness; the original NOCASE unique constraint stays
-- as a database backstop for ASCII names.
--
-- Deleting a character removes the row from living_characters, writes an
-- immutable audit row, and never inserts a dead_characters archive record.
-- Death is a separate game event handled by a later ticket.

ALTER TABLE living_characters ADD COLUMN name_normalized TEXT NOT NULL DEFAULT '';

-- Backfill any pre-existing rows so the unique index can be created. Character
-- creation had no HTTP surface before this migration, so rows are fixtures at
-- most; the ASCII lower() is a safe approximation for the backfill.
UPDATE living_characters
SET name_normalized = lower(trim(name))
WHERE name_normalized = '';

CREATE UNIQUE INDEX living_characters_name_normalized_uniq
    ON living_characters(name_normalized);

-- One selected character per account. The selection is a convenience for the
-- launcher; membership in living_characters remains the authority on what the
-- account owns. Deleting a character removes the selection through the foreign
-- key cascade.
CREATE TABLE character_selections (
    account_id   INTEGER PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
    character_id INTEGER NOT NULL REFERENCES living_characters(id) ON DELETE CASCADE,
    selected_at  TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
) STRICT;

CREATE INDEX character_selections_character_idx
    ON character_selections(character_id);

-- Deletion history. character_id is intentionally not a foreign key: the
-- referenced row is gone. The audit row keeps the account, the id, and the
-- display name so a deletion can be investigated after the fact.
CREATE TABLE character_audit_log (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id     INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    character_id   INTEGER NOT NULL,
    character_name TEXT NOT NULL,
    action         TEXT NOT NULL CHECK (action IN ('create', 'select', 'delete')),
    occurred_at    TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
) STRICT;

CREATE INDEX character_audit_log_account_idx
    ON character_audit_log(account_id, occurred_at DESC, id DESC);
