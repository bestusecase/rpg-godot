package deploy

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

const deploySQLiteDriver = "sqlite"

// TakeDatabaseSnapshot writes a consistent SQLite snapshot with VACUUM INTO.
// VACUUM INTO opens a read transaction and writes a complete, standalone
// database file, so uncheckpointed WAL frames are included. A raw copy of only
// the .db file would silently lose committed rows that still live in the -wal
// sidecar.
func TakeDatabaseSnapshot(
	ctx context.Context,
	databasePath, snapshotDir, operation string,
	now time.Time,
) (string, error) {
	if strings.TrimSpace(databasePath) == "" {
		return "", errors.New("auth database path is not configured")
	}
	if strings.TrimSpace(snapshotDir) == "" {
		return "", errors.New("snapshot directory is not configured")
	}
	databasePath, err := filepath.Abs(databasePath)
	if err != nil {
		return "", fmt.Errorf("resolve auth database: %w", err)
	}
	if _, err := os.Stat(databasePath); err != nil {
		return "", fmt.Errorf("open auth database: %w", err)
	}
	snapshotDir, err = filepath.Abs(snapshotDir)
	if err != nil {
		return "", fmt.Errorf("resolve snapshot directory: %w", err)
	}
	if err := os.MkdirAll(snapshotDir, 0o750); err != nil {
		return "", fmt.Errorf("create snapshot directory: %w", err)
	}

	suffix := operation
	if suffix == "" {
		suffix = fmt.Sprintf("%d", now.UnixNano())
	}
	target := filepath.Join(
		snapshotDir,
		fmt.Sprintf("auth-%s-%s.db", now.UTC().Format("20060102T150405Z"), sanitizeName(suffix)),
	)
	if _, err := os.Stat(target); err == nil {
		return "", fmt.Errorf("snapshot already exists: %s", target)
	}

	db, err := openSQLite(ctx, databasePath, false)
	if err != nil {
		return "", fmt.Errorf("open auth database for snapshot: %w", err)
	}
	// VACUUM cannot run inside an explicit transaction; it takes its own
	// consistent read snapshot and writes a fully populated database file.
	if _, err := db.ExecContext(ctx, `VACUUM INTO ?`, target); err != nil {
		_ = db.Close()
		_ = os.Remove(target)
		return "", fmt.Errorf("snapshot auth database: %w", err)
	}
	if err := db.Close(); err != nil {
		_ = os.Remove(target)
		return "", fmt.Errorf("close auth database after snapshot: %w", err)
	}

	version, err := VerifySnapshot(ctx, target)
	if err != nil {
		_ = os.Remove(target)
		return "", err
	}
	sourceVersion, err := DatabaseSchemaVersion(ctx, databasePath)
	if err == nil && sourceVersion > 0 && version != sourceVersion {
		_ = os.Remove(target)
		return "", fmt.Errorf(
			"snapshot schema version %d does not match live database %d",
			version, sourceVersion,
		)
	}
	return target, nil
}

// VerifySnapshot runs an integrity check and returns the highest applied
// migration version. A snapshot that cannot be opened is not a backup.
func VerifySnapshot(ctx context.Context, path string) (int, error) {
	if strings.TrimSpace(path) == "" {
		return 0, errors.New("snapshot path is empty")
	}
	db, err := openSQLite(ctx, path, true)
	if err != nil {
		return 0, fmt.Errorf("open snapshot %s: %w", path, err)
	}
	defer db.Close()

	var verdict string
	if err := db.QueryRowContext(ctx, `PRAGMA integrity_check`).Scan(&verdict); err != nil {
		return 0, fmt.Errorf("check snapshot integrity: %w", err)
	}
	if !strings.EqualFold(strings.TrimSpace(verdict), "ok") {
		return 0, fmt.Errorf("snapshot %s failed integrity_check: %s", path, verdict)
	}
	return readSchemaVersion(ctx, db), nil
}

// DatabaseSchemaVersion reads the highest applied migration version without
// changing the database.
func DatabaseSchemaVersion(ctx context.Context, path string) (int, error) {
	db, err := openSQLite(ctx, path, true)
	if err != nil {
		return 0, err
	}
	defer db.Close()
	return readSchemaVersion(ctx, db), nil
}

func readSchemaVersion(ctx context.Context, db *sql.DB) int {
	var version int
	err := db.QueryRowContext(ctx,
		`SELECT COALESCE(MAX(version), 0) FROM schema_migrations`,
	).Scan(&version)
	if err != nil {
		return 0
	}
	return version
}

// RestoreDatabaseSnapshot replaces the live database with the snapshot after
// removing stale WAL/SHM sidecars. It is only safe while every writer is
// stopped; the caller enforces that stop and start ordering.
func RestoreDatabaseSnapshot(ctx context.Context, snapshotPath, databasePath string) error {
	if strings.TrimSpace(snapshotPath) == "" {
		return errors.New("snapshot path is not configured")
	}
	if strings.TrimSpace(databasePath) == "" {
		return errors.New("auth database path is not configured")
	}
	snapshotPath, err := filepath.Abs(snapshotPath)
	if err != nil {
		return fmt.Errorf("resolve snapshot: %w", err)
	}
	databasePath, err = filepath.Abs(databasePath)
	if err != nil {
		return fmt.Errorf("resolve auth database: %w", err)
	}
	if _, err := os.Stat(snapshotPath); err != nil {
		return fmt.Errorf("read snapshot: %w", err)
	}
	if _, err := VerifySnapshot(ctx, snapshotPath); err != nil {
		return err
	}

	mode := os.FileMode(0o600)
	if info, err := os.Stat(databasePath); err == nil {
		mode = info.Mode().Perm()
	}
	ownerUID, ownerGID, hasOwner := fileOwner(databasePath)
	if err := os.MkdirAll(filepath.Dir(databasePath), 0o750); err != nil {
		return fmt.Errorf("create auth database directory: %w", err)
	}

	for _, sidecar := range []string{databasePath + "-wal", databasePath + "-shm"} {
		if err := os.Remove(sidecar); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("remove stale sqlite sidecar %s: %w", sidecar, err)
		}
	}

	temporary, err := os.CreateTemp(filepath.Dir(databasePath), filepath.Base(databasePath)+".restore-*")
	if err != nil {
		return fmt.Errorf("create restore file: %w", err)
	}
	temporaryPath := temporary.Name()
	cleanup := func() {
		_ = temporary.Close()
		_ = os.Remove(temporaryPath)
	}
	source, err := os.Open(snapshotPath)
	if err != nil {
		cleanup()
		return fmt.Errorf("open snapshot for restore: %w", err)
	}
	if _, err := io.Copy(temporary, source); err != nil {
		_ = source.Close()
		cleanup()
		return fmt.Errorf("copy snapshot: %w", err)
	}
	if err := source.Close(); err != nil {
		cleanup()
		return fmt.Errorf("close snapshot: %w", err)
	}
	if err := temporary.Chmod(mode); err != nil {
		cleanup()
		return fmt.Errorf("set restored database mode: %w", err)
	}
	if err := temporary.Sync(); err != nil {
		cleanup()
		return fmt.Errorf("sync restored database: %w", err)
	}
	if err := temporary.Close(); err != nil {
		_ = os.Remove(temporaryPath)
		return fmt.Errorf("close restored database: %w", err)
	}
	if err := os.Rename(temporaryPath, databasePath); err != nil {
		_ = os.Remove(temporaryPath)
		return fmt.Errorf("replace auth database: %w", err)
	}
	if hasOwner {
		if err := applyOwner(databasePath, ownerUID, ownerGID); err != nil {
			return fmt.Errorf("restore auth database ownership: %w", err)
		}
	}
	if directory, err := os.Open(filepath.Dir(databasePath)); err == nil {
		_ = directory.Sync()
		_ = directory.Close()
	}
	return nil
}

func openSQLite(ctx context.Context, path string, readOnly bool) (*sql.DB, error) {
	absolute, err := filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	u := url.URL{Scheme: "file", Path: filepath.ToSlash(absolute)}
	query := u.Query()
	query.Add("_pragma", "busy_timeout(10000)")
	if readOnly {
		query.Add("_pragma", "query_only(1)")
	}
	u.RawQuery = query.Encode()

	db, err := sql.Open(deploySQLiteDriver, u.String())
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
		return nil, err
	}
	return db, nil
}

func sanitizeName(value string) string {
	var builder strings.Builder
	for _, r := range value {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '-', r == '_':
			builder.WriteRune(r)
		default:
			builder.WriteByte('-')
		}
	}
	name := strings.Trim(builder.String(), "-")
	if name == "" {
		return "deploy"
	}
	return name
}
