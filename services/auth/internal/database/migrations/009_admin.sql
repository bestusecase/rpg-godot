-- Operator-only administrator allowlist, grants, and audit trail.
--
-- Registration never confers privilege. There is deliberately no trigger,
-- foreign key, or default row that could promote the first account: an
-- administrator exists only after the local ops CLI writes an explicit grant.
-- The CLI is the only writer of these tables. It is an operator tool reachable
-- from an SSH shell, never from an HTTP endpoint or game RPC.
--
-- email is intentionally not unique: revoking a grant keeps its history, and a
-- later re-grant inserts a new row. The partial unique index permits at most
-- one active grant per address while retaining every historical grant.
--
-- admin_audit_log has no foreign key to accounts. Deleting an account must not
-- erase the record of who performed the deletion, which account was targeted,
-- and whether the action succeeded.

CREATE TABLE admin_users (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    email      TEXT NOT NULL COLLATE NOCASE,
    role       TEXT NOT NULL DEFAULT 'operator'
               CHECK (role IN ('owner', 'operator')),
    note       TEXT NOT NULL DEFAULT '',
    granted_by TEXT NOT NULL,
    granted_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    revoked_by TEXT,
    revoked_at TEXT,
    CHECK (length(trim(email)) > 2),
    CHECK (instr(email, '@') > 1)
) STRICT;

CREATE UNIQUE INDEX admin_users_one_active_grant
    ON admin_users(email)
    WHERE revoked_at IS NULL;

CREATE INDEX admin_users_active_idx
    ON admin_users(email, role)
    WHERE revoked_at IS NULL;

CREATE TABLE admin_audit_log (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    occurred_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    actor       TEXT NOT NULL,
    actor_role  TEXT NOT NULL DEFAULT '',
    action      TEXT NOT NULL,
    target_kind TEXT NOT NULL,
    target      TEXT NOT NULL,
    result      TEXT NOT NULL CHECK (result IN ('ok', 'denied', 'failed')),
    detail      TEXT NOT NULL DEFAULT ''
) STRICT;

CREATE INDEX admin_audit_log_occurred_idx
    ON admin_audit_log(occurred_at DESC, id DESC);

CREATE INDEX admin_audit_log_action_idx
    ON admin_audit_log(action, occurred_at DESC, id DESC);
