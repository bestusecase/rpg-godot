package admin

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"
)

// Grant is one administrator allowlist row. Revoked rows are retained as
// history; only rows with a nil RevokedAt are active.
type Grant struct {
	ID        int64      `json:"id"`
	Email     string     `json:"email"`
	Role      string     `json:"role"`
	Note      string     `json:"note,omitempty"`
	GrantedBy string     `json:"granted_by"`
	GrantedAt time.Time  `json:"granted_at"`
	RevokedBy *string    `json:"revoked_by,omitempty"`
	RevokedAt *time.Time `json:"revoked_at,omitempty"`
	Bootstrap bool       `json:"bootstrap,omitempty"`
}

// IsOwner reports whether this grant may manage grants and run owner-only
// operations.
func (g Grant) IsOwner() bool { return g.Role == RoleOwner }

// AuditEntry is one immutable admin action record.
type AuditEntry struct {
	ID         int64     `json:"id"`
	OccurredAt time.Time `json:"occurred_at"`
	Actor      string    `json:"actor"`
	ActorRole  string    `json:"actor_role,omitempty"`
	Action     string    `json:"action"`
	TargetKind string    `json:"target_kind"`
	Target     string    `json:"target"`
	Result     string    `json:"result"`
	Detail     string    `json:"detail,omitempty"`
}

func (s *Store) activeGrant(ctx context.Context, q queryer, email string) (Grant, bool, error) {
	var (
		grant     Grant
		grantedAt string
		revokedAt sql.NullString
		revokedBy sql.NullString
	)
	err := q.QueryRowContext(ctx, `
SELECT id, email, role, note, granted_by, granted_at, revoked_by, revoked_at
FROM admin_users
WHERE email = ? AND revoked_at IS NULL`, email).Scan(
		&grant.ID, &grant.Email, &grant.Role, &grant.Note, &grant.GrantedBy, &grantedAt,
		&revokedBy, &revokedAt,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return Grant{}, false, nil
	}
	if err != nil {
		return Grant{}, false, fmt.Errorf("read administrator grant: %w", err)
	}
	parsed, err := parseTimestamp(grantedAt)
	if err != nil {
		return Grant{}, false, fmt.Errorf("parse grant time: %w", err)
	}
	grant.GrantedAt = parsed
	if revokedBy.Valid {
		grant.RevokedBy = &revokedBy.String
	}
	if revokedAt.Valid {
		value, err := parseTimestamp(revokedAt.String)
		if err != nil {
			return Grant{}, false, fmt.Errorf("parse revoke time: %w", err)
		}
		grant.RevokedAt = &value
	}
	return grant, true, nil
}

func (s *Store) activeAdminCount(ctx context.Context, q queryer) (int, error) {
	var count int
	if err := q.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM admin_users WHERE revoked_at IS NULL`,
	).Scan(&count); err != nil {
		return 0, fmt.Errorf("count administrators: %w", err)
	}
	return count, nil
}

func (s *Store) activeOwnerCount(ctx context.Context, q queryer) (int, error) {
	var count int
	if err := q.QueryRowContext(ctx, `
SELECT COUNT(*) FROM admin_users WHERE revoked_at IS NULL AND role = ?`, RoleOwner,
	).Scan(&count); err != nil {
		return 0, fmt.Errorf("count owners: %w", err)
	}
	return count, nil
}

// authorize resolves the actor to an active grant. A missing actor, an unknown
// actor, or an operator attempting an owner-only action writes a denied audit
// row before returning. When allowBootstrap is true and no grant exists yet,
// the first explicit CLI grant is allowed and recorded as a local bootstrap.
func (s *Store) authorize(
	ctx context.Context,
	conn *sql.Conn,
	actor, action, targetKind, target string,
	requireOwner, allowBootstrap bool,
) (Grant, error) {
	actor = strings.ToLower(strings.TrimSpace(actor))
	if actor == "" {
		_ = s.audit(ctx, conn, "unknown", "", action, targetKind, target, ResultDenied, "actor email is required")
		return Grant{}, keepAudit(ErrActorRequired)
	}
	grant, ok, err := s.activeGrant(ctx, conn, actor)
	if err != nil {
		return Grant{}, err
	}
	if !ok {
		count, err := s.activeAdminCount(ctx, conn)
		if err != nil {
			return Grant{}, err
		}
		if allowBootstrap && count == 0 {
			bootstrap := Grant{Email: actor, Role: RoleOwner, Bootstrap: true}
			return bootstrap, nil
		}
		_ = s.audit(ctx, conn, actor, "", action, targetKind, target, ResultDenied,
			"actor has no active administrator grant")
		return Grant{}, keepAudit(ErrNotAuthorized)
	}
	if requireOwner && grant.Role != RoleOwner {
		_ = s.audit(ctx, conn, actor, grant.Role, action, targetKind, target, ResultDenied,
			"owner role is required")
		return Grant{}, keepAudit(ErrNotAuthorized)
	}
	return grant, nil
}

func (s *Store) audit(
	ctx context.Context,
	q queryer,
	actor, role, action, targetKind, target, result, detail string,
) error {
	_, err := q.ExecContext(ctx, `
INSERT INTO admin_audit_log
	(occurred_at, actor, actor_role, action, target_kind, target, result, detail)
VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
		s.timestamp(), actor, role, action, targetKind, target, result, detail,
	)
	if err != nil {
		return fmt.Errorf("write admin audit: %w", err)
	}
	return nil
}

// Authorize verifies that actor holds an active grant. It is used by the CLI
// wrappers that delegate to the existing status/backup/service commands and
// then record their own audit result.
func (s *Store) Authorize(ctx context.Context, actor string, requireOwner bool) (Grant, error) {
	var grant Grant
	err := s.writeTx(ctx, func(conn *sql.Conn) error {
		var err error
		grant, err = s.authorize(ctx, conn, actor, "authorize", "admin", actor, requireOwner, false)
		return err
	})
	return grant, err
}

// RecordAction appends an audit row for a delegated command. The caller must
// have called Authorize first.
func (s *Store) RecordAction(
	ctx context.Context,
	actor, action, targetKind, target, result, detail string,
) error {
	actor = strings.ToLower(strings.TrimSpace(actor))
	return s.writeTx(ctx, func(conn *sql.Conn) error {
		role := ""
		if grant, ok, err := s.activeGrant(ctx, conn, actor); err != nil {
			return err
		} else if ok {
			role = grant.Role
		}
		return s.audit(ctx, conn, actor, role, action, targetKind, target, result, detail)
	})
}

// AuditLog returns the newest audit rows, newest first.
func (s *Store) AuditLog(ctx context.Context, actor string, limit int) ([]AuditEntry, error) {
	if limit <= 0 || limit > 500 {
		limit = 100
	}
	entries := make([]AuditEntry, 0, limit)
	err := s.writeTx(ctx, func(conn *sql.Conn) error {
		grant, err := s.authorize(ctx, conn, actor, "audit.list", "admin", "audit", false, false)
		if err != nil {
			return err
		}
		rows, err := conn.QueryContext(ctx, `
SELECT id, occurred_at, actor, actor_role, action, target_kind, target, result, detail
FROM admin_audit_log
ORDER BY occurred_at DESC, id DESC
LIMIT ?`, limit)
		if err != nil {
			return fmt.Errorf("read admin audit: %w", err)
		}
		defer rows.Close()
		for rows.Next() {
			var (
				entry      AuditEntry
				occurredAt string
			)
			if err := rows.Scan(
				&entry.ID, &occurredAt, &entry.Actor, &entry.ActorRole,
				&entry.Action, &entry.TargetKind, &entry.Target, &entry.Result, &entry.Detail,
			); err != nil {
				return fmt.Errorf("read admin audit row: %w", err)
			}
			parsed, err := parseTimestamp(occurredAt)
			if err != nil {
				return fmt.Errorf("parse audit time: %w", err)
			}
			entry.OccurredAt = parsed
			entries = append(entries, entry)
		}
		if err := rows.Err(); err != nil {
			return fmt.Errorf("read admin audit: %w", err)
		}
		return s.audit(ctx, conn, grant.Email, grant.Role, "audit.list", "admin", "audit", ResultOK,
			fmt.Sprintf("returned %d entries", len(entries)))
	})
	return entries, err
}

func parseTimestamp(value string) (time.Time, error) {
	value = strings.TrimSpace(value)
	for _, layout := range []string{
		timestampLayout,
		time.RFC3339Nano,
		time.RFC3339,
		"2006-01-02 15:04:05.999999999Z07:00",
	} {
		if parsed, err := time.Parse(layout, value); err == nil {
			return parsed.UTC(), nil
		}
	}
	return time.Time{}, fmt.Errorf("unrecognised timestamp %q", value)
}
