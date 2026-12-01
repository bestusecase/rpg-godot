package status

import (
	"context"
	"database/sql"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

const sqliteDriver = "sqlite"

// databaseSnapshot is everything the ops report reads from the auth database.
// The ops CLI is a reader only: every connection sets query_only so a bug or
// future edit cannot write to the auth service's single-writer database.
type databaseSnapshot struct {
	currentVersion    int
	migrationCount    int
	migrationMinimum  int
	contentVersion    *string
	manifestHash      *string
	sourceCommit      *string
	contentActivated  *time.Time
	lastCharacterSave *time.Time
	lastTownSave      *time.Time
	activeLeases      int
	livingCharacters  int
}

func probeDatabase(ctx context.Context, path string, timeout time.Duration) DatabaseReport {
	report := DatabaseReport{
		Status:  "unavailable",
		Path:    path,
		Schema:  SchemaReport{Status: "unavailable"},
		Content: DatabaseContent{Status: "unavailable"},
	}
	if strings.TrimSpace(path) == "" {
		report.Status = "not_configured"
		report.Schema.Status = "not_configured"
		report.Content.Status = "not_configured"
		return report
	}
	absolute, err := filepath.Abs(path)
	if err != nil {
		report.Error = fmt.Sprintf("resolve database path: %v", err)
		return report
	}
	report.Path = absolute
	if _, err := os.Stat(absolute); err != nil {
		report.Error = fmt.Sprintf("open auth database: %v", err)
		return report
	}

	probeCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	db, err := openReadOnly(probeCtx, absolute)
	if err != nil {
		report.Error = fmt.Sprintf("open auth database: %v", err)
		return report
	}
	defer db.Close()

	snapshot, err := readDatabaseSnapshot(probeCtx, db)
	if err != nil {
		report.Error = err.Error()
		return report
	}

	report.Status = "ok"
	current := snapshot.currentVersion
	report.Schema = SchemaReport{Status: "ok", CurrentVersion: &current}
	if snapshot.currentVersion > 0 &&
		(snapshot.migrationCount != snapshot.currentVersion || snapshot.migrationMinimum != 1) {
		report.Schema.Status = "incomplete"
	}
	report.Content = DatabaseContent{
		Status:        "none",
		ActiveVersion: snapshot.contentVersion,
		ManifestHash:  snapshot.manifestHash,
		SourceCommit:  snapshot.sourceCommit,
		ActivatedAt:   snapshot.contentActivated,
	}
	if snapshot.contentVersion != nil {
		report.Content.Status = "ok"
	}
	report.Autosave = DatabaseAutosave{
		LastCharacterSaveAt: snapshot.lastCharacterSave,
		LastTownSaveAt:      snapshot.lastTownSave,
		ActiveLeases:        snapshot.activeLeases,
		LivingCharacters:    snapshot.livingCharacters,
	}
	return report
}

func openReadOnly(ctx context.Context, path string) (*sql.DB, error) {
	// A plain read-write open with query_only is used rather than mode=ro
	// because a WAL database needs the -shm sidecar. query_only makes every
	// statement read-only after the pragma, including accidental future code.
	u := url.URL{Scheme: "file", Path: filepath.ToSlash(path)}
	query := u.Query()
	query.Add("_pragma", "busy_timeout(3000)")
	query.Add("_pragma", "query_only(1)")
	u.RawQuery = query.Encode()

	db, err := sql.Open(sqliteDriver, u.String())
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	if err := db.PingContext(ctx); err != nil {
		db.Close()
		return nil, err
	}
	return db, nil
}

func readDatabaseSnapshot(ctx context.Context, db *sql.DB) (databaseSnapshot, error) {
	var snapshot databaseSnapshot
	if err := db.QueryRowContext(ctx, `
SELECT COALESCE(MAX(version), 0), COUNT(*), COALESCE(MIN(version), 0)
FROM schema_migrations`).Scan(
		&snapshot.currentVersion, &snapshot.migrationCount, &snapshot.migrationMinimum,
	); err != nil {
		return snapshot, fmt.Errorf("read schema migrations: %w", err)
	}

	// A migration may predate the content_versions table. Missing optional
	// tables are reported as unknown rather than failing the whole probe.
	var contentVersion, manifestHash, sourceCommit, activatedAt sql.NullString
	err := db.QueryRowContext(ctx, `
SELECT content_version, manifest_hash, COALESCE(source_commit, ''), COALESCE(activated_at, '')
FROM content_versions
WHERE status = 'active'
LIMIT 1`).Scan(&contentVersion, &manifestHash, &sourceCommit, &activatedAt)
	switch {
	case err == nil:
		snapshot.contentVersion = stringPtr(contentVersion.String, contentVersion.Valid)
		snapshot.manifestHash = stringPtr(manifestHash.String, manifestHash.Valid)
		snapshot.sourceCommit = stringPtr(sourceCommit.String, sourceCommit.Valid)
		snapshot.contentActivated = parseSQLiteTime(activatedAt.String)
	case err == sql.ErrNoRows:
		// No active row: a fresh database is valid.
	default:
		// Older schema without the table. Leave content unknown.
	}

	var lastCharacter, lastTown sql.NullString
	if err := db.QueryRowContext(ctx,
		`SELECT MAX(last_played_at) FROM living_characters`,
	).Scan(&lastCharacter); err == nil {
		snapshot.lastCharacterSave = parseSQLiteTime(lastCharacter.String)
	}
	if err := db.QueryRowContext(ctx,
		`SELECT updated_at FROM world_state WHERE key = 'town_timeline'`,
	).Scan(&lastTown); err == nil {
		snapshot.lastTownSave = parseSQLiteTime(lastTown.String)
	}

	_ = db.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM active_game_characters`,
	).Scan(&snapshot.activeLeases)
	_ = db.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM living_characters`,
	).Scan(&snapshot.livingCharacters)

	return snapshot, nil
}

func stringPtr(value string, valid bool) *string {
	if !valid {
		return nil
	}
	copy := value
	return &copy
}

func parseSQLiteTime(value string) *time.Time {
	value = strings.TrimSpace(value)
	if value == "" {
		return nil
	}
	for _, layout := range []string{
		"2006-01-02T15:04:05.000Z", // SQLite strftime('%Y-%m-%dT%H:%M:%fZ')
		time.RFC3339Nano,
		time.RFC3339,
		"2006-01-02 15:04:05.999999999Z07:00",
	} {
		if parsed, err := time.Parse(layout, value); err == nil {
			utc := parsed.UTC()
			return &utc
		}
	}
	return nil
}
