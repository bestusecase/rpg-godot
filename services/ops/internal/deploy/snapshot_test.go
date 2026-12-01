package deploy

import (
	"context"
	"database/sql"
	"io"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// TestSnapshotIncludesUncheckpointedWAL proves the snapshot uses SQLite's
// consistency machinery instead of a raw file copy. A committed row can still
// live only in the -wal sidecar when autocheckpoint is disabled.
func TestSnapshotIncludesUncheckpointedWAL(t *testing.T) {
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")

	db, err := sql.Open(deploySQLiteDriver, "file:"+database)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	db.SetMaxOpenConns(1)
	for _, statement := range []string{
		`PRAGMA journal_mode=WAL`,
		`PRAGMA wal_autocheckpoint=0`,
		`CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, name TEXT NOT NULL, checksum TEXT NOT NULL, applied_at TEXT NOT NULL) STRICT`,
		`INSERT INTO schema_migrations (version, name, checksum, applied_at) VALUES (8, '008_permadeath_archive.sql', 'sum', '2026-12-01T00:00:00Z')`,
		`CREATE TABLE marker (value TEXT NOT NULL)`,
		`INSERT INTO marker (value) VALUES ('before-snapshot')`,
	} {
		if _, err := db.Exec(statement); err != nil {
			t.Fatalf("%s: %v", statement, err)
		}
	}

	// Keep the writer open so SQLite does not checkpoint and remove the WAL on
	// the last connection close.
	rawCopy := filepath.Join(dir, "raw-copy.db")
	if err := copyBytes(database, rawCopy); err != nil {
		t.Fatal(err)
	}
	if hasTable(rawCopy, "marker") {
		t.Log("raw copy happened to include the row; WAL contents are timing dependent")
	}

	snapshot, err := TakeDatabaseSnapshot(
		context.Background(), database, filepath.Join(dir, "snapshots"), "op-wal", time.Now(),
	)
	if err != nil {
		t.Fatalf("TakeDatabaseSnapshot: %v", err)
	}
	if version, err := VerifySnapshot(context.Background(), snapshot); err != nil {
		t.Fatalf("VerifySnapshot: %v", err)
	} else if version != 8 {
		t.Fatalf("snapshot schema version = %d", version)
	}
	if count := countRowsInSnapshot(t, snapshot, "before-snapshot"); count != 1 {
		t.Fatalf("snapshot lost uncheckpointed row: count=%d", count)
	}

	if _, err := db.Exec(`INSERT INTO marker (value) VALUES ('after-snapshot')`); err != nil {
		t.Fatal(err)
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}

	if err := RestoreDatabaseSnapshot(context.Background(), snapshot, database); err != nil {
		t.Fatalf("RestoreDatabaseSnapshot: %v", err)
	}
	if count := countRows(t, database, "before-snapshot"); count != 1 {
		t.Fatalf("restored database lost pre-snapshot row: %d", count)
	}
	if count := countRows(t, database, "after-snapshot"); count != 0 {
		t.Fatalf("restored database kept post-snapshot row: %d", count)
	}
}

func TestVerifySnapshotRejectsCorruptFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "corrupt.db")
	if err := os.WriteFile(path, []byte("not a sqlite database"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := VerifySnapshot(context.Background(), path); err == nil {
		t.Fatal("corrupt snapshot passed verification")
	}
}

func TestTakeSnapshotRequiresDatabase(t *testing.T) {
	if _, err := TakeDatabaseSnapshot(
		context.Background(), filepath.Join(t.TempDir(), "missing.db"), t.TempDir(), "op", time.Now(),
	); err == nil {
		t.Fatal("expected missing database error")
	}
}

func copyBytes(source, target string) error {
	input, err := os.Open(source)
	if err != nil {
		return err
	}
	defer input.Close()
	output, err := os.Create(target)
	if err != nil {
		return err
	}
	if _, err := io.Copy(output, input); err != nil {
		_ = output.Close()
		return err
	}
	return output.Close()
}

func hasTable(path, table string) bool {
	db, err := sql.Open(deploySQLiteDriver, "file:"+path+"?_pragma=query_only(1)")
	if err != nil {
		return false
	}
	defer db.Close()
	var name string
	err = db.QueryRow(`SELECT name FROM sqlite_master WHERE type='table' AND name=?`, table).Scan(&name)
	return err == nil
}

func countRowsInSnapshot(t *testing.T, path, value string) int {
	t.Helper()
	db, err := sql.Open(deploySQLiteDriver, "file:"+path+"?_pragma=query_only(1)")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var count int
	if err := db.QueryRow(`SELECT COUNT(*) FROM marker WHERE value = ?`, value).Scan(&count); err != nil {
		t.Fatal(err)
	}
	return count
}
