package database

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"embed"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"path"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

//go:embed migrations/*.sql
var migrationFiles embed.FS

type migration struct {
	version  int
	name     string
	checksum string
	sql      string
}

var (
	migrationOnce sync.Once
	migrationList []migration
	migrationErr  error
)

func loadMigrations() ([]migration, error) {
	entries, err := fs.ReadDir(migrationFiles, "migrations")
	if err != nil {
		return nil, fmt.Errorf("read embedded migrations: %w", err)
	}

	migrations := make([]migration, 0, len(entries))
	seen := make(map[int]string, len(entries))

	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".sql") {
			continue
		}

		version, err := migrationVersion(entry.Name())
		if err != nil {
			return nil, err
		}
		if other, ok := seen[version]; ok {
			return nil, fmt.Errorf("migrations %q and %q share version %d", other, entry.Name(), version)
		}
		seen[version] = entry.Name()

		body, err := migrationFiles.ReadFile(path.Join("migrations", entry.Name()))
		if err != nil {
			return nil, fmt.Errorf("read migration %q: %w", entry.Name(), err)
		}

		sum := sha256.Sum256(body)
		migrations = append(migrations, migration{
			version:  version,
			name:     entry.Name(),
			checksum: hex.EncodeToString(sum[:]),
			sql:      string(body),
		})
	}

	if len(migrations) == 0 {
		return nil, errors.New("no embedded migrations found")
	}

	sort.Slice(migrations, func(i, j int) bool {
		return migrations[i].version < migrations[j].version
	})

	return migrations, nil
}

func migrationVersion(name string) (int, error) {
	prefix, _, ok := strings.Cut(name, "_")
	if !ok {
		return 0, fmt.Errorf("migration %q must be named <version>_<description>.sql", name)
	}
	version, err := strconv.Atoi(prefix)
	if err != nil || version <= 0 {
		return 0, fmt.Errorf("migration %q has an invalid version prefix", name)
	}
	return version, nil
}

func migrations() ([]migration, error) {
	migrationOnce.Do(func() {
		migrationList, migrationErr = loadMigrations()
	})
	return migrationList, migrationErr
}

// LatestVersion is the newest embedded schema version. Health checks compare
// this with the version recorded in schema_migrations.
func LatestVersion() int {
	list, err := migrations()
	if err != nil || len(list) == 0 {
		return 0
	}
	return list[len(list)-1].version
}

// Migrate applies every embedded migration that is not yet recorded. Each
// migration runs in its own immediate transaction and records a checksum in
// schema_migrations. Re-running Migrate is a no-op. If an applied migration's
// file changed, Migrate fails instead of silently diverging.
func (d *DB) Migrate(ctx context.Context) (int, error) {
	list, err := migrations()
	if err != nil {
		return 0, err
	}

	if err := d.ensureMigrationTable(ctx); err != nil {
		return 0, err
	}

	for _, m := range list {
		if err := d.applyMigration(ctx, m); err != nil {
			return 0, err
		}
	}

	return d.CurrentVersion(ctx)
}

// CurrentVersion returns the highest applied migration version, or zero for a
// database that has never been migrated.
func (d *DB) CurrentVersion(ctx context.Context) (int, error) {
	var version int
	err := d.DB.QueryRowContext(ctx,
		`SELECT COALESCE(MAX(version), 0) FROM schema_migrations`,
	).Scan(&version)
	if err != nil {
		return 0, fmt.Errorf("read schema version: %w", err)
	}
	return version, nil
}

// ErrSchemaIncomplete means the migration table has a gap (for example 1 and
// 3 applied with 2 missing). MAX(version) alone would hide that corruption.
var ErrSchemaIncomplete = errors.New("schema migrations are incomplete")

// SchemaStatus returns the applied version and the newest embedded version.
// The health endpoint reports "behind" when they differ and treats a gap as an
// unavailable schema rather than reporting a healthy version.
func (d *DB) SchemaStatus(ctx context.Context) (current, latest int, err error) {
	latest = LatestVersion()
	var count, minimum int
	err = d.DB.QueryRowContext(ctx, `
SELECT COALESCE(MAX(version), 0), COUNT(*), COALESCE(MIN(version), 0)
FROM schema_migrations`).Scan(&current, &count, &minimum)
	if err != nil {
		return 0, latest, fmt.Errorf("read schema version: %w", err)
	}
	if current > 0 && (count != current || minimum != 1) {
		return current, latest, fmt.Errorf("%w: applied versions 1..%d contain %d rows", ErrSchemaIncomplete, current, count)
	}
	return current, latest, nil
}

func (d *DB) ensureMigrationTable(ctx context.Context) error {
	_, err := d.DB.ExecContext(ctx, `
CREATE TABLE IF NOT EXISTS schema_migrations (
	version    INTEGER PRIMARY KEY,
	name       TEXT NOT NULL,
	checksum   TEXT NOT NULL,
	applied_at TEXT NOT NULL
) STRICT`)
	if err != nil {
		return fmt.Errorf("create schema_migrations: %w", err)
	}
	return nil
}

func (d *DB) applyMigration(ctx context.Context, m migration) error {
	conn, err := d.DB.Conn(ctx)
	if err != nil {
		return fmt.Errorf("acquire migration connection: %w", err)
	}
	defer conn.Close()

	// BEGIN IMMEDIATE takes SQLite's write lock before the version check. Two
	// service processes starting together therefore serialize here instead of
	// racing to apply the same migration.
	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return fmt.Errorf("begin migration %d: %w", m.version, err)
	}

	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	var existingChecksum string
	err = conn.QueryRowContext(ctx,
		`SELECT checksum FROM schema_migrations WHERE version = ?`, m.version,
	).Scan(&existingChecksum)
	switch {
	case err == nil:
		if existingChecksum != m.checksum {
			return fmt.Errorf(
				"migration %d (%s) checksum mismatch: applied %s, embedded %s",
				m.version, m.name, existingChecksum, m.checksum,
			)
		}
		// Already applied with the same contents.
		if _, err := conn.ExecContext(ctx, "ROLLBACK"); err != nil {
			return fmt.Errorf("release migration lock for %d: %w", m.version, err)
		}
		committed = true
		return nil
	case errors.Is(err, sql.ErrNoRows):
		// Apply below.
	default:
		return fmt.Errorf("check migration %d: %w", m.version, err)
	}

	if _, err := conn.ExecContext(ctx, m.sql); err != nil {
		return fmt.Errorf("apply migration %d (%s): %w", m.version, m.name, err)
	}

	appliedAt := time.Now().UTC().Format(time.RFC3339Nano)
	if _, err := conn.ExecContext(ctx,
		`INSERT INTO schema_migrations (version, name, checksum, applied_at) VALUES (?, ?, ?, ?)`,
		m.version, m.name, m.checksum, appliedAt,
	); err != nil {
		return fmt.Errorf("record migration %d (%s): %w", m.version, m.name, err)
	}

	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return fmt.Errorf("commit migration %d (%s): %w", m.version, m.name, err)
	}
	committed = true
	return nil
}
