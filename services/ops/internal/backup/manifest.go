package backup

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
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

const backupSQLiteDriver = "sqlite"

// Counts are the durable identities a restore drill must find. They are
// recorded at backup time and compared with the restored scratch database.
type Counts struct {
	Accounts        int64 `json:"accounts"`
	Characters      int64 `json:"characters"`
	DeadCharacters  int64 `json:"dead_archive"`
	WorldState      int64 `json:"world_state"`
	ContentVersions int64 `json:"content_versions"`
}

// Manifest travels inside the encrypted container. It is not a secret, but
// keeping it encrypted avoids exposing player counts or content state from the
// object store.
type Manifest struct {
	ManifestVersion       int       `json:"manifest_version"`
	CreatedAt             time.Time `json:"created_at"`
	Operation             string    `json:"operation,omitempty"`
	DatabaseSHA256        string    `json:"database_sha256"`
	DatabaseSize          int64     `json:"database_size"`
	DatabaseSchemaVersion int       `json:"database_schema_version"`
	Counts                Counts    `json:"counts"`
	ContentVersion        string    `json:"content_version"`
	KeyID                 string    `json:"key_id"`
}

func manifestJSON(manifest Manifest) ([]byte, error) {
	if manifest.ManifestVersion == 0 {
		manifest.ManifestVersion = CurrentManifestVersion
	}
	raw, err := json.Marshal(manifest)
	if err != nil {
		return nil, fmt.Errorf("encode backup manifest: %w", err)
	}
	return raw, nil
}

func decodeManifest(raw []byte, target *Manifest) error {
	if err := json.Unmarshal(raw, target); err != nil {
		return fmt.Errorf("%w: invalid manifest: %v", ErrCorrupt, err)
	}
	return nil
}

// surveyDatabase opens a database read-only and counts the tables a restore
// must preserve. Missing tables are a hard error: a backup that lacks them is
// not a valid auth database.
func surveyDatabase(ctx context.Context, path string) (Counts, int, string, error) {
	db, err := openSQLite(ctx, path)
	if err != nil {
		return Counts{}, 0, "", err
	}
	defer db.Close()

	var verdict string
	if err := db.QueryRowContext(ctx, `PRAGMA integrity_check`).Scan(&verdict); err != nil {
		return Counts{}, 0, "", fmt.Errorf("check database integrity: %w", err)
	}
	if !strings.EqualFold(strings.TrimSpace(verdict), "ok") {
		return Counts{}, 0, "", fmt.Errorf("database failed integrity_check: %s", verdict)
	}

	counts := Counts{}
	for name, target := range map[string]*int64{
		"accounts":          &counts.Accounts,
		"living_characters": &counts.Characters,
		"dead_characters":   &counts.DeadCharacters,
		"world_state":       &counts.WorldState,
		"content_versions":  &counts.ContentVersions,
	} {
		if err := db.QueryRowContext(ctx, `SELECT COUNT(*) FROM `+name).Scan(target); err != nil {
			return Counts{}, 0, "", fmt.Errorf("count %s: %w", name, err)
		}
	}

	var version int
	if err := db.QueryRowContext(ctx,
		`SELECT COALESCE(MAX(version), 0) FROM schema_migrations`,
	).Scan(&version); err != nil {
		return Counts{}, 0, "", fmt.Errorf("read schema version: %w", err)
	}

	var contentVersion string
	err = db.QueryRowContext(ctx,
		`SELECT content_version FROM content_versions WHERE status = 'active' LIMIT 1`,
	).Scan(&contentVersion)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return Counts{}, 0, "", fmt.Errorf("read active content version: %w", err)
	}
	return counts, version, contentVersion, nil
}

func fileSHA256(path string) (string, int64, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", 0, err
	}
	defer file.Close()
	hash := sha256.New()
	size, err := io.Copy(hash, file)
	if err != nil {
		return "", 0, err
	}
	return hex.EncodeToString(hash.Sum(nil)), size, nil
}

// TakeSnapshot writes a WAL-consistent SQLite snapshot with VACUUM INTO and
// verifies its integrity and schema version. A raw file copy would miss
// committed rows that still live in the -wal sidecar.
func TakeSnapshot(
	ctx context.Context,
	databasePath, snapshotDir, operation string,
	now time.Time,
) (string, error) {
	if strings.TrimSpace(databasePath) == "" {
		return "", errors.New("auth database path is not configured")
	}
	if strings.TrimSpace(snapshotDir) == "" {
		return "", errors.New("backup work directory is not configured")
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
		return "", fmt.Errorf("resolve backup work directory: %w", err)
	}
	if err := os.MkdirAll(snapshotDir, 0o750); err != nil {
		return "", fmt.Errorf("create backup work directory: %w", err)
	}

	name := backupBaseName(now, operation) + ".db"
	target := filepath.Join(snapshotDir, name)
	if _, err := os.Stat(target); err == nil {
		return "", fmt.Errorf("snapshot already exists: %s", target)
	}

	db, err := openSQLiteWritable(ctx, databasePath)
	if err != nil {
		return "", fmt.Errorf("open auth database for snapshot: %w", err)
	}
	if _, err := db.ExecContext(ctx, `VACUUM INTO ?`, target); err != nil {
		_ = db.Close()
		_ = os.Remove(target)
		return "", fmt.Errorf("snapshot auth database: %w", err)
	}
	if err := db.Close(); err != nil {
		_ = os.Remove(target)
		return "", fmt.Errorf("close auth database after snapshot: %w", err)
	}
	if err := os.Chmod(target, 0o600); err != nil {
		_ = os.Remove(target)
		return "", fmt.Errorf("protect snapshot file: %w", err)
	}

	_, version, _, err := surveyDatabase(ctx, target)
	if err != nil {
		_ = os.Remove(target)
		return "", fmt.Errorf("verify snapshot: %w", err)
	}
	sourceVersion, err := databaseSchemaVersion(ctx, databasePath)
	if err == nil && sourceVersion > 0 && version != sourceVersion {
		_ = os.Remove(target)
		return "", fmt.Errorf(
			"snapshot schema version %d does not match live database %d",
			version, sourceVersion,
		)
	}
	return target, nil
}

func databaseSchemaVersion(ctx context.Context, path string) (int, error) {
	db, err := openSQLite(ctx, path)
	if err != nil {
		return 0, err
	}
	defer db.Close()
	var version int
	if err := db.QueryRowContext(ctx,
		`SELECT COALESCE(MAX(version), 0) FROM schema_migrations`,
	).Scan(&version); err != nil {
		return 0, err
	}
	return version, nil
}

func openSQLite(ctx context.Context, path string) (*sql.DB, error) {
	return openSQLiteWithOptions(ctx, path, true)
}

func openSQLiteWritable(ctx context.Context, path string) (*sql.DB, error) {
	return openSQLiteWithOptions(ctx, path, false)
}

func openSQLiteWithOptions(ctx context.Context, path string, readOnly bool) (*sql.DB, error) {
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

	db, err := sql.Open(backupSQLiteDriver, u.String())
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

func backupBaseName(now time.Time, operation string) string {
	if now.IsZero() {
		now = time.Now()
	}
	suffix := sanitizeName(operation)
	if suffix == "" {
		suffix = "daily"
	}
	return fmt.Sprintf("auth-%s-%s", now.UTC().Format("20060102T150405Z"), suffix)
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
	return strings.Trim(builder.String(), "-")
}
