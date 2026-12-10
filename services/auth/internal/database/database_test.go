package database_test

import (
	"context"
	"fmt"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
)

func newMigratedDB(t *testing.T) *database.DB {
	t.Helper()

	db := openDB(t, filepath.Join(t.TempDir(), "auth.db"))
	if _, err := db.Migrate(context.Background()); err != nil {
		t.Fatalf("Migrate() error = %v", err)
	}
	return db
}

func openDB(t *testing.T, path string) *database.DB {
	t.Helper()

	db, err := database.Open(context.Background(), path)
	if err != nil {
		t.Fatalf("Open(%q) error = %v", path, err)
	}
	t.Cleanup(func() {
		_ = db.Close()
	})
	return db
}

func insertAccount(t *testing.T, db *database.DB, email string) int64 {
	t.Helper()

	result, err := db.ExecContext(context.Background(),
		`INSERT INTO accounts (email, password_hash) VALUES (?, ?)`,
		email, "hash-value",
	)
	if err != nil {
		t.Fatalf("insert account %q: %v", email, err)
	}
	id, err := result.LastInsertId()
	if err != nil {
		t.Fatalf("account id: %v", err)
	}
	return id
}

func insertCharacter(t *testing.T, db *database.DB, accountID int64, name string) {
	t.Helper()

	_, err := db.ExecContext(context.Background(),
		`INSERT INTO living_characters (account_id, name, name_normalized, body_color) VALUES (?, ?, ?, ?)`,
		accountID, name, strings.ToLower(name), "#112233",
	)
	if err != nil {
		t.Fatalf("insert character %q: %v", name, err)
	}
}

func futureTimestamp(t *testing.T) string {
	t.Helper()
	return time.Now().UTC().Add(time.Hour).Format(time.RFC3339Nano)
}

func TestMigrateCreatesSchemaAndConnectionSettings(t *testing.T) {
	db := newMigratedDB(t)
	ctx := context.Background()

	if got := database.LatestVersion(); got < 1 {
		t.Fatalf("LatestVersion() = %d, want at least 1", got)
	}

	current, latest, err := db.SchemaStatus(ctx)
	if err != nil {
		t.Fatalf("SchemaStatus() error = %v", err)
	}
	if current != latest || current != database.LatestVersion() {
		t.Fatalf("schema status = %d/%d, want %d/%d", current, latest, database.LatestVersion(), database.LatestVersion())
	}

	tables := []string{
		"accounts",
		"email_tokens",
		"sessions",
		"game_handoff_tokens",
		"living_characters",
		"dead_characters",
		"world_state",
		"content_versions",
		"admin_users",
		"admin_audit_log",
		"schema_migrations",
	}
	for _, table := range tables {
		var name string
		err := db.QueryRowContext(ctx,
			`SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?`, table,
		).Scan(&name)
		if err != nil {
			t.Errorf("table %q not found: %v", table, err)
		}
	}

	var journalMode string
	if err := db.QueryRowContext(ctx, `PRAGMA journal_mode`).Scan(&journalMode); err != nil {
		t.Fatalf("read journal_mode: %v", err)
	}
	if !strings.EqualFold(journalMode, "wal") {
		t.Errorf("journal_mode = %q, want wal", journalMode)
	}

	var foreignKeys int
	if err := db.QueryRowContext(ctx, `PRAGMA foreign_keys`).Scan(&foreignKeys); err != nil {
		t.Fatalf("read foreign_keys: %v", err)
	}
	if foreignKeys != 1 {
		t.Errorf("foreign_keys = %d, want 1", foreignKeys)
	}

	var busyTimeout int
	if err := db.QueryRowContext(ctx, `PRAGMA busy_timeout`).Scan(&busyTimeout); err != nil {
		t.Fatalf("read busy_timeout: %v", err)
	}
	if busyTimeout != 5000 {
		t.Errorf("busy_timeout = %d, want 5000", busyTimeout)
	}
}

func TestMigrationsApplyTwiceAndSurviveReopen(t *testing.T) {
	path := filepath.Join(t.TempDir(), "auth.db")
	ctx := context.Background()

	db := openDB(t, path)
	first, err := db.Migrate(ctx)
	if err != nil {
		t.Fatalf("first Migrate() error = %v", err)
	}

	var appliedAt string
	if err := db.QueryRowContext(ctx,
		`SELECT applied_at FROM schema_migrations WHERE version = 1`,
	).Scan(&appliedAt); err != nil {
		t.Fatalf("read applied_at: %v", err)
	}

	accountID := insertAccount(t, db, "persist@example.com")

	second, err := db.Migrate(ctx)
	if err != nil {
		t.Fatalf("second Migrate() error = %v", err)
	}
	if first != second {
		t.Fatalf("Migrate() version changed from %d to %d", first, second)
	}

	var count int
	if err := db.QueryRowContext(ctx, `SELECT COUNT(*) FROM schema_migrations`).Scan(&count); err != nil {
		t.Fatalf("count migrations: %v", err)
	}
	if count != database.LatestVersion() {
		t.Fatalf("migration row count = %d, want %d", count, database.LatestVersion())
	}

	var appliedAtAgain string
	if err := db.QueryRowContext(ctx,
		`SELECT applied_at FROM schema_migrations WHERE version = 1`,
	).Scan(&appliedAtAgain); err != nil {
		t.Fatalf("read applied_at again: %v", err)
	}
	if appliedAtAgain != appliedAt {
		t.Fatalf("reapply changed applied_at from %q to %q", appliedAt, appliedAtAgain)
	}

	if err := db.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	reopened := openDB(t, path)
	if _, err := reopened.Migrate(ctx); err != nil {
		t.Fatalf("Migrate() after reopen error = %v", err)
	}

	var email string
	if err := reopened.QueryRowContext(ctx,
		`SELECT email FROM accounts WHERE id = ?`, accountID,
	).Scan(&email); err != nil {
		t.Fatalf("read account after reopen: %v", err)
	}
	if email != "persist@example.com" {
		t.Fatalf("email after reopen = %q", email)
	}
}

func TestConcurrentMigrationsSerialize(t *testing.T) {
	path := filepath.Join(t.TempDir(), "auth.db")
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	first := openDB(t, path)
	second := openDB(t, path)

	type result struct {
		version int
		err     error
	}

	start := make(chan struct{})
	results := make(chan result, 2)
	for _, db := range []*database.DB{first, second} {
		go func(db *database.DB) {
			<-start
			version, err := db.Migrate(ctx)
			results <- result{version: version, err: err}
		}(db)
	}
	close(start)

	for i := 0; i < 2; i++ {
		got := <-results
		if got.err != nil {
			t.Fatalf("concurrent Migrate() error = %v", got.err)
		}
		if got.version != database.LatestVersion() {
			t.Fatalf("concurrent Migrate() version = %d, want %d", got.version, database.LatestVersion())
		}
	}

	var count int
	if err := first.QueryRowContext(ctx, `SELECT COUNT(*) FROM schema_migrations`).Scan(&count); err != nil {
		t.Fatalf("count migrations: %v", err)
	}
	if count != database.LatestVersion() {
		t.Fatalf("migration row count = %d, want %d", count, database.LatestVersion())
	}
}

func TestMigrateRejectsChangedChecksum(t *testing.T) {
	db := newMigratedDB(t)
	ctx := context.Background()

	if _, err := db.ExecContext(ctx,
		`UPDATE schema_migrations SET checksum = 'not-the-embedded-checksum' WHERE version = 1`,
	); err != nil {
		t.Fatalf("tamper checksum: %v", err)
	}

	if _, err := db.Migrate(ctx); err == nil {
		t.Fatal("Migrate() succeeded after an applied migration checksum changed")
	} else if !strings.Contains(err.Error(), "checksum mismatch") {
		t.Fatalf("Migrate() error = %v, want checksum mismatch", err)
	}
}

func TestEmailUniquenessIsCaseInsensitive(t *testing.T) {
	db := newMigratedDB(t)
	ctx := context.Background()

	insertAccount(t, db, "Alice@Example.COM")

	_, err := db.ExecContext(ctx,
		`INSERT INTO accounts (email, password_hash) VALUES (?, ?)`,
		"alice@example.com", "other-hash",
	)
	if err == nil {
		t.Fatal("inserting a case variant of an existing email succeeded")
	}

	insertAccount(t, db, "bob@example.com")

	var count int
	if err := db.QueryRowContext(ctx, `SELECT COUNT(*) FROM accounts`).Scan(&count); err != nil {
		t.Fatalf("count accounts: %v", err)
	}
	if count != 2 {
		t.Fatalf("account count = %d, want 2", count)
	}
}

func TestCharacterNameUniquenessIsCaseInsensitive(t *testing.T) {
	db := newMigratedDB(t)
	ctx := context.Background()

	firstAccount := insertAccount(t, db, "first@example.com")
	secondAccount := insertAccount(t, db, "second@example.com")

	insertCharacter(t, db, firstAccount, "Aragorn")

	_, err := db.ExecContext(ctx,
		`INSERT INTO living_characters (account_id, name, name_normalized, body_color) VALUES (?, ?, ?, ?)`,
		secondAccount, "aragorn", "aragorn", "#445566",
	)
	if err == nil {
		t.Fatal("inserting a case variant of an existing character name succeeded")
	}

	insertCharacter(t, db, secondAccount, "Boromir")

	var count int
	if err := db.QueryRowContext(ctx, `SELECT COUNT(*) FROM living_characters`).Scan(&count); err != nil {
		t.Fatalf("count characters: %v", err)
	}
	if count != 2 {
		t.Fatalf("character count = %d, want 2", count)
	}
}

func TestAccountCanOwnAtMostThreeLivingCharacters(t *testing.T) {
	db := newMigratedDB(t)
	ctx := context.Background()

	accountID := insertAccount(t, db, "three@example.com")
	insertCharacter(t, db, accountID, "Alpha")
	insertCharacter(t, db, accountID, "Beta")
	insertCharacter(t, db, accountID, "Gamma")

	_, err := db.ExecContext(ctx,
		`INSERT INTO living_characters (account_id, name, name_normalized, body_color) VALUES (?, ?, ?, ?)`,
		accountID, "Delta", "delta", "#778899",
	)
	if err == nil {
		t.Fatal("fourth living character was accepted")
	}

	var count int
	if err := db.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM living_characters WHERE account_id = ?`, accountID,
	).Scan(&count); err != nil {
		t.Fatalf("count characters: %v", err)
	}
	if count != 3 {
		t.Fatalf("character count = %d, want 3", count)
	}
}

func TestOnlyOneUnrevokedSessionPerAccount(t *testing.T) {
	db := newMigratedDB(t)
	ctx := context.Background()

	accountID := insertAccount(t, db, "session@example.com")
	expiresAt := futureTimestamp(t)

	result, err := db.ExecContext(ctx,
		`INSERT INTO sessions (account_id, token_hash, expires_at) VALUES (?, ?, ?)`,
		accountID, strings.Repeat("a", 64), expiresAt,
	)
	if err != nil {
		t.Fatalf("insert first session: %v", err)
	}
	firstSessionID, _ := result.LastInsertId()

	_, err = db.ExecContext(ctx,
		`INSERT INTO sessions (account_id, token_hash, expires_at) VALUES (?, ?, ?)`,
		accountID, strings.Repeat("b", 64), expiresAt,
	)
	if err == nil {
		t.Fatal("second unrevoked session was accepted")
	}

	if _, err := db.ExecContext(ctx,
		`UPDATE sessions SET revoked_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now') WHERE id = ?`,
		firstSessionID,
	); err != nil {
		t.Fatalf("revoke first session: %v", err)
	}

	if _, err := db.ExecContext(ctx,
		`INSERT INTO sessions (account_id, token_hash, expires_at) VALUES (?, ?, ?)`,
		accountID, strings.Repeat("b", 64), expiresAt,
	); err != nil {
		t.Fatalf("insert session after revoking the first: %v", err)
	}

	var active int
	if err := db.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM sessions WHERE account_id = ? AND revoked_at IS NULL`, accountID,
	).Scan(&active); err != nil {
		t.Fatalf("count active sessions: %v", err)
	}
	if active != 1 {
		t.Fatalf("active session count = %d, want 1", active)
	}
}

func TestExpiredSessionIsRevokedBeforeANewLogin(t *testing.T) {
	db := newMigratedDB(t)
	ctx := context.Background()
	accountID := insertAccount(t, db, "renew@example.com")

	pastStart := time.Now().UTC().Add(-2 * time.Hour).Format(time.RFC3339Nano)
	pastExpiry := time.Now().UTC().Add(-time.Hour).Format(time.RFC3339Nano)
	result, err := db.ExecContext(ctx,
		`INSERT INTO sessions (account_id, token_hash, created_at, expires_at) VALUES (?, ?, ?, ?)`,
		accountID, strings.Repeat("e", 64), pastStart, pastExpiry,
	)
	if err != nil {
		t.Fatalf("insert expired session: %v", err)
	}
	expiredID, _ := result.LastInsertId()

	if _, err := db.ExecContext(ctx,
		`INSERT INTO sessions (account_id, token_hash, expires_at) VALUES (?, ?, ?)`,
		accountID, strings.Repeat("f", 64), futureTimestamp(t),
	); err != nil {
		t.Fatalf("new login after session expiry: %v", err)
	}

	var revokedAt string
	if err := db.QueryRowContext(ctx,
		`SELECT COALESCE(revoked_at, '') FROM sessions WHERE id = ?`, expiredID,
	).Scan(&revokedAt); err != nil {
		t.Fatalf("read expired session: %v", err)
	}
	if revokedAt == "" {
		t.Fatal("expired session was not revoked before the new login")
	}

	var active int
	if err := db.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM sessions WHERE account_id = ? AND revoked_at IS NULL`, accountID,
	).Scan(&active); err != nil {
		t.Fatalf("count active sessions: %v", err)
	}
	if active != 1 {
		t.Fatalf("active session count = %d, want 1", active)
	}
}

func TestGameHandoffTokensAreHashedBoundAndExpiring(t *testing.T) {
	db := newMigratedDB(t)
	ctx := context.Background()

	accountID := insertAccount(t, db, "handoff@example.com")
	result, err := db.ExecContext(ctx,
		`INSERT INTO sessions (account_id, token_hash, expires_at) VALUES (?, ?, ?)`,
		accountID, strings.Repeat("a", 64), futureTimestamp(t),
	)
	if err != nil {
		t.Fatalf("insert session: %v", err)
	}
	sessionID, _ := result.LastInsertId()

	tokenHash := strings.Repeat("h", 64)
	if _, err := db.ExecContext(ctx, `
		INSERT INTO game_handoff_tokens (account_id, session_id, token_hash, expires_at)
		VALUES (?, ?, ?, ?)`,
		accountID, sessionID, tokenHash, futureTimestamp(t),
	); err != nil {
		t.Fatalf("insert game token: %v", err)
	}

	if _, err := db.ExecContext(ctx, `
		INSERT INTO game_handoff_tokens (account_id, session_id, token_hash, expires_at)
		VALUES (?, ?, ?, ?)`,
		accountID, sessionID, tokenHash, futureTimestamp(t),
	); err == nil {
		t.Fatal("duplicate game token hash was accepted")
	}

	if _, err := db.ExecContext(ctx, `
		INSERT INTO game_handoff_tokens (account_id, session_id, token_hash, expires_at)
		VALUES (?, ?, ?, ?)`,
		accountID, 999999, strings.Repeat("i", 64), futureTimestamp(t),
	); err == nil {
		t.Fatal("game token with a missing session was accepted")
	}

	past := time.Now().UTC().Add(-time.Hour).Format(time.RFC3339Nano)
	_, err = db.ExecContext(ctx, `
		INSERT INTO game_handoff_tokens (account_id, session_id, token_hash, created_at, expires_at)
		VALUES (?, ?, ?, ?, ?)`,
		accountID, sessionID, strings.Repeat("j", 64), past, past,
	)
	if err == nil {
		t.Fatal("game token with no positive lifetime was accepted")
	}
}

func TestSessionRejectsNonPositiveLifetime(t *testing.T) {
	db := newMigratedDB(t)
	accountID := insertAccount(t, db, "expired@example.com")

	past := time.Now().UTC().Add(-time.Hour).Format(time.RFC3339Nano)
	_, err := db.ExecContext(context.Background(),
		`INSERT INTO sessions (account_id, token_hash, expires_at) VALUES (?, ?, ?)`,
		accountID, strings.Repeat("c", 64), past,
	)
	if err == nil {
		t.Fatal("session with expires_at before created_at was accepted")
	}
}

func TestFailedMultiRowTransactionRollsBack(t *testing.T) {
	db := newMigratedDB(t)
	ctx := context.Background()

	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		t.Fatalf("BeginTx() error = %v", err)
	}
	defer tx.Rollback()

	if _, err := tx.ExecContext(ctx,
		`INSERT INTO accounts (email, password_hash) VALUES (?, ?)`,
		"rollback@example.com", "hash-value",
	); err != nil {
		t.Fatalf("insert account in transaction: %v", err)
	}

	// This row violates the foreign key to accounts and must abort the whole
	// transaction, including the account inserted above.
	if _, err := tx.ExecContext(ctx,
		`INSERT INTO sessions (account_id, token_hash, expires_at) VALUES (?, ?, ?)`,
		999999, strings.Repeat("d", 64), futureTimestamp(t),
	); err == nil {
		t.Fatal("session with a missing account was accepted")
	}

	if err := tx.Rollback(); err != nil {
		t.Fatalf("Rollback() error = %v", err)
	}

	var count int
	if err := db.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM accounts WHERE email = ?`, "rollback@example.com",
	).Scan(&count); err != nil {
		t.Fatalf("count accounts: %v", err)
	}
	if count != 0 {
		t.Fatalf("rolled-back account count = %d, want 0", count)
	}
}

func TestDeadArchiveKeepsNewestFifty(t *testing.T) {
	db := newMigratedDB(t)
	ctx := context.Background()

	base := time.Date(2026, time.January, 1, 12, 0, 0, 0, time.UTC)
	for i := 0; i < 51; i++ {
		name := fmt.Sprintf("Hero%02d", i)
		diedAt := base.Add(time.Duration(i) * time.Minute).Format(time.RFC3339Nano)
		if _, err := db.ExecContext(ctx,
			`INSERT INTO dead_characters (name, died_at) VALUES (?, ?)`,
			name, diedAt,
		); err != nil {
			t.Fatalf("insert dead character %d: %v", i, err)
		}
	}

	var count int
	if err := db.QueryRowContext(ctx, `SELECT COUNT(*) FROM dead_characters`).Scan(&count); err != nil {
		t.Fatalf("count dead characters: %v", err)
	}
	if count != 50 {
		t.Fatalf("dead archive count = %d, want 50", count)
	}

	var oldestCount int
	if err := db.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM dead_characters WHERE name = 'Hero00'`,
	).Scan(&oldestCount); err != nil {
		t.Fatalf("count oldest: %v", err)
	}
	if oldestCount != 0 {
		t.Fatal("oldest dead character was not deleted at the cap")
	}

	var newest string
	if err := db.QueryRowContext(ctx,
		`SELECT name FROM dead_characters ORDER BY died_at DESC, id DESC LIMIT 1`,
	).Scan(&newest); err != nil {
		t.Fatalf("read newest: %v", err)
	}
	if newest != "Hero50" {
		t.Fatalf("newest dead character = %q, want Hero50", newest)
	}
}

func TestContentVersionsAllowOneActive(t *testing.T) {
	db := newMigratedDB(t)
	ctx := context.Background()

	hash := strings.Repeat("a", 64)
	if _, err := db.ExecContext(ctx,
		`INSERT INTO content_versions (content_version, schema_version, manifest_hash, status, activated_at)
		 VALUES (?, ?, ?, 'active', ?)`,
		"v1", 1, hash, time.Now().UTC().Format(time.RFC3339Nano),
	); err != nil {
		t.Fatalf("insert active content version: %v", err)
	}

	_, err := db.ExecContext(ctx,
		`INSERT INTO content_versions (content_version, schema_version, manifest_hash, status, activated_at)
		 VALUES (?, ?, ?, 'active', ?)`,
		"v2", 1, hash, time.Now().UTC().Format(time.RFC3339Nano),
	)
	if err == nil {
		t.Fatal("second active content version was accepted")
	}

	if _, err := db.ExecContext(ctx,
		`INSERT INTO content_versions (content_version, schema_version, manifest_hash) VALUES (?, ?, ?)`,
		"v3", 1, hash,
	); err != nil {
		t.Fatalf("insert staged content version: %v", err)
	}
}

func TestWorldStateUpsert(t *testing.T) {
	db := newMigratedDB(t)
	ctx := context.Background()

	if _, err := db.ExecContext(ctx,
		`INSERT INTO world_state (key, value) VALUES ('town_respawn_at', '2026-01-01T12:01:00Z')`,
	); err != nil {
		t.Fatalf("insert world state: %v", err)
	}

	if _, err := db.ExecContext(ctx,
		`UPDATE world_state SET value = ?, updated_at = ? WHERE key = ?`,
		"2026-01-01T12:02:00Z", time.Now().UTC().Format(time.RFC3339Nano), "town_respawn_at",
	); err != nil {
		t.Fatalf("update world state: %v", err)
	}

	var value string
	if err := db.QueryRowContext(ctx,
		`SELECT value FROM world_state WHERE key = 'town_respawn_at'`,
	).Scan(&value); err != nil {
		t.Fatalf("read world state: %v", err)
	}
	if value != "2026-01-01T12:02:00Z" {
		t.Fatalf("world state value = %q", value)
	}
}
