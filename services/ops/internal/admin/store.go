// Package admin implements the operator-only administration surface.
//
// It is deliberately separate from the public auth HTTP API: the only way to
// call these operations is the local ops CLI running on the host over SSH.
// The package writes the auth database directly inside BEGIN IMMEDIATE
// transactions. The auth service remains the migration authority and the only
// service writer; the admin CLI is a second, operator-invoked writer that
// SQLite serialises against the service. It is never reachable from a game RPC,
// a public HTTP route, or the loopback game admin socket.
package admin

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

	_ "modernc.org/sqlite"
)

const (
	sqliteDriver = "sqlite"

	// RoleOwner may manage grants, delete accounts, and restore backups.
	RoleOwner = "owner"
	// RoleOperator may inspect state, recover accounts, reset town state, and
	// run deploy/backup/service commands.
	RoleOperator = "operator"

	// ResultOK, ResultDenied, and ResultFailed are the audit verdicts.
	ResultOK     = "ok"
	ResultDenied = "denied"
	ResultFailed = "failed"

	timestampLayout = "2006-01-02T15:04:05.000Z"
)

var (
	// ErrSchemaOutdated means migration 009 has not been applied yet.
	ErrSchemaOutdated = errors.New("admin schema is not applied (start the auth service once to run migration 009)")
	// ErrActorRequired means the command did not name the acting administrator.
	ErrActorRequired = errors.New("an administrator actor email is required (--actor or RPG_OPS_ADMIN_ACTOR)")
	// ErrNotAuthorized means the actor has no active grant with enough privilege.
	ErrNotAuthorized = errors.New("actor is not an authorized administrator")
	// ErrAccountNotFound means no account has that email.
	ErrAccountNotFound = errors.New("account not found")
	// ErrGrantNotFound means no active grant exists for that email.
	ErrGrantNotFound = errors.New("administrator grant not found")
	// ErrAlreadyGranted means an active grant already exists.
	ErrAlreadyGranted = errors.New("administrator is already granted")
	// ErrLastOwner prevents revoking the final owner and locking every operator
	// out of grant management.
	ErrLastOwner = errors.New("cannot revoke the last owner grant")
	// ErrConfirmRequired means a destructive command omitted --yes.
	ErrConfirmRequired = errors.New("destructive command requires --yes")
	// ErrTownOccupied means a town reset was attempted with players connected
	// or an unknown player count.
	ErrTownOccupied = errors.New("refusing town reset while players may be connected")
)

// Store is an operator connection to the auth SQLite database.
type Store struct {
	db   *sql.DB
	path string
	// Now is injectable in tests.
	Now func() time.Time
}

// Open opens the auth database for admin writes. The caller must be the local
// operator; permissions are the host's responsibility.
func Open(ctx context.Context, path string) (*Store, error) {
	path = strings.TrimSpace(path)
	if path == "" {
		return nil, errors.New("auth database path is not configured")
	}
	absolute, err := filepath.Abs(path)
	if err != nil {
		return nil, fmt.Errorf("resolve auth database path: %w", err)
	}
	if _, err := os.Stat(absolute); err != nil {
		return nil, fmt.Errorf("open auth database: %w", err)
	}

	u := url.URL{Scheme: "file", Path: filepath.ToSlash(absolute)}
	query := u.Query()
	query.Add("_pragma", "busy_timeout(5000)")
	query.Add("_pragma", "foreign_keys(1)")
	query.Add("_pragma", "journal_mode(WAL)")
	query.Add("_pragma", "synchronous(NORMAL)")
	u.RawQuery = query.Encode()

	db, err := sql.Open(sqliteDriver, u.String())
	if err != nil {
		return nil, fmt.Errorf("open auth database: %w", err)
	}
	// One connection keeps the transaction serialisation deterministic and
	// avoids pool connections observing stale PRAGMA state.
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)

	store := &Store{db: db, path: absolute, Now: time.Now}
	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("open auth database: %w", err)
	}
	if err := store.checkSchema(ctx); err != nil {
		_ = db.Close()
		return nil, err
	}
	return store, nil
}

// Close releases the database handle. It is safe to call more than once so a
// live restore can close the connection before replacing the file and still
// let the command's deferred cleanup run.
func (s *Store) Close() error {
	if s == nil || s.db == nil {
		return nil
	}
	db := s.db
	s.db = nil
	return db.Close()
}

// Path returns the absolute database path.
func (s *Store) Path() string { return s.path }

func (s *Store) checkSchema(ctx context.Context) error {
	for _, table := range []string{"admin_users", "admin_audit_log"} {
		var name string
		err := s.db.QueryRowContext(ctx,
			`SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?`, table,
		).Scan(&name)
		if errors.Is(err, sql.ErrNoRows) {
			return ErrSchemaOutdated
		}
		if err != nil {
			return fmt.Errorf("check admin schema: %w", err)
		}
	}
	return nil
}

func (s *Store) now() time.Time {
	if s.Now != nil {
		return s.Now().UTC()
	}
	return time.Now().UTC()
}

func (s *Store) timestamp() string {
	return s.now().Format(timestampLayout)
}

// auditedError marks an expected denial or failure whose audit row must commit
// even though the command reports an error. Only validation/authorization paths
// that performed no mutation use it.
type auditedError struct{ err error }

func (e auditedError) Error() string { return e.err.Error() }
func (e auditedError) Unwrap() error { return e.err }

func keepAudit(err error) error {
	if err == nil {
		return nil
	}
	return auditedError{err: err}
}

// writeTx runs fn inside BEGIN IMMEDIATE, which takes SQLite's write lock before
// any read. Every admin mutation and its audit row therefore commit together,
// and concurrent admin invocations serialise.
func (s *Store) writeTx(ctx context.Context, fn func(*sql.Conn) error) error {
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return fmt.Errorf("acquire admin connection: %w", err)
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return fmt.Errorf("begin admin transaction: %w", err)
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	if err := fn(conn); err != nil {
		var audited auditedError
		if !errors.As(err, &audited) {
			return err
		}
		// The denial/failure path wrote its audit row and performed no
		// mutation, so commit the audit instead of discarding it.
		if _, commitErr := conn.ExecContext(ctx, "COMMIT"); commitErr != nil {
			return fmt.Errorf("commit admin audit: %w", commitErr)
		}
		committed = true
		return audited.err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return fmt.Errorf("commit admin transaction: %w", err)
	}
	committed = true
	return nil
}

func (s *Store) readTx(ctx context.Context, fn func(*sql.Conn) error) error {
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return fmt.Errorf("acquire admin connection: %w", err)
	}
	defer conn.Close()
	if _, err := conn.ExecContext(ctx, "BEGIN"); err != nil {
		return fmt.Errorf("begin admin read: %w", err)
	}
	defer func() { _, _ = conn.ExecContext(context.Background(), "ROLLBACK") }()
	return fn(conn)
}

type queryer interface {
	QueryRowContext(ctx context.Context, query string, args ...any) *sql.Row
	QueryContext(ctx context.Context, query string, args ...any) (*sql.Rows, error)
	ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error)
}

func normalizeEmail(value string) (string, error) {
	email := strings.ToLower(strings.TrimSpace(value))
	if len(email) <= 2 || !strings.Contains(email, "@") || strings.HasPrefix(email, "@") ||
		strings.HasSuffix(email, "@") || strings.ContainsAny(email, " \t\r\n") {
		return "", fmt.Errorf("invalid administrator/account email %q", value)
	}
	return email, nil
}

func normalizeRole(value string) (string, error) {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "", RoleOperator:
		return RoleOperator, nil
	case RoleOwner:
		return RoleOwner, nil
	default:
		return "", fmt.Errorf("unknown role %q (want owner or operator)", value)
	}
}
