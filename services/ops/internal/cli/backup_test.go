package cli

import (
	"bytes"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	_ "modernc.org/sqlite"
)

func writeTestKey(t *testing.T, path string) string {
	t.Helper()
	material := make([]byte, 32)
	if _, err := rand.Read(material); err != nil {
		t.Fatal(err)
	}
	value := hex.EncodeToString(material)
	if err := os.WriteFile(path, []byte(value), 0o600); err != nil {
		t.Fatal(err)
	}
	return value
}

func seedCLIDatabase(t *testing.T, path string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	db, err := sql.Open("sqlite", "file:"+path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	db.SetMaxOpenConns(1)
	for _, statement := range []string{
		`PRAGMA journal_mode=WAL`,
		`CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, name TEXT NOT NULL, checksum TEXT NOT NULL, applied_at TEXT NOT NULL) STRICT`,
		`INSERT INTO schema_migrations (version, name, checksum, applied_at) VALUES (8, '008_permadeath_archive.sql', 'sum', '2026-12-01T00:00:00Z')`,
		`CREATE TABLE accounts (id INTEGER PRIMARY KEY AUTOINCREMENT, email TEXT NOT NULL)`,
		`CREATE TABLE living_characters (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)`,
		`CREATE TABLE dead_characters (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)`,
		`CREATE TABLE world_state (key TEXT PRIMARY KEY, value TEXT NOT NULL)`,
		`CREATE TABLE content_versions (id INTEGER PRIMARY KEY AUTOINCREMENT, content_version TEXT NOT NULL, status TEXT NOT NULL)`,
		`INSERT INTO accounts (email) VALUES ('one@example.test')`,
		`INSERT INTO living_characters (name) VALUES ('Alice')`,
		`INSERT INTO dead_characters (name) VALUES ('Bob')`,
		`INSERT INTO world_state (key, value) VALUES ('town.respawn_at', '0')`,
		`INSERT INTO content_versions (content_version, status) VALUES ('1.9.0', 'active')`,
	} {
		if _, err := db.Exec(statement); err != nil {
			t.Fatalf("%s: %v", statement, err)
		}
	}
}

func TestBackupCommandCreatesAndDrillsBackup(t *testing.T) {
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")
	seedCLIDatabase(t, database)
	keyFile := filepath.Join(dir, "backup.key")
	keyValue := writeTestKey(t, keyFile)
	common := []string{
		"--db", database,
		"--backup-work-dir", filepath.Join(dir, "work"),
		"--backup-local-dir", filepath.Join(dir, "offsite"),
		"--backup-key-file", keyFile,
		"--json",
	}

	var stdout, stderr bytes.Buffer
	code := Run(t.Context(), append([]string{"backup"}, common...), &stdout, &stderr)
	if code != 0 {
		t.Fatalf("backup exit = %d\nstdout=%s\nstderr=%s", code, stdout.String(), stderr.String())
	}
	var created struct {
		Status string `json:"status"`
		Backup string `json:"backup"`
		KeyID  string `json:"key_id"`
		Errors []string
	}
	if err := json.Unmarshal(stdout.Bytes(), &created); err != nil {
		t.Fatalf("decode backup JSON: %v (%s)", err, stdout.String())
	}
	if created.Status != "ok" || created.Backup == "" || created.KeyID == "" {
		t.Fatalf("backup report = %+v", created)
	}
	if strings.Contains(stdout.String(), keyValue) {
		t.Fatal("CLI output leaked the key")
	}

	stdout.Reset()
	stderr.Reset()
	code = Run(t.Context(), append([]string{"backup", "restore-drill"}, common...), &stdout, &stderr)
	if code != 0 {
		t.Fatalf("drill exit = %d\nstdout=%s\nstderr=%s", code, stdout.String(), stderr.String())
	}
	var drilled struct {
		Status   string `json:"status"`
		Restored *struct {
			ScratchRestore bool `json:"scratch_restore"`
			Counts         struct {
				Accounts       int64 `json:"accounts"`
				Characters     int64 `json:"characters"`
				DeadCharacters int64 `json:"dead_archive"`
				WorldState     int64 `json:"world_state"`
			} `json:"counts"`
			ContentVersion string `json:"content_version"`
		} `json:"restored"`
	}
	if err := json.Unmarshal(stdout.Bytes(), &drilled); err != nil {
		t.Fatalf("decode drill JSON: %v (%s)", err, stdout.String())
	}
	if drilled.Status != "ok" || drilled.Restored == nil || !drilled.Restored.ScratchRestore {
		t.Fatalf("drill report = %+v", drilled)
	}
	if drilled.Restored.Counts.Accounts != 1 ||
		drilled.Restored.Counts.Characters != 1 ||
		drilled.Restored.Counts.DeadCharacters != 1 ||
		drilled.Restored.Counts.WorldState != 1 {
		t.Fatalf("drill counts = %+v", drilled.Restored.Counts)
	}
	if drilled.Restored.ContentVersion != "1.9.0" {
		t.Fatalf("content version = %q", drilled.Restored.ContentVersion)
	}
}

func TestRestoreDrillWrongKeyExitsNonZero(t *testing.T) {
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")
	seedCLIDatabase(t, database)
	keyFile := filepath.Join(dir, "backup.key")
	writeTestKey(t, keyFile)
	wrongKeyFile := filepath.Join(dir, "wrong.key")
	writeTestKey(t, wrongKeyFile)
	common := []string{
		"--db", database,
		"--backup-work-dir", filepath.Join(dir, "work"),
		"--backup-local-dir", filepath.Join(dir, "offsite"),
		"--backup-key-file", keyFile,
	}
	var stdout, stderr bytes.Buffer
	if code := Run(t.Context(), append([]string{"backup"}, common...), &stdout, &stderr); code != 0 {
		t.Fatalf("backup exit = %d: %s", code, stderr.String())
	}

	drill := append([]string{"backup", "restore-drill"}, common...)
	drill = append(drill, "--backup-key-file", wrongKeyFile)
	stdout.Reset()
	stderr.Reset()
	code := Run(t.Context(), drill, &stdout, &stderr)
	if code == 0 {
		t.Fatalf("wrong-key drill exit = 0\nstdout=%s", stdout.String())
	}
	if !strings.Contains(stdout.String(), "wrong key or corrupt") {
		t.Fatalf("stdout = %s", stdout.String())
	}
	if !strings.Contains(stderr.String(), "restore_drill_failed") {
		t.Fatalf("alert was not logged: %s", stderr.String())
	}
}

func TestDeployCodeRequiresBackupKey(t *testing.T) {
	dir := t.TempDir()
	server := filepath.Join(dir, "server")
	auth := filepath.Join(dir, "portal")
	for _, path := range []string{server, auth} {
		if err := os.WriteFile(path, []byte("binary"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	database := filepath.Join(dir, "auth.db")
	seedCLIDatabase(t, database)

	var stdout, stderr bytes.Buffer
	code := Run(t.Context(), []string{
		"deploy", "code", "--yes",
		"--server-artifact", server,
		"--auth-artifact", auth,
		"--server-binary", filepath.Join(dir, "bin", "server"),
		"--auth-binary", filepath.Join(dir, "bin", "portal"),
		"--snapshot-dir", filepath.Join(dir, "snapshots"),
		"--backup-dir", filepath.Join(dir, "builds"),
		"--journal", filepath.Join(dir, "journal.jsonl"),
		"--db", database,
		"--backup-work-dir", filepath.Join(dir, "work"),
		"--backup-local-dir", filepath.Join(dir, "offsite"),
		"--backup-key-file", filepath.Join(dir, "missing.key"),
	}, &stdout, &stderr)
	if code != 3 {
		t.Fatalf("exit = %d\nstdout=%s\nstderr=%s", code, stdout.String(), stderr.String())
	}
	if !strings.Contains(stderr.String(), "backup key") {
		t.Fatalf("stderr = %s", stderr.String())
	}
}
