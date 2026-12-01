package admin

import (
	"context"
	"database/sql"
	"fmt"
	"strings"
)

// GrantResult is the CLI-visible result of an allowlist grant.
type GrantResult struct {
	Status    string `json:"status"`
	Bootstrap bool   `json:"bootstrap"`
	Grant     Grant  `json:"grant"`
}

// Grant adds an explicit administrator allowlist entry. The first grant on an
// empty table is the local bootstrap: it requires no existing administrator but
// is always recorded as an owner grant with the supplied actor. Every later
// grant requires an active owner. Registration never calls this path.
func (s *Store) Grant(ctx context.Context, actor, email, role, note string) (GrantResult, error) {
	target, err := normalizeEmail(email)
	if err != nil {
		return GrantResult{}, err
	}
	requestedRole, err := normalizeRole(role)
	if err != nil {
		return GrantResult{}, err
	}
	note = strings.TrimSpace(note)
	if len(note) > 500 {
		return GrantResult{}, fmt.Errorf("note must be at most 500 characters")
	}

	var result GrantResult
	err = s.writeTx(ctx, func(conn *sql.Conn) error {
		grant, err := s.authorize(ctx, conn, actor, "admin.grant", "admin", target, true, true)
		if err != nil {
			return err
		}
		if _, exists, err := s.activeGrant(ctx, conn, target); err != nil {
			return err
		} else if exists {
			_ = s.audit(ctx, conn, grant.Email, grant.Role, "admin.grant", "admin", target,
				ResultFailed, "already granted")
			return keepAudit(ErrAlreadyGranted)
		}

		effectiveRole := requestedRole
		if grant.Bootstrap {
			// The bootstrap grant must create an owner, otherwise no one could
			// ever manage grants again.
			effectiveRole = RoleOwner
		}

		now := s.timestamp()
		if _, err := conn.ExecContext(ctx, `
INSERT INTO admin_users (email, role, note, granted_by, granted_at)
VALUES (?, ?, ?, ?, ?)`,
			target, effectiveRole, note, grant.Email, now,
		); err != nil {
			return fmt.Errorf("insert administrator grant: %w", err)
		}

		created, ok, err := s.activeGrant(ctx, conn, target)
		if err != nil {
			return err
		}
		if !ok {
			return fmt.Errorf("read back administrator grant")
		}
		created.Bootstrap = grant.Bootstrap
		result = GrantResult{Status: "granted", Bootstrap: grant.Bootstrap, Grant: created}

		detail := "role=" + effectiveRole
		if grant.Bootstrap {
			detail += " bootstrap=true"
		}
		if note != "" {
			detail += " note=" + note
		}
		return s.audit(ctx, conn, grant.Email, grant.Role, "admin.grant", "admin", target, ResultOK, detail)
	})
	return result, err
}

// Revoke removes an active grant while retaining its history. The final owner
// cannot be revoked, which prevents an accidental permanent lockout.
func (s *Store) Revoke(ctx context.Context, actor, email string) (GrantResult, error) {
	target, err := normalizeEmail(email)
	if err != nil {
		return GrantResult{}, err
	}
	var result GrantResult
	err = s.writeTx(ctx, func(conn *sql.Conn) error {
		grant, err := s.authorize(ctx, conn, actor, "admin.revoke", "admin", target, true, false)
		if err != nil {
			return err
		}
		existing, ok, err := s.activeGrant(ctx, conn, target)
		if err != nil {
			return err
		}
		if !ok {
			_ = s.audit(ctx, conn, grant.Email, grant.Role, "admin.revoke", "admin", target,
				ResultFailed, "no active grant")
			return keepAudit(ErrGrantNotFound)
		}
		if existing.Role == RoleOwner {
			owners, err := s.activeOwnerCount(ctx, conn)
			if err != nil {
				return err
			}
			if owners <= 1 {
				_ = s.audit(ctx, conn, grant.Email, grant.Role, "admin.revoke", "admin", target,
					ResultFailed, "last owner")
				return keepAudit(ErrLastOwner)
			}
		}

		now := s.timestamp()
		if _, err := conn.ExecContext(ctx, `
UPDATE admin_users SET revoked_at = ?, revoked_by = ? WHERE id = ?`,
			now, grant.Email, existing.ID,
		); err != nil {
			return fmt.Errorf("revoke administrator grant: %w", err)
		}
		existing.RevokedBy = &grant.Email
		if parsed, parseErr := parseTimestamp(now); parseErr == nil {
			existing.RevokedAt = &parsed
		}
		result = GrantResult{Status: "revoked", Grant: existing}
		return s.audit(ctx, conn, grant.Email, grant.Role, "admin.revoke", "admin", target,
			ResultOK, "role="+existing.Role)
	})
	return result, err
}

// Grants lists administrator allowlist entries. Revoked rows are excluded
// unless includeRevoked is set, so the active allowlist is the default view.
func (s *Store) Grants(ctx context.Context, actor string, includeRevoked bool) ([]Grant, error) {
	grants := make([]Grant, 0)
	query := `
SELECT id, email, role, note, granted_by, granted_at, revoked_by, revoked_at
FROM admin_users`
	if !includeRevoked {
		query += ` WHERE revoked_at IS NULL`
	}
	query += ` ORDER BY email ASC, id DESC`

	err := s.writeTx(ctx, func(conn *sql.Conn) error {
		grant, err := s.authorize(ctx, conn, actor, "admin.list", "admin", "grants", false, false)
		if err != nil {
			return err
		}
		rows, err := conn.QueryContext(ctx, query)
		if err != nil {
			return fmt.Errorf("list administrator grants: %w", err)
		}
		defer rows.Close()
		for rows.Next() {
			var (
				entry     Grant
				grantedAt string
				revokedBy sql.NullString
				revokedAt sql.NullString
			)
			if err := rows.Scan(
				&entry.ID, &entry.Email, &entry.Role, &entry.Note, &entry.GrantedBy, &grantedAt,
				&revokedBy, &revokedAt,
			); err != nil {
				return fmt.Errorf("read administrator grant: %w", err)
			}
			parsed, err := parseTimestamp(grantedAt)
			if err != nil {
				return fmt.Errorf("parse grant time: %w", err)
			}
			entry.GrantedAt = parsed
			if revokedBy.Valid {
				entry.RevokedBy = &revokedBy.String
			}
			if revokedAt.Valid {
				value, err := parseTimestamp(revokedAt.String)
				if err != nil {
					return fmt.Errorf("parse revoke time: %w", err)
				}
				entry.RevokedAt = &value
			}
			grants = append(grants, entry)
		}
		if err := rows.Err(); err != nil {
			return fmt.Errorf("list administrator grants: %w", err)
		}
		return s.audit(ctx, conn, grant.Email, grant.Role, "admin.list", "admin", "grants", ResultOK,
			fmt.Sprintf("returned %d grants", len(grants)))
	})
	return grants, err
}
