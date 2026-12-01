package admin

import (
	"context"
	"errors"
	"os"
	"strings"
	"testing"
	"time"
)

func TestFirstRegistrantIsNeverPrivileged(t *testing.T) {
	store, _ := newTestStore(t)
	ctx := context.Background()
	insertAccount(t, store, "first@example.com", true)

	if count := countRows(t, store, `SELECT COUNT(*) FROM admin_users`); count != 0 {
		t.Fatalf("admin_users rows after registration = %d, want 0", count)
	}
	if _, err := store.Grants(ctx, "first@example.com", false); !errors.Is(err, ErrNotAuthorized) {
		t.Fatalf("first registrant Grants error = %v, want ErrNotAuthorized", err)
	}

	created, err := store.Grant(ctx, "root@ops.example", "root@ops.example", RoleOwner, "local bootstrap")
	if err != nil {
		t.Fatalf("bootstrap grant: %v", err)
	}
	if !created.Bootstrap || created.Grant.Role != RoleOwner {
		t.Fatalf("bootstrap grant = %+v, want owner bootstrap", created)
	}
	if _, err := store.Grant(ctx, "first@example.com", "other@example.com", RoleOperator, ""); !errors.Is(err, ErrNotAuthorized) {
		t.Fatalf("first registrant grant error = %v, want ErrNotAuthorized", err)
	}

	if _, err := store.Grant(ctx, "root@ops.example", "ops@example.com", RoleOperator, "day shift"); err != nil {
		t.Fatalf("grant operator: %v", err)
	}
	grants, err := store.Grants(ctx, "root@ops.example", false)
	if err != nil {
		t.Fatalf("Grants: %v", err)
	}
	if len(grants) != 2 {
		t.Fatalf("grants = %+v, want 2", grants)
	}
	for _, grant := range grants {
		if grant.Email == "first@example.com" {
			t.Fatal("first registrant was promoted automatically")
		}
	}
	if count := countRows(t, store, `SELECT COUNT(*) FROM admin_audit_log`); count < 3 {
		t.Fatalf("audit rows = %d, want at least 3", count)
	}
}

func TestGrantRevokeAndLastOwnerGuard(t *testing.T) {
	store, _ := newTestStore(t)
	ctx := context.Background()
	bootstrap(t, store, "owner@example.com")
	if _, err := store.Grant(ctx, "owner@example.com", "ops@example.com", RoleOperator, ""); err != nil {
		t.Fatalf("grant operator: %v", err)
	}
	if _, err := store.Revoke(ctx, "ops@example.com", "owner@example.com"); !errors.Is(err, ErrNotAuthorized) {
		t.Fatalf("operator revoke error = %v, want ErrNotAuthorized", err)
	}
	if _, err := store.Revoke(ctx, "owner@example.com", "owner@example.com"); !errors.Is(err, ErrLastOwner) {
		t.Fatalf("last owner revoke error = %v, want ErrLastOwner", err)
	}
	report, err := store.Revoke(ctx, "owner@example.com", "ops@example.com")
	if err != nil {
		t.Fatalf("revoke operator: %v", err)
	}
	if report.Grant.RevokedAt == nil {
		t.Fatal("revoked grant has no revoked_at")
	}
	grants, err := store.Grants(ctx, "owner@example.com", true)
	if err != nil {
		t.Fatalf("Grants: %v", err)
	}
	if len(grants) != 2 {
		t.Fatalf("grants including revoked = %d, want 2", len(grants))
	}
}

func TestRecoverAccount(t *testing.T) {
	store, _ := newTestStore(t)
	ctx := context.Background()
	bootstrap(t, store, "owner@example.com")
	accountID := insertAccount(t, store, "player@example.com", true)
	sessionID := insertSession(t, store, accountID, strings.Repeat("a", 64))
	insertGameToken(t, store, accountID, sessionID, strings.Repeat("c", 64))
	insertResetToken(t, store, accountID, strings.Repeat("d", 64))

	linkPath := store.Path() + ".reset"
	report, err := store.RecoverAccount(ctx, "owner@example.com", "player@example.com", RecoverOptions{
		RevokeSessions: true,
		ForceReset:     true,
		ResetLinkFile:  linkPath,
	})
	if err != nil {
		t.Fatalf("RecoverAccount: %v", err)
	}
	if report.SessionsRevoked != 1 || report.GameTokensRevoked != 1 {
		t.Fatalf("recovery report = %+v", report)
	}
	if !report.ResetTokenIssued || report.ResetTokenExpiresAt == nil {
		t.Fatalf("reset token not reported: %+v", report)
	}
	if countRows(t, store, `SELECT COUNT(*) FROM sessions WHERE account_id = ? AND revoked_at IS NULL`, accountID) != 0 {
		t.Fatal("session was not revoked")
	}
	if countRows(t, store, `SELECT COUNT(*) FROM game_handoff_tokens WHERE account_id = ? AND revoked_at IS NULL`, accountID) != 0 {
		t.Fatal("game token was not revoked")
	}
	if countRows(t, store, `SELECT COUNT(*) FROM email_tokens WHERE account_id = ? AND kind = 'reset_password' AND used_at IS NULL`, accountID) != 1 {
		t.Fatal("exactly one fresh reset token should be unused")
	}

	info, err := os.Stat(linkPath)
	if err != nil {
		t.Fatalf("stat reset link: %v", err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("reset link mode = %o, want 0600", info.Mode().Perm())
	}
	raw, err := os.ReadFile(linkPath)
	if err != nil {
		t.Fatalf("read reset link: %v", err)
	}
	rawToken := strings.TrimSpace(string(raw))
	if len(rawToken) != 64 {
		t.Fatalf("reset token length = %d, want 64", len(rawToken))
	}
	if countRows(t, store, `SELECT COUNT(*) FROM email_tokens WHERE token_hash = ?`, hashToken(rawToken)) != 1 {
		t.Fatal("reset link token hash was not stored")
	}
	var detail string
	if err := store.db.QueryRow(`
SELECT detail FROM admin_audit_log WHERE action = 'account.recover' ORDER BY id DESC LIMIT 1`,
	).Scan(&detail); err != nil {
		t.Fatalf("read recovery audit: %v", err)
	}
	if strings.Contains(detail, rawToken) {
		t.Fatal("raw reset token leaked into the audit row")
	}
}

func TestDeleteAccountCascadePolicy(t *testing.T) {
	store, _ := newTestStore(t)
	ctx := context.Background()
	bootstrap(t, store, "owner@example.com")

	target := insertAccount(t, store, "delete@example.com", true)
	other := insertAccount(t, store, "keep@example.com", true)
	charA := insertCharacter(t, store, target, "Ayla")
	charB := insertCharacter(t, store, target, "Bram")
	insertCharacter(t, store, other, "Cora")
	session := insertSession(t, store, target, strings.Repeat("e", 64))
	insertGameToken(t, store, target, session, strings.Repeat("f", 64))
	insertResetToken(t, store, target, strings.Repeat("g", 64))
	insertLease(t, store, target, charA, session, strings.Repeat("h", 64))
	insertCharacterAudit(t, store, target, charB, "Bram")
	insertDeadCharacter(t, store, "OldAyla", &charA, testNow.Add(-time.Hour))
	insertDeadCharacter(t, store, "Ancient", nil, testNow.Add(-2*time.Hour))

	if _, err := store.DeleteAccount(ctx, "owner@example.com", "delete@example.com", false); !errors.Is(err, ErrConfirmRequired) {
		t.Fatalf("unconfirmed delete error = %v, want ErrConfirmRequired", err)
	}
	if countRows(t, store, `SELECT COUNT(*) FROM accounts WHERE id = ?`, target) != 1 {
		t.Fatal("unconfirmed delete removed the account")
	}

	report, err := store.DeleteAccount(ctx, "owner@example.com", "delete@example.com", true)
	if err != nil {
		t.Fatalf("DeleteAccount: %v", err)
	}
	if report.LivingCharactersDeleted != 2 || report.SessionsDeleted != 1 || report.GameTokensDeleted != 1 {
		t.Fatalf("deletion report = %+v", report)
	}
	if report.DeadRecordsRetained != 2 {
		t.Fatalf("dead records retained = %d, want 2", report.DeadRecordsRetained)
	}
	if countRows(t, store, `SELECT COUNT(*) FROM accounts WHERE id = ?`, target) != 0 {
		t.Fatal("account still exists")
	}
	if countRows(t, store, `SELECT COUNT(*) FROM living_characters WHERE account_id = ?`, target) != 0 {
		t.Fatal("living characters were not deleted")
	}
	if countRows(t, store, `SELECT COUNT(*) FROM sessions WHERE account_id = ?`, target) != 0 {
		t.Fatal("sessions were not deleted")
	}
	if countRows(t, store, `SELECT COUNT(*) FROM active_game_characters WHERE account_id = ?`, target) != 0 {
		t.Fatal("leases were not deleted")
	}
	if countRows(t, store, `SELECT COUNT(*) FROM dead_characters`) != 2 {
		t.Fatal("public dead archive was not retained")
	}
	if countRows(t, store, `SELECT COUNT(*) FROM living_characters WHERE account_id = ?`, other) != 1 {
		t.Fatal("another account's character was deleted")
	}
	if countRows(t, store, `SELECT COUNT(*) FROM admin_audit_log WHERE action = 'account.delete' AND result = 'ok'`) != 1 {
		t.Fatal("successful deletion audit row missing")
	}
	if countRows(t, store, `SELECT COUNT(*) FROM admin_audit_log WHERE action = 'account.delete' AND result = 'failed'`) != 1 {
		t.Fatal("failed deletion audit row missing")
	}
}

func TestTownResetRefusesOccupiedAndClearsEmpty(t *testing.T) {
	store, _ := newTestStore(t)
	ctx := context.Background()
	bootstrap(t, store, "owner@example.com")
	_, err := store.db.Exec(`INSERT INTO world_state (key, value, updated_at) VALUES ('town_timeline', '{"version":1}', ?)`,
		testNow.Format(timestampLayout))
	if err != nil {
		t.Fatalf("seed town state: %v", err)
	}

	if _, err := store.ResetTown(ctx, "owner@example.com", false, true, 2); !errors.Is(err, ErrTownOccupied) {
		t.Fatalf("occupied reset error = %v, want ErrTownOccupied", err)
	}
	if _, err := store.ResetTown(ctx, "owner@example.com", false, false, 0); !errors.Is(err, ErrTownOccupied) {
		t.Fatalf("unknown-count reset error = %v, want ErrTownOccupied", err)
	}
	if countRows(t, store, `SELECT COUNT(*) FROM world_state WHERE key = 'town_timeline'`) != 1 {
		t.Fatal("refused reset changed the town state")
	}

	report, err := store.ResetTown(ctx, "owner@example.com", true, true, 2)
	if err != nil {
		t.Fatalf("forced reset: %v", err)
	}
	if !report.Cleared || !report.Forced {
		t.Fatalf("reset report = %+v", report)
	}
	if countRows(t, store, `SELECT COUNT(*) FROM world_state WHERE key = 'town_timeline'`) != 0 {
		t.Fatal("town state was not cleared")
	}
	if countRows(t, store, `SELECT COUNT(*) FROM admin_audit_log WHERE action = 'town.reset' AND result = 'ok'`) != 1 {
		t.Fatal("town reset audit row missing")
	}
}

func TestArchiveInspectionAndAudit(t *testing.T) {
	store, _ := newTestStore(t)
	ctx := context.Background()
	bootstrap(t, store, "owner@example.com")
	first := insertDeadCharacter(t, store, "Ayla", nil, testNow.Add(-2*time.Hour))
	second := insertDeadCharacter(t, store, "Bram", nil, testNow.Add(-time.Hour))

	rows, err := store.Archive(ctx, "owner@example.com", 1)
	if err != nil {
		t.Fatalf("Archive: %v", err)
	}
	if len(rows) != 1 || rows[0].ID != second {
		t.Fatalf("archive list = %+v, want newest %d", rows, second)
	}
	byName, err := store.ArchiveShow(ctx, "owner@example.com", "ayla")
	if err != nil {
		t.Fatalf("ArchiveShow name: %v", err)
	}
	if byName.ID != first {
		t.Fatalf("show by name = %d, want %d", byName.ID, first)
	}
	byID, err := store.ArchiveShow(ctx, "owner@example.com", "2")
	if err != nil {
		t.Fatalf("ArchiveShow id: %v", err)
	}
	if byID.Name != "Bram" {
		t.Fatalf("show by id = %+v", byID)
	}
	entries, err := store.AuditLog(ctx, "owner@example.com", 50)
	if err != nil {
		t.Fatalf("AuditLog: %v", err)
	}
	actions := map[string]bool{}
	for _, entry := range entries {
		actions[entry.Action] = true
	}
	for _, want := range []string{"admin.grant", "archive.list", "archive.show"} {
		if !actions[want] {
			t.Fatalf("audit actions = %v, missing %s", actions, want)
		}
	}
	if countRows(t, store, `SELECT COUNT(*) FROM admin_audit_log WHERE action = 'audit.list'`) != 1 {
		t.Fatal("audit.list row was not written")
	}
}

func TestSchemaOutdatedIsExplicit(t *testing.T) {
	path := t.TempDir() + "/plain.db"
	if err := os.WriteFile(path, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	store, err := Open(context.Background(), path)
	if store != nil {
		_ = store.Close()
	}
	if !errors.Is(err, ErrSchemaOutdated) {
		t.Fatalf("Open error = %v, want ErrSchemaOutdated", err)
	}
}

func TestOperatorCannotDeleteAccount(t *testing.T) {
	store, _ := newTestStore(t)
	ctx := context.Background()
	bootstrap(t, store, "owner@example.com")
	if _, err := store.Grant(ctx, "owner@example.com", "ops@example.com", RoleOperator, ""); err != nil {
		t.Fatalf("grant operator: %v", err)
	}
	insertAccount(t, store, "player@example.com", true)
	if _, err := store.DeleteAccount(ctx, "ops@example.com", "player@example.com", true); !errors.Is(err, ErrNotAuthorized) {
		t.Fatalf("operator delete error = %v, want ErrNotAuthorized", err)
	}
}
