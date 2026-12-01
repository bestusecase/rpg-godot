package admin

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	// resetTokenTTL matches the public password-reset policy in the auth
	// service. An admin-forced link expires after one hour.
	resetTokenTTL = time.Hour
	tokenBytes    = 32
)

// AccountReport is the CLI-visible account inspection.
type AccountReport struct {
	Status            string     `json:"status"`
	ID                int64      `json:"id"`
	Email             string     `json:"email"`
	EmailVerified     bool       `json:"email_verified"`
	CreatedAt         time.Time  `json:"created_at"`
	EmailVerifiedAt   *time.Time `json:"email_verified_at,omitempty"`
	LivingCharacters  []string   `json:"living_characters"`
	SessionsActive    int        `json:"sessions_active"`
	SessionsTotal     int        `json:"sessions_total"`
	GameTokensUnused  int        `json:"game_tokens_unused"`
	ResetTokensUnused int        `json:"reset_tokens_unused"`
	ActiveLeases      int        `json:"active_leases"`
}

// RecoverOptions controls account recovery. Revoking sessions and unused game
// handoff tokens is the default policy; ForceReset additionally issues a
// single-use password-reset code written only to a 0600 operator file.
type RecoverOptions struct {
	RevokeSessions bool
	KeepSessions   bool
	ForceReset     bool
	VerifyEmail    bool
	ResetLinkFile  string
}

// RecoveryReport is the CLI-visible result of account recovery.
type RecoveryReport struct {
	Status              string     `json:"status"`
	Email               string     `json:"email"`
	AccountID           int64      `json:"account_id"`
	SessionsRevoked     int        `json:"sessions_revoked"`
	GameTokensRevoked   int        `json:"game_tokens_revoked"`
	EmailVerified       bool       `json:"email_verified"`
	ResetTokenIssued    bool       `json:"reset_token_issued"`
	ResetTokenExpiresAt *time.Time `json:"reset_token_expires_at,omitempty"`
	ResetLinkFile       string     `json:"reset_link_file,omitempty"`
	PersistentLockout   bool       `json:"persistent_lockout"`
	RateLimitNote       string     `json:"rate_limit_note,omitempty"`
}

// DeletionReport is the CLI-visible result of account deletion. It records the
// cascade counts so an operator can see exactly what was removed and what was
// retained as public history.
type DeletionReport struct {
	Status                  string `json:"status"`
	Email                   string `json:"email"`
	AccountID               int64  `json:"account_id"`
	LivingCharactersDeleted int    `json:"living_characters_deleted"`
	SessionsDeleted         int    `json:"sessions_deleted"`
	EmailTokensDeleted      int    `json:"email_tokens_deleted"`
	GameTokensDeleted       int    `json:"game_tokens_deleted"`
	CharacterAuditDeleted   int    `json:"character_audit_deleted"`
	ActiveLeasesDeleted     int    `json:"active_leases_deleted"`
	DeadRecordsRetained     int    `json:"dead_records_retained"`
	Policy                  string `json:"policy"`
}

// Account inspects one account without mutating it.
func (s *Store) Account(ctx context.Context, actor, email string) (AccountReport, error) {
	target, err := normalizeEmail(email)
	if err != nil {
		return AccountReport{}, err
	}
	report := AccountReport{LivingCharacters: []string{}}
	err = s.writeTx(ctx, func(conn *sql.Conn) error {
		grant, err := s.authorize(ctx, conn, actor, "account.show", "account", target, false, false)
		if err != nil {
			return err
		}
		var (
			createdAt  string
			verifiedAt sql.NullString
		)
		err = conn.QueryRowContext(ctx, `
SELECT id, email, email_verified_at, created_at
FROM accounts WHERE email = ?`, target,
		).Scan(&report.ID, &report.Email, &verifiedAt, &createdAt)
		if errors.Is(err, sql.ErrNoRows) {
			_ = s.audit(ctx, conn, grant.Email, grant.Role, "account.show", "account", target,
				ResultFailed, "account not found")
			return keepAudit(ErrAccountNotFound)
		}
		if err != nil {
			return fmt.Errorf("read account: %w", err)
		}
		if parsed, err := parseTimestamp(createdAt); err == nil {
			report.CreatedAt = parsed
		}
		if verifiedAt.Valid {
			report.EmailVerified = true
			if parsed, err := parseTimestamp(verifiedAt.String); err == nil {
				report.EmailVerifiedAt = &parsed
			}
		}
		rows, err := conn.QueryContext(ctx,
			`SELECT name FROM living_characters WHERE account_id = ? ORDER BY id ASC`, report.ID)
		if err != nil {
			return fmt.Errorf("read account characters: %w", err)
		}
		for rows.Next() {
			var name string
			if err := rows.Scan(&name); err != nil {
				rows.Close()
				return fmt.Errorf("read account character: %w", err)
			}
			report.LivingCharacters = append(report.LivingCharacters, name)
		}
		if err := rows.Close(); err != nil {
			return fmt.Errorf("read account characters: %w", err)
		}
		if err := rows.Err(); err != nil {
			return fmt.Errorf("read account characters: %w", err)
		}

		if err := conn.QueryRowContext(ctx, `
SELECT COUNT(*), COALESCE(SUM(CASE WHEN revoked_at IS NULL AND expires_at > ? THEN 1 ELSE 0 END), 0)
FROM sessions WHERE account_id = ?`, s.timestamp(), report.ID,
		).Scan(&report.SessionsTotal, &report.SessionsActive); err != nil {
			return fmt.Errorf("count account sessions: %w", err)
		}
		if err := conn.QueryRowContext(ctx, `
SELECT COUNT(*) FROM game_handoff_tokens
WHERE account_id = ? AND used_at IS NULL AND revoked_at IS NULL`, report.ID,
		).Scan(&report.GameTokensUnused); err != nil {
			return fmt.Errorf("count account game tokens: %w", err)
		}
		if err := conn.QueryRowContext(ctx, `
SELECT COUNT(*) FROM email_tokens
WHERE account_id = ? AND kind = 'reset_password' AND used_at IS NULL AND expires_at > ?`,
			report.ID, s.timestamp(),
		).Scan(&report.ResetTokensUnused); err != nil {
			return fmt.Errorf("count account reset tokens: %w", err)
		}
		if err := conn.QueryRowContext(ctx,
			`SELECT COUNT(*) FROM active_game_characters WHERE account_id = ?`, report.ID,
		).Scan(&report.ActiveLeases); err != nil {
			return fmt.Errorf("count account leases: %w", err)
		}
		report.Status = "ok"
		return s.audit(ctx, conn, grant.Email, grant.Role, "account.show", "account", target, ResultOK,
			fmt.Sprintf("characters=%d sessions=%d leases=%d", len(report.LivingCharacters),
				report.SessionsActive, report.ActiveLeases))
	})
	return report, err
}

// RecoverAccount revokes durable credentials and can force a fresh password
// reset. Lockout state in this service is held in per-process rate limiters, so
// there is no persistent lockout row to clear; recovery reports that fact
// explicitly and operators restart auth when they need to clear the windows.
func (s *Store) RecoverAccount(
	ctx context.Context,
	actor, email string,
	options RecoverOptions,
) (RecoveryReport, error) {
	target, err := normalizeEmail(email)
	if err != nil {
		return RecoveryReport{}, err
	}
	revokeSessions := options.RevokeSessions && !options.KeepSessions
	if !revokeSessions && !options.ForceReset && !options.VerifyEmail {
		return RecoveryReport{}, errors.New(
			"recovery needs at least one action: --revoke-sessions, --force-reset, or --verify-email",
		)
	}

	var (
		rawToken      string
		tempTokenPath string
	)
	if options.ForceReset {
		if strings.TrimSpace(options.ResetLinkFile) == "" {
			return RecoveryReport{}, errors.New("--force-reset requires --reset-link-file <path>")
		}
		linkPath, err := filepath.Abs(strings.TrimSpace(options.ResetLinkFile))
		if err != nil {
			return RecoveryReport{}, fmt.Errorf("resolve reset link file: %w", err)
		}
		if _, err := os.Stat(linkPath); err == nil {
			return RecoveryReport{}, fmt.Errorf("reset link file already exists: %s", linkPath)
		} else if !errors.Is(err, os.ErrNotExist) {
			return RecoveryReport{}, fmt.Errorf("inspect reset link file: %w", err)
		}
		if info, err := os.Stat(filepath.Dir(linkPath)); err != nil || !info.IsDir() {
			return RecoveryReport{}, fmt.Errorf("reset link directory does not exist: %s", filepath.Dir(linkPath))
		}
		rawToken, err = newToken()
		if err != nil {
			return RecoveryReport{}, err
		}
		temp, err := os.CreateTemp(filepath.Dir(linkPath), ".reset-link-*")
		if err != nil {
			return RecoveryReport{}, fmt.Errorf("create reset link file: %w", err)
		}
		tempTokenPath = temp.Name()
		cleanup := func() {
			_ = temp.Close()
			_ = os.Remove(tempTokenPath)
		}
		if err := temp.Chmod(0o600); err != nil {
			cleanup()
			return RecoveryReport{}, fmt.Errorf("protect reset link file: %w", err)
		}
		if _, err := temp.WriteString(rawToken + "\n"); err != nil {
			cleanup()
			return RecoveryReport{}, fmt.Errorf("write reset link file: %w", err)
		}
		if err := temp.Sync(); err != nil {
			cleanup()
			return RecoveryReport{}, fmt.Errorf("sync reset link file: %w", err)
		}
		if err := temp.Close(); err != nil {
			_ = os.Remove(tempTokenPath)
			return RecoveryReport{}, fmt.Errorf("close reset link file: %w", err)
		}
		// The temporary file is kept private until the database commit succeeds.
		options.ResetLinkFile = linkPath
	}

	report := RecoveryReport{
		Status:            "recovered",
		Email:             target,
		PersistentLockout: false,
		RateLimitNote:     "rate-limit windows are per-process and clear on an auth restart; they are not stored in SQLite",
	}
	committed := false
	defer func() {
		if !committed && tempTokenPath != "" {
			_ = os.Remove(tempTokenPath)
		}
	}()

	err = s.writeTx(ctx, func(conn *sql.Conn) error {
		grant, err := s.authorize(ctx, conn, actor, "account.recover", "account", target, false, false)
		if err != nil {
			return err
		}
		var verifiedAt sql.NullString
		err = conn.QueryRowContext(ctx,
			`SELECT id, email, email_verified_at FROM accounts WHERE email = ?`, target,
		).Scan(&report.AccountID, &report.Email, &verifiedAt)
		if errors.Is(err, sql.ErrNoRows) {
			_ = s.audit(ctx, conn, grant.Email, grant.Role, "account.recover", "account", target,
				ResultFailed, "account not found")
			return keepAudit(ErrAccountNotFound)
		}
		if err != nil {
			return fmt.Errorf("read account: %w", err)
		}
		report.EmailVerified = verifiedAt.Valid

		now := s.timestamp()
		if revokeSessions {
			result, err := conn.ExecContext(ctx, `
UPDATE sessions SET revoked_at = COALESCE(revoked_at, ?)
WHERE account_id = ? AND revoked_at IS NULL`, now, report.AccountID)
			if err != nil {
				return fmt.Errorf("revoke account sessions: %w", err)
			}
			affected, _ := result.RowsAffected()
			report.SessionsRevoked = int(affected)

			result, err = conn.ExecContext(ctx, `
UPDATE game_handoff_tokens SET revoked_at = ?
WHERE account_id = ? AND used_at IS NULL AND revoked_at IS NULL`, now, report.AccountID)
			if err != nil {
				return fmt.Errorf("revoke account game tokens: %w", err)
			}
			affected, _ = result.RowsAffected()
			report.GameTokensRevoked = int(affected)
		}

		if options.VerifyEmail {
			if _, err := conn.ExecContext(ctx, `
UPDATE accounts
SET email_verified_at = COALESCE(email_verified_at, ?), updated_at = ?
WHERE id = ?`, now, now, report.AccountID); err != nil {
				return fmt.Errorf("verify account email: %w", err)
			}
			report.EmailVerified = true
		}

		if options.ForceReset {
			expiresAt := s.now().Add(resetTokenTTL)
			if _, err := conn.ExecContext(ctx, `
UPDATE email_tokens SET used_at = ?
WHERE account_id = ? AND kind = 'reset_password' AND used_at IS NULL`, now, report.AccountID); err != nil {
				return fmt.Errorf("invalidate older reset tokens: %w", err)
			}
			if _, err := conn.ExecContext(ctx, `
INSERT INTO email_tokens (account_id, kind, token_hash, created_at, expires_at)
VALUES (?, 'reset_password', ?, ?, ?)`,
				report.AccountID, hashToken(rawToken), now, expiresAt.Format(timestampLayout),
			); err != nil {
				return fmt.Errorf("issue reset token: %w", err)
			}
			report.ResetTokenIssued = true
			report.ResetTokenExpiresAt = &expiresAt
			report.ResetLinkFile = options.ResetLinkFile
		}

		detail := fmt.Sprintf("sessions_revoked=%d game_tokens_revoked=%d verified=%t reset_issued=%t",
			report.SessionsRevoked, report.GameTokensRevoked, report.EmailVerified, report.ResetTokenIssued)
		if err := s.audit(ctx, conn, grant.Email, grant.Role, "account.recover", "account", target,
			ResultOK, detail); err != nil {
			return err
		}
		return nil
	})
	if err != nil {
		return RecoveryReport{}, err
	}

	if tempTokenPath != "" {
		if err := os.Rename(tempTokenPath, options.ResetLinkFile); err != nil {
			_ = os.Remove(tempTokenPath)
			return RecoveryReport{}, fmt.Errorf(
				"reset token was issued but the link file could not be written: %w", err,
			)
		}
	}
	committed = true
	return report, nil
}

// DeleteAccount removes an account and every private row that depends on it.
//
// Cascade policy:
//   - living characters, selections, active leases, sessions, game handoff
//     tokens, email tokens, and per-account character audit rows are deleted;
//   - public dead-archive rows are retained as history because they contain
//     only a display name and death time, never an email, account id, or other
//     personally identifying field;
//   - the admin audit row is retained, because it has no foreign key to the
//     deleted account.
//
// The deletion and its audit record commit together.
func (s *Store) DeleteAccount(
	ctx context.Context,
	actor, email string,
	confirmed bool,
) (DeletionReport, error) {
	target, err := normalizeEmail(email)
	if err != nil {
		return DeletionReport{}, err
	}
	report := DeletionReport{
		Status: "deleted",
		Email:  target,
		Policy: "delete living characters, selections, leases, sessions, tokens, and private audit rows; retain public dead-archive name/death-time records; retain the admin audit row",
	}
	err = s.writeTx(ctx, func(conn *sql.Conn) error {
		grant, err := s.authorize(ctx, conn, actor, "account.delete", "account", target, true, false)
		if err != nil {
			return err
		}
		var verifiedAt sql.NullString
		err = conn.QueryRowContext(ctx,
			`SELECT id, email, email_verified_at FROM accounts WHERE email = ?`, target,
		).Scan(&report.AccountID, &report.Email, &verifiedAt)
		if errors.Is(err, sql.ErrNoRows) {
			_ = s.audit(ctx, conn, grant.Email, grant.Role, "account.delete", "account", target,
				ResultFailed, "account not found")
			return keepAudit(ErrAccountNotFound)
		}
		if err != nil {
			return fmt.Errorf("read account: %w", err)
		}
		if !confirmed {
			_ = s.audit(ctx, conn, grant.Email, grant.Role, "account.delete", "account", target,
				ResultFailed, "confirmation missing")
			return keepAudit(ErrConfirmRequired)
		}

		if err := conn.QueryRowContext(ctx,
			`SELECT COUNT(*) FROM living_characters WHERE account_id = ?`, report.AccountID,
		).Scan(&report.LivingCharactersDeleted); err != nil {
			return fmt.Errorf("count account characters: %w", err)
		}
		if err := conn.QueryRowContext(ctx,
			`SELECT COUNT(*) FROM sessions WHERE account_id = ?`, report.AccountID,
		).Scan(&report.SessionsDeleted); err != nil {
			return fmt.Errorf("count account sessions: %w", err)
		}
		if err := conn.QueryRowContext(ctx,
			`SELECT COUNT(*) FROM email_tokens WHERE account_id = ?`, report.AccountID,
		).Scan(&report.EmailTokensDeleted); err != nil {
			return fmt.Errorf("count account email tokens: %w", err)
		}
		if err := conn.QueryRowContext(ctx,
			`SELECT COUNT(*) FROM game_handoff_tokens WHERE account_id = ?`, report.AccountID,
		).Scan(&report.GameTokensDeleted); err != nil {
			return fmt.Errorf("count account game tokens: %w", err)
		}
		if err := conn.QueryRowContext(ctx,
			`SELECT COUNT(*) FROM character_audit_log WHERE account_id = ?`, report.AccountID,
		).Scan(&report.CharacterAuditDeleted); err != nil {
			return fmt.Errorf("count account character audit: %w", err)
		}
		if err := conn.QueryRowContext(ctx,
			`SELECT COUNT(*) FROM active_game_characters WHERE account_id = ?`, report.AccountID,
		).Scan(&report.ActiveLeasesDeleted); err != nil {
			return fmt.Errorf("count account leases: %w", err)
		}
		var deadBefore int
		if err := conn.QueryRowContext(ctx,
			`SELECT COUNT(*) FROM dead_characters`,
		).Scan(&deadBefore); err != nil {
			return fmt.Errorf("count dead archive: %w", err)
		}

		if _, err := conn.ExecContext(ctx, `DELETE FROM accounts WHERE id = ?`, report.AccountID); err != nil {
			return fmt.Errorf("delete account: %w", err)
		}

		// Prove the foreign-key cascade rather than trusting the schema.
		checks := []struct {
			name  string
			query string
			want  int
		}{
			{"living characters", `SELECT COUNT(*) FROM living_characters WHERE account_id = ?`, 0},
			{"sessions", `SELECT COUNT(*) FROM sessions WHERE account_id = ?`, 0},
			{"email tokens", `SELECT COUNT(*) FROM email_tokens WHERE account_id = ?`, 0},
			{"game tokens", `SELECT COUNT(*) FROM game_handoff_tokens WHERE account_id = ?`, 0},
			{"character audit", `SELECT COUNT(*) FROM character_audit_log WHERE account_id = ?`, 0},
			{"active leases", `SELECT COUNT(*) FROM active_game_characters WHERE account_id = ?`, 0},
		}
		for _, check := range checks {
			var count int
			if err := conn.QueryRowContext(ctx, check.query, report.AccountID).Scan(&count); err != nil {
				return fmt.Errorf("verify %s cascade: %w", check.name, err)
			}
			if count != check.want {
				return fmt.Errorf("verify %s cascade: %d rows remain, want %d", check.name, count, check.want)
			}
		}
		var deadAfter int
		if err := conn.QueryRowContext(ctx,
			`SELECT COUNT(*) FROM dead_characters`,
		).Scan(&deadAfter); err != nil {
			return fmt.Errorf("count dead archive after delete: %w", err)
		}
		if deadAfter != deadBefore {
			return fmt.Errorf(
				"dead archive unexpectedly changed during account deletion: %d -> %d",
				deadBefore, deadAfter,
			)
		}
		report.DeadRecordsRetained = deadAfter

		detail := fmt.Sprintf(
			"characters=%d sessions=%d email_tokens=%d game_tokens=%d character_audit=%d leases=%d dead_retained=%d",
			report.LivingCharactersDeleted, report.SessionsDeleted, report.EmailTokensDeleted,
			report.GameTokensDeleted, report.CharacterAuditDeleted, report.ActiveLeasesDeleted,
			report.DeadRecordsRetained,
		)
		return s.audit(ctx, conn, grant.Email, grant.Role, "account.delete", "account", target,
			ResultOK, detail)
	})
	return report, err
}

func newToken() (string, error) {
	raw := make([]byte, tokenBytes)
	if _, err := rand.Read(raw); err != nil {
		return "", fmt.Errorf("generate reset token: %w", err)
	}
	return hex.EncodeToString(raw), nil
}

func hashToken(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:])
}
