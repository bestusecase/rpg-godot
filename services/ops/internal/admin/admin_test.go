package admin

import (
	"context"
	"database/sql"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"testing"
	"time"
)

var testNow = time.Date(2026, time.December, 1, 12, 0, 0, 0, time.UTC)

func newTestStore(t *testing.T) (*Store, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "auth.db")
	applyMigrations(t, path)
	store, err := Open(context.Background(), path)
	if err != nil {
		t.Fatalf("Open() error = %v", err)
	}
	store.Now = func() time.Time { return testNow }
	t.Cleanup(func() { _ = store.Close() })
	return store, path
}

func applyMigrations(t *testing.T, path string) {
	t.Helper()
	_, file, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("runtime.Caller failed")
	}
	dir := filepath.Join(filepath.Dir(file), "..", "..", "..", "auth", "internal", "database", "migrations")
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("read migrations %s: %v", dir, err)
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
	db, err := sql.Open(sqliteDriver, "file:"+path+"?_pragma=foreign_keys(1)&_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)")
	if err != nil {
		t.Fatalf("open test database: %v", err)
	}
	defer db.Close()
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".sql") {
			continue
		}
		body, err := os.ReadFile(filepath.Join(dir, entry.Name()))
		if err != nil {
			t.Fatalf("read migration %s: %v", entry.Name(), err)
		}
		if _, err := db.Exec(string(body)); err != nil {
			t.Fatalf("apply migration %s: %v", entry.Name(), err)
		}
	}
	// The real auth runner bootstraps this table before applying migrations.
	if _, err := db.Exec(`
CREATE TABLE IF NOT EXISTS schema_migrations (
	version    INTEGER PRIMARY KEY,
	name       TEXT NOT NULL,
	checksum   TEXT NOT NULL,
	applied_at TEXT NOT NULL
) STRICT`); err != nil {
		t.Fatalf("create schema_migrations: %v", err)
	}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".sql") {
			continue
		}
		version := strings.SplitN(entry.Name(), "_", 2)[0]
		var number int
		for _, r := range version {
			number = number*10 + int(r-'0')
		}
		if _, err := db.Exec(
			`INSERT OR IGNORE INTO schema_migrations (version, name, checksum, applied_at) VALUES (?, ?, ?, ?)`,
			number, entry.Name(), "test", testNow.Format(time.RFC3339),
		); err != nil {
			t.Fatalf("record migration %s: %v", entry.Name(), err)
		}
	}
}

func insertAccount(t *testing.T, store *Store, email string, verified bool) int64 {
	t.Helper()
	var verifiedAt any
	if verified {
		verifiedAt = testNow.Format(timestampLayout)
	}
	result, err := store.db.Exec(`
INSERT INTO accounts (email, password_hash, email_verified_at, created_at, updated_at)
VALUES (?, ?, ?, ?, ?)`,
		email, "hash", verifiedAt, testNow.Format(timestampLayout), testNow.Format(timestampLayout))
	if err != nil {
		t.Fatalf("insert account %s: %v", email, err)
	}
	id, err := result.LastInsertId()
	if err != nil {
		t.Fatalf("account id: %v", err)
	}
	return id
}

func insertCharacter(t *testing.T, store *Store, accountID int64, name string) int64 {
	t.Helper()
	result, err := store.db.Exec(`
INSERT INTO living_characters (account_id, name, name_normalized, body_color, created_at, updated_at)
VALUES (?, ?, ?, '#112233', ?, ?)`,
		accountID, name, strings.ToLower(name),
		testNow.Format(timestampLayout), testNow.Format(timestampLayout))
	if err != nil {
		t.Fatalf("insert character %s: %v", name, err)
	}
	id, err := result.LastInsertId()
	if err != nil {
		t.Fatalf("character id: %v", err)
	}
	_, _ = store.db.Exec(`INSERT INTO character_selections (account_id, character_id) VALUES (?, ?)`, accountID, id)
	return id
}

func insertSession(t *testing.T, store *Store, accountID int64, tokenHash string) int64 {
	t.Helper()
	result, err := store.db.Exec(`
INSERT INTO sessions (account_id, token_hash, created_at, expires_at)
VALUES (?, ?, ?, ?)`,
		accountID, tokenHash, testNow.Format(timestampLayout),
		testNow.Add(24*time.Hour).Format(timestampLayout))
	if err != nil {
		t.Fatalf("insert session: %v", err)
	}
	id, _ := result.LastInsertId()
	return id
}

func insertGameToken(t *testing.T, store *Store, accountID, sessionID int64, tokenHash string) {
	t.Helper()
	_, err := store.db.Exec(`
INSERT INTO game_handoff_tokens (account_id, session_id, token_hash, created_at, expires_at)
VALUES (?, ?, ?, ?, ?)`,
		accountID, sessionID, tokenHash, testNow.Format(timestampLayout),
		testNow.Add(time.Hour).Format(timestampLayout))
	if err != nil {
		t.Fatalf("insert game token: %v", err)
	}
}

func insertResetToken(t *testing.T, store *Store, accountID int64, tokenHash string) {
	t.Helper()
	_, err := store.db.Exec(`
INSERT INTO email_tokens (account_id, kind, token_hash, created_at, expires_at)
VALUES (?, 'reset_password', ?, ?, ?)`,
		accountID, tokenHash, testNow.Format(timestampLayout),
		testNow.Add(time.Hour).Format(timestampLayout))
	if err != nil {
		t.Fatalf("insert reset token: %v", err)
	}
}

func insertLease(t *testing.T, store *Store, accountID, characterID, sessionID int64, runHash string) {
	t.Helper()
	_, err := store.db.Exec(`
INSERT INTO active_game_characters
	(account_id, character_id, session_id, run_token_hash, server_id, protocol, entered_at, renewed_at, expires_at)
VALUES (?, ?, ?, ?, 'test', 1, ?, ?, ?)`,
		accountID, characterID, sessionID, runHash,
		testNow.Format(timestampLayout), testNow.Format(timestampLayout),
		testNow.Add(2*time.Minute).Format(timestampLayout))
	if err != nil {
		t.Fatalf("insert lease: %v", err)
	}
}

func insertCharacterAudit(t *testing.T, store *Store, accountID, characterID int64, name string) {
	t.Helper()
	_, err := store.db.Exec(`
INSERT INTO character_audit_log (account_id, character_id, character_name, action, occurred_at)
VALUES (?, ?, ?, 'delete', ?)`,
		accountID, characterID, name, testNow.Format(timestampLayout))
	if err != nil {
		t.Fatalf("insert character audit: %v", err)
	}
}

func insertDeadCharacter(t *testing.T, store *Store, name string, characterID *int64, diedAt time.Time) int64 {
	t.Helper()
	result, err := store.db.Exec(`
INSERT INTO dead_characters (name, died_at, character_id) VALUES (?, ?, ?)`,
		name, diedAt.Format(timestampLayout), characterID)
	if err != nil {
		t.Fatalf("insert dead character: %v", err)
	}
	id, _ := result.LastInsertId()
	return id
}

func countRows(t *testing.T, store *Store, query string, args ...any) int {
	t.Helper()
	var count int
	if err := store.db.QueryRow(query, args...).Scan(&count); err != nil {
		t.Fatalf("count query: %v", err)
	}
	return count
}

func bootstrap(t *testing.T, store *Store, email string) GrantResult {
	t.Helper()
	result, err := store.Grant(context.Background(), email, email, RoleOwner, "test bootstrap")
	if err != nil {
		t.Fatalf("bootstrap grant: %v", err)
	}
	if !result.Bootstrap {
		t.Fatalf("first grant was not a bootstrap: %+v", result)
	}
	return result
}
