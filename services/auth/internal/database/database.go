// Package database owns the auth service SQLite connection and migrations.
//
// The auth service is the only migration authority. Godot servers and tools
// must treat the database as read-only and refuse to start when the schema
// version does not match the version they expect.
package database

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	_ "modernc.org/sqlite" // CGO-free SQLite driver.
)

// DriverName is the database/sql driver registered by modernc.org/sqlite.
const DriverName = "sqlite"

const busyTimeout = 5 * time.Second

// DB wraps the SQLite connection pool. *sql.DB is embedded so repositories and
// public-interface tests can use transactions and queries directly.
type DB struct {
	*sql.DB
	path string
}

// Open opens (creating if needed) a SQLite database at path and configures WAL,
// foreign keys, a busy timeout, and normal synchronous writes. Parent
// directories are created with owner-only permissions.
func Open(ctx context.Context, path string) (*DB, error) {
	path = strings.TrimSpace(path)
	if path == "" {
		return nil, errors.New("database path must not be empty")
	}

	absolute, err := filepath.Abs(path)
	if err != nil {
		return nil, fmt.Errorf("resolve database path: %w", err)
	}

	if err := os.MkdirAll(filepath.Dir(absolute), 0o700); err != nil {
		return nil, fmt.Errorf("create database directory: %w", err)
	}

	raw, err := sql.Open(DriverName, dataSourceName(absolute))
	if err != nil {
		return nil, fmt.Errorf("open database: %w", err)
	}

	raw.SetMaxOpenConns(10)
	raw.SetMaxIdleConns(10)
	raw.SetConnMaxLifetime(0)

	db := &DB{DB: raw, path: absolute}

	if err := db.Ping(ctx); err != nil {
		raw.Close()
		return nil, fmt.Errorf("ping database: %w", err)
	}

	var journalMode string
	if err := raw.QueryRowContext(ctx, "PRAGMA journal_mode").Scan(&journalMode); err != nil {
		raw.Close()
		return nil, fmt.Errorf("read journal mode: %w", err)
	}
	if !strings.EqualFold(journalMode, "wal") {
		raw.Close()
		return nil, fmt.Errorf("SQLite journal mode is %q, want WAL", journalMode)
	}

	return db, nil
}

// Path returns the absolute path of the open database.
func (d *DB) Path() string {
	return d.path
}

// Ping checks that SQLite still answers.
func (d *DB) Ping(ctx context.Context) error {
	return d.DB.PingContext(ctx)
}

func dataSourceName(path string) string {
	u := url.URL{Scheme: "file", Path: filepath.ToSlash(path)}
	query := u.Query()
	query.Add("_pragma", fmt.Sprintf("busy_timeout(%d)", busyTimeout.Milliseconds()))
	query.Add("_pragma", "journal_mode(WAL)")
	query.Add("_pragma", "foreign_keys(1)")
	query.Add("_pragma", "synchronous(NORMAL)")
	u.RawQuery = query.Encode()
	return u.String()
}
