-- Persistent town state and live content-version metadata.

-- Small key/value store for authoritative world state such as the town-clear
-- respawn deadline. Values are JSON text so the Godot server can evolve the
-- shape without a migration for every tunable. Writes use transactions.
CREATE TABLE world_state (
    key        TEXT PRIMARY KEY,
    value      TEXT NOT NULL,
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
) STRICT;

-- Content packs are immutable and identified by a stable version string and
-- manifest hash. Exactly one row may be active; previous packs remain as
-- superseded rows for rollback. Activation is a transaction that supersedes
-- the old active row and activates the new one.
CREATE TABLE content_versions (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    content_version TEXT NOT NULL UNIQUE,
    schema_version  INTEGER NOT NULL CHECK (schema_version > 0),
    manifest_hash   TEXT NOT NULL CHECK (length(manifest_hash) >= 32),
    source_commit   TEXT,
    status          TEXT NOT NULL DEFAULT 'staged'
                    CHECK (status IN ('staged', 'active', 'superseded', 'rolled_back')),
    created_at      TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    activated_at    TEXT,
    CHECK (status <> 'active' OR activated_at IS NOT NULL)
) STRICT;

CREATE UNIQUE INDEX content_versions_one_active
    ON content_versions(status)
    WHERE status = 'active';
