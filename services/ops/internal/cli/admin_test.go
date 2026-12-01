package cli

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"testing"
	"time"

	_ "modernc.org/sqlite"

	"github.com/bestusecase/rpg-godot/services/ops/internal/admin"
)

var cliTestNow = time.Date(2026, time.December, 1, 12, 0, 0, 0, time.UTC)

func newAdminTestDB(t *testing.T) (string, *sql.DB) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "auth.db")
	_, file, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("runtime.Caller failed")
	}
	dir := filepath.Join(filepath.Dir(file), "..", "..", "..", "auth", "internal", "database", "migrations")
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("read migrations: %v", err)
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
	db, err := sql.Open("sqlite", "file:"+path+"?_pragma=foreign_keys(1)&_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)")
	if err != nil {
		t.Fatalf("open test database: %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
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
		version := 0
		for _, r := range strings.SplitN(entry.Name(), "_", 2)[0] {
			version = version*10 + int(r-'0')
		}
		if _, err := db.Exec(
			`INSERT OR IGNORE INTO schema_migrations (version, name, checksum, applied_at) VALUES (?, ?, 'test', ?)`,
			version, entry.Name(), cliTestNow.Format(time.RFC3339),
		); err != nil {
			t.Fatalf("record migration %s: %v", entry.Name(), err)
		}
	}
	return path, db
}

func seedCLIAccount(t *testing.T, db *sql.DB, email string, verified bool) int64 {
	t.Helper()
	var verifiedAt any
	if verified {
		verifiedAt = cliTestNow.Format("2006-01-02T15:04:05.000Z")
	}
	result, err := db.Exec(`
INSERT INTO accounts (email, password_hash, email_verified_at, created_at, updated_at)
VALUES (?, 'hash', ?, ?, ?)`,
		email, verifiedAt, cliTestNow.Format("2006-01-02T15:04:05.000Z"),
		cliTestNow.Format("2006-01-02T15:04:05.000Z"))
	if err != nil {
		t.Fatalf("seed account: %v", err)
	}
	id, _ := result.LastInsertId()
	return id
}

func seedCLICharacter(t *testing.T, db *sql.DB, accountID int64, name string) int64 {
	t.Helper()
	result, err := db.Exec(`
INSERT INTO living_characters (account_id, name, name_normalized, body_color)
VALUES (?, ?, ?, '#112233')`, accountID, name, strings.ToLower(name))
	if err != nil {
		t.Fatalf("seed character: %v", err)
	}
	id, _ := result.LastInsertId()
	return id
}

func seedCLISession(t *testing.T, db *sql.DB, accountID int64) int64 {
	t.Helper()
	result, err := db.Exec(`
INSERT INTO sessions (account_id, token_hash, created_at, expires_at)
VALUES (?, ?, ?, ?)`,
		accountID, strings.Repeat("1", 64),
		cliTestNow.Format("2006-01-02T15:04:05.000Z"),
		cliTestNow.Add(24*time.Hour).Format("2006-01-02T15:04:05.000Z"))
	if err != nil {
		t.Fatalf("seed session: %v", err)
	}
	id, _ := result.LastInsertId()
	return id
}

func runAdminCommand(t *testing.T, args ...string) (int, string, string) {
	t.Helper()
	var stdout, stderr bytes.Buffer
	code := Run(context.Background(), args, &stdout, &stderr)
	return code, stdout.String(), stderr.String()
}

func decodeJSON[T any](t *testing.T, raw string) T {
	t.Helper()
	var value T
	if err := json.Unmarshal([]byte(raw), &value); err != nil {
		t.Fatalf("decode JSON %q: %v", raw, err)
	}
	return value
}

func startCLIGameAdmin(t *testing.T, players int) string {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				buffer := make([]byte, 1024)
				_, _ = conn.Read(buffer)
				_, _ = fmt.Fprintf(conn, "RPG_GODOT_ADMIN {\"ok\":true,\"command\":\"status\",\"status\":{\"players\":%d}}\n", players)
			}()
		}
	}()
	return listener.Addr().String()
}

func countCLI(t *testing.T, db *sql.DB, query string, args ...any) int {
	t.Helper()
	var count int
	if err := db.QueryRow(query, args...).Scan(&count); err != nil {
		t.Fatalf("count query: %v", err)
	}
	return count
}

func TestAdminCLIAllowlistFirstRegistrantAndAudit(t *testing.T) {
	path, db := newAdminTestDB(t)
	seedCLIAccount(t, db, "first@example.com", true)

	code, _, stderr := runAdminCommand(t, "admin", "grants", "--db", path, "--actor", "first@example.com", "--json")
	if code != 3 || !strings.Contains(stderr, "not an authorized administrator") {
		t.Fatalf("first registrant grants: exit=%d stderr=%s", code, stderr)
	}
	if countCLI(t, db, `SELECT COUNT(*) FROM admin_users`) != 0 {
		t.Fatal("first registrant became an administrator")
	}

	code, stdout, stderr := runAdminCommand(t,
		"admin", "grant", "owner@example.com", "--actor", "owner@example.com",
		"--role", "owner", "--note", "local bootstrap", "--db", path, "--json")
	if code != 0 {
		t.Fatalf("bootstrap grant: exit=%d stderr=%s", code, stderr)
	}
	granted := decodeJSON[admin.GrantResult](t, stdout)
	if !granted.Bootstrap || granted.Grant.Role != admin.RoleOwner {
		t.Fatalf("bootstrap result = %+v", granted)
	}

	code, stdout, stderr = runAdminCommand(t,
		"admin", "grant", "ops@example.com", "--actor", "owner@example.com",
		"--role", "operator", "--db", path, "--json")
	if code != 0 {
		t.Fatalf("operator grant: exit=%d stderr=%s", code, stderr)
	}

	code, _, stderr = runAdminCommand(t,
		"admin", "grant", "sneaky@example.com", "--actor", "first@example.com",
		"--db", path, "--json")
	if code != 3 || !strings.Contains(stderr, "not an authorized administrator") {
		t.Fatalf("first registrant grant: exit=%d stderr=%s", code, stderr)
	}

	code, stdout, stderr = runAdminCommand(t,
		"admin", "grants", "--actor", "ops@example.com", "--db", path, "--json")
	if code != 0 {
		t.Fatalf("grants list: exit=%d stderr=%s", code, stderr)
	}
	var grants []admin.Grant
	if err := json.Unmarshal([]byte(stdout), &grants); err != nil {
		t.Fatalf("decode grants: %v (%s)", err, stdout)
	}
	if len(grants) != 2 {
		t.Fatalf("grants = %+v", grants)
	}
	for _, grant := range grants {
		if grant.Email == "first@example.com" {
			t.Fatal("first registrant appears in the allowlist")
		}
	}

	code, stdout, stderr = runAdminCommand(t,
		"admin", "audit", "list", "--actor", "owner@example.com", "--db", path, "--json")
	if code != 0 {
		t.Fatalf("audit list: exit=%d stderr=%s", code, stderr)
	}
	var entries []admin.AuditEntry
	if err := json.Unmarshal([]byte(stdout), &entries); err != nil {
		t.Fatalf("decode audit: %v (%s)", err, stdout)
	}
	results := map[string]string{}
	for _, entry := range entries {
		results[entry.Action+"/"+entry.Target] = entry.Result
	}
	if results["admin.grant/owner@example.com"] != "ok" {
		t.Fatalf("audit missing successful bootstrap grant: %+v", entries)
	}
	if countCLI(t, db, `SELECT COUNT(*) FROM admin_audit_log WHERE result = 'denied' AND actor = 'first@example.com'`) == 0 {
		t.Fatal("denied first-registrant action was not audited")
	}
}

func TestAdminCLIRecoveryDeletionTownArchiveAndWrappers(t *testing.T) {
	path, db := newAdminTestDB(t)
	owner := "owner@example.com"
	code, _, stderr := runAdminCommand(t,
		"admin", "grant", owner, "--actor", owner, "--role", "owner", "--db", path)
	if code != 0 {
		t.Fatalf("bootstrap: %s", stderr)
	}

	target := seedCLIAccount(t, db, "player@example.com", true)
	charA := seedCLICharacter(t, db, target, "Ayla")
	_ = seedCLICharacter(t, db, target, "Bram")
	session := seedCLISession(t, db, target)
	if _, err := db.Exec(`
INSERT INTO game_handoff_tokens (account_id, session_id, token_hash, created_at, expires_at)
VALUES (?, ?, ?, ?, ?)`, target, session, strings.Repeat("2", 64),
		cliTestNow.Format("2006-01-02T15:04:05.000Z"),
		cliTestNow.Add(time.Hour).Format("2006-01-02T15:04:05.000Z")); err != nil {
		t.Fatalf("seed game token: %v", err)
	}
	if _, err := db.Exec(`
INSERT INTO dead_characters (name, died_at, character_id) VALUES ('OldAyla', ?, ?)`,
		cliTestNow.Add(-time.Hour).Format("2006-01-02T15:04:05.000Z"), charA); err != nil {
		t.Fatalf("seed dead character: %v", err)
	}
	if _, err := db.Exec(`
INSERT INTO world_state (key, value) VALUES ('town_timeline', '{"version":1}')`); err != nil {
		t.Fatalf("seed town state: %v", err)
	}
	resetLink := filepath.Join(t.TempDir(), "reset.code")

	code, stdout, stderr := runAdminCommand(t,
		"admin", "account", "recover", "player@example.com", "--actor", owner,
		"--revoke-sessions", "--force-reset", "--reset-link-file", resetLink,
		"--db", path, "--json")
	if code != 0 {
		t.Fatalf("account recover: exit=%d stderr=%s", code, stderr)
	}
	recovery := decodeJSON[admin.RecoveryReport](t, stdout)
	if recovery.SessionsRevoked != 1 || !recovery.ResetTokenIssued {
		t.Fatalf("recovery report = %+v", recovery)
	}
	if countCLI(t, db, `SELECT COUNT(*) FROM sessions WHERE account_id = ? AND revoked_at IS NULL`, target) != 0 {
		t.Fatal("CLI recovery did not revoke the session")
	}
	if _, err := os.Stat(resetLink); err != nil {
		t.Fatalf("reset link file: %v", err)
	}
	if strings.Contains(stdout, "OldAyla") {
		t.Fatal("unexpected data in recovery output")
	}

	code, stdout, stderr = runAdminCommand(t,
		"admin", "archive", "list", "--actor", owner, "--db", path, "--json")
	if code != 0 {
		t.Fatalf("archive list: exit=%d stderr=%s", code, stderr)
	}
	records := decodeJSON[[]admin.ArchiveRecord](t, stdout)
	if len(records) != 1 || records[0].Name != "OldAyla" {
		t.Fatalf("archive = %+v", records)
	}
	code, stdout, stderr = runAdminCommand(t,
		"admin", "archive", "show", "OldAyla", "--actor", owner, "--db", path, "--json")
	if code != 0 {
		t.Fatalf("archive show: exit=%d stderr=%s", code, stderr)
	}

	// Town reset fails closed when the game admin socket cannot prove zero
	// players, and only --force overrides that.
	code, _, stderr = runAdminCommand(t,
		"admin", "town", "reset", "--actor", owner, "--db", path,
		"--game-admin", "127.0.0.1:1")
	if code != 3 || !strings.Contains(stderr, "refusing town reset") {
		t.Fatalf("unknown players reset: exit=%d stderr=%s", code, stderr)
	}
	if countCLI(t, db, `SELECT COUNT(*) FROM world_state WHERE key = 'town_timeline'`) != 1 {
		t.Fatal("failed town reset cleared state")
	}
	adminAddress := startCLIGameAdmin(t, 0)
	code, stdout, stderr = runAdminCommand(t,
		"admin", "town", "reset", "--actor", owner, "--db", path,
		"--game-admin", adminAddress, "--json")
	if code != 0 {
		t.Fatalf("empty town reset: exit=%d stderr=%s", code, stderr)
	}
	town := decodeJSON[admin.TownResetReport](t, stdout)
	if !town.Cleared || town.ConnectedPlayers != 0 {
		t.Fatalf("town report = %+v", town)
	}
	if countCLI(t, db, `SELECT COUNT(*) FROM world_state WHERE key = 'town_timeline'`) != 0 {
		t.Fatal("town state was not cleared")
	}

	// Deletion requires --yes and retains the public dead archive.
	code, _, stderr = runAdminCommand(t,
		"admin", "account", "delete", "player@example.com", "--actor", owner, "--db", path)
	if code != 3 || !strings.Contains(stderr, "requires --yes") {
		t.Fatalf("unconfirmed delete: exit=%d stderr=%s", code, stderr)
	}
	code, stdout, stderr = runAdminCommand(t,
		"admin", "account", "delete", "player@example.com", "--actor", owner,
		"--yes", "--db", path, "--json")
	if code != 0 {
		t.Fatalf("account delete: exit=%d stderr=%s", code, stderr)
	}
	deleted := decodeJSON[admin.DeletionReport](t, stdout)
	if deleted.LivingCharactersDeleted != 2 || deleted.DeadRecordsRetained != 1 {
		t.Fatalf("deletion report = %+v", deleted)
	}
	if countCLI(t, db, `SELECT COUNT(*) FROM living_characters WHERE account_id = ?`, target) != 0 {
		t.Fatal("CLI deletion left living characters")
	}
	if countCLI(t, db, `SELECT COUNT(*) FROM dead_characters`) != 1 {
		t.Fatal("CLI deletion removed public dead history")
	}

	// Deploy status is delegated and audited.
	journal := filepath.Join(t.TempDir(), "journal.jsonl")
	code, _, stderr = runAdminCommand(t,
		"admin", "deploy", "status", "--actor", owner, "--db", path,
		"--journal", journal, "--json")
	if code != 0 {
		t.Fatalf("admin deploy status: exit=%d stderr=%s", code, stderr)
	}
	if countCLI(t, db, `SELECT COUNT(*) FROM admin_audit_log WHERE action = 'deploy.status' AND result = 'ok'`) != 1 {
		t.Fatal("deploy status was not audited")
	}

	// Service control is delegated and records a failed audit for an unknown
	// service (no services map is configured).
	code, _, _ = runAdminCommand(t,
		"admin", "service", "start", "missing", "--actor", owner, "--db", path)
	if code != 3 {
		t.Fatalf("admin service missing exit = %d, want 3", code)
	}
	if countCLI(t, db, `SELECT COUNT(*) FROM admin_audit_log WHERE action = 'service.start' AND result = 'failed'`) != 1 {
		t.Fatal("failed service control was not audited")
	}

	// Every command above wrote an audit row with an actor and target.
	var missing int
	if err := db.QueryRow(`
SELECT COUNT(*) FROM admin_audit_log WHERE actor = '' OR target = '' OR result NOT IN ('ok','denied','failed')`,
	).Scan(&missing); err != nil {
		t.Fatalf("audit completeness query: %v", err)
	}
	if missing != 0 {
		t.Fatalf("%d audit rows lack actor, target, or a valid result", missing)
	}
}

func TestAdminCLILiveRestoreKeepsSafetyAndAudits(t *testing.T) {
	path, db := newAdminTestDB(t)
	owner := "owner@example.com"
	if code, _, stderr := runAdminCommand(t,
		"admin", "grant", owner, "--actor", owner, "--db", path); code != 0 {
		t.Fatalf("bootstrap: %s", stderr)
	}
	seedCLIAccount(t, db, "before@example.com", true)
	dir := t.TempDir()
	keyFile := filepath.Join(dir, "backup.key")
	if err := os.WriteFile(keyFile, []byte(strings.Repeat("cd", 32)), 0o600); err != nil {
		t.Fatal(err)
	}
	work := filepath.Join(dir, "work")
	local := filepath.Join(dir, "offsite")
	backupArgs := []string{
		"--actor", owner, "--db", path,
		"--auth-url", "http://127.0.0.1:1", "--game-admin", "127.0.0.1:1",
		"--backup-work-dir", work, "--backup-destination", "local",
		"--backup-local-dir", local, "--backup-key-file", keyFile,
	}
	if code, _, stderr := runAdminCommand(t,
		append([]string{"admin", "backup", "create", "--json"}, backupArgs...)...); code != 0 {
		t.Fatalf("admin backup: %s", stderr)
	}

	seedCLIAccount(t, db, "after@example.com", true)
	if _, err := db.Exec(`PRAGMA wal_checkpoint(TRUNCATE)`); err != nil {
		t.Fatal(err)
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}

	code, stdout, stderr := runAdminCommand(t,
		append([]string{"admin", "restore", "--yes", "--json"}, backupArgs...)...)
	if code != 0 {
		t.Fatalf("admin restore: exit=%d stderr=%s", code, stderr)
	}
	var report struct {
		Status         string `json:"status"`
		TargetDatabase string `json:"target_database"`
		SafetyBackup   string `json:"safety_backup"`
		Restored       *struct {
			Live bool `json:"live"`
		} `json:"restored"`
	}
	if err := json.Unmarshal([]byte(stdout), &report); err != nil {
		t.Fatalf("decode restore JSON: %v (%s)", err, stdout)
	}
	if report.Status != "ok" || report.Restored == nil || !report.Restored.Live {
		t.Fatalf("restore report = %+v", report)
	}
	if report.SafetyBackup == "" {
		t.Fatal("restore did not report a safety copy")
	}
	if _, err := os.Stat(report.SafetyBackup); err != nil {
		t.Fatalf("safety copy missing: %v", err)
	}

	restored, err := sql.Open("sqlite", "file:"+path+"?_pragma=query_only(1)")
	if err != nil {
		t.Fatal(err)
	}
	defer restored.Close()
	if countCLI(t, restored, `SELECT COUNT(*) FROM accounts WHERE email = 'after@example.com'`) != 0 {
		t.Fatal("restore kept post-backup rows")
	}
	if countCLI(t, restored, `SELECT COUNT(*) FROM accounts WHERE email = 'before@example.com'`) != 1 {
		t.Fatal("restore lost the pre-backup account")
	}
	if countCLI(t, restored, `SELECT COUNT(*) FROM admin_users WHERE email = ?`, owner) != 1 {
		t.Fatal("restore lost the administrator allowlist from the backup")
	}
	if countCLI(t, restored, `SELECT COUNT(*) FROM admin_audit_log WHERE action = 'backup.restore_live' AND result = 'ok'`) != 1 {
		t.Fatal("restore action was not audited in the restored database")
	}
}

func TestAdminBackupWrapperWritesAudit(t *testing.T) {
	path, _ := newAdminTestDB(t)
	owner := "owner@example.com"
	if code, _, stderr := runAdminCommand(t,
		"admin", "grant", owner, "--actor", owner, "--db", path); code != 0 {
		t.Fatalf("bootstrap: %s", stderr)
	}
	dir := t.TempDir()
	keyFile := filepath.Join(dir, "backup.key")
	if err := os.WriteFile(keyFile, []byte(strings.Repeat("ab", 32)), 0o600); err != nil {
		t.Fatal(err)
	}
	work := filepath.Join(dir, "work")
	local := filepath.Join(dir, "offsite")
	code, stdout, stderr := runAdminCommand(t,
		"admin", "backup", "create", "--actor", owner, "--db", path,
		"--backup-work-dir", work, "--backup-destination", "local",
		"--backup-local-dir", local, "--backup-key-file", keyFile, "--json")
	if code != 0 {
		t.Fatalf("admin backup: exit=%d stderr=%s", code, stderr)
	}
	if !strings.Contains(stdout, `"operation": "backup"`) {
		t.Fatalf("backup output = %s", stdout)
	}
	// The audit write happens after the backup, so reopen and query the file.
	db, err := sql.Open("sqlite", "file:"+path+"?_pragma=query_only(1)")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var count int
	if err := db.QueryRow(`SELECT COUNT(*) FROM admin_audit_log WHERE action = 'backup.create'`).Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 1 {
		t.Fatalf("backup.create audit rows = %d, want 1", count)
	}
}
