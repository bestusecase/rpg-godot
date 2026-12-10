// Package character implements the living-character roster: create, list,
// select, and delete up to three characters per account.
//
// The package owns character policy. HTTP handlers only authenticate the
// account, parse transport input, and map errors. Names are validated here,
// stored with a case-folded companion value for uniqueness, and a deletion
// writes an audit row in the same transaction that removes the character. A
// deletion never writes to the public dead archive; character death is a
// separate game event.
package character

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
	"github.com/bestusecase/rpg-godot/services/auth/internal/ratelimit"
)

const (
	// MaxCharacters is the number of living characters one account may own.
	MaxCharacters = 3
	// ArchiveLimit is the global number of dead-archive records retained.
	ArchiveLimit = 50
	// MinNameLength is the shortest allowed name, counted in characters.
	MinNameLength = 3
	// MaxNameLength is the longest allowed name, counted in characters.
	MaxNameLength = 16

	// timestampLayout matches SQLite's strftime('%Y-%m-%dT%H:%M:%fZ') output.
	timestampLayout = "2006-01-02T15:04:05.000Z"

	mutationWindow      = 15 * time.Minute
	mutationsPerAccount = 30
)

var (
	// ErrInvalidName means the name is outside the allowed length or alphabet.
	ErrInvalidName = errors.New("character name is invalid")
	// ErrInvalidBodyColor means the body colour is not a supported value.
	ErrInvalidBodyColor = errors.New("character body colour is invalid")
	// ErrDuplicateName means another character already uses the name, ignoring
	// case.
	ErrDuplicateName = errors.New("character name is already in use")
	// ErrLimitReached means the account already owns three living characters.
	ErrLimitReached = errors.New("account already has three living characters")
	// ErrNotFound means the character does not exist or belongs to another
	// account. The two cases are deliberately indistinguishable.
	ErrNotFound = errors.New("character not found")
	// ErrNameMismatch means the typed confirmation name does not match.
	ErrNameMismatch = errors.New("typed character name does not match")
	// ErrRateLimited is wrapped by RateLimitError.
	ErrRateLimited = errors.New("rate limit exceeded")
)

// RateLimitError reports how long remains in the mutation window.
type RateLimitError struct {
	RetryAfter time.Duration
}

// Error implements error.
func (e *RateLimitError) Error() string {
	return "too many character changes; try again later"
}

// Unwrap lets callers match ErrRateLimited.
func (e *RateLimitError) Unwrap() error { return ErrRateLimited }

// Character is one living character owned by an account.
type Character struct {
	ID        int64
	Name      string
	BodyColor string
	CreatedAt time.Time
}

// Roster is an account's characters plus its saved selection.
type Roster struct {
	Characters []Character
	SelectedID int64
	Limit      int
}

// DeadCharacter is one public dead-archive record. The archive deliberately
// carries no account, character id, cause, killer, or location, so every player
// can read it.
type DeadCharacter struct {
	Name   string
	DiedAt time.Time
}

// Options constructs a Service.
type Options struct {
	DB     *database.DB
	Clock  clock.Clock
	Logger *slog.Logger
}

// Service implements the character roster operations. It is safe for
// concurrent use.
type Service struct {
	db     *database.DB
	clock  clock.Clock
	logger *slog.Logger
	mutate *ratelimit.Limiter
}

// New validates options and builds the character service.
func New(options Options) (*Service, error) {
	if options.DB == nil {
		return nil, errors.New("character service requires a database")
	}
	if options.Clock == nil {
		return nil, errors.New("character service requires a clock")
	}
	logger := options.Logger
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}
	return &Service{
		db:     options.DB,
		clock:  options.Clock,
		logger: logger,
		mutate: ratelimit.New(options.Clock, mutationsPerAccount, mutationWindow),
	}, nil
}

// List returns the account's living characters in creation order and the
// account's saved selection, if any.
func (s *Service) List(ctx context.Context, accountID int64) (Roster, error) {
	roster := Roster{Characters: []Character{}, Limit: MaxCharacters}

	var selected int64
	err := s.db.QueryRowContext(ctx,
		`SELECT character_id FROM character_selections WHERE account_id = ?`,
		accountID,
	).Scan(&selected)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		// No saved selection.
	case err != nil:
		return Roster{}, fmt.Errorf("read character selection: %w", err)
	default:
		roster.SelectedID = selected
	}

	rows, err := s.db.QueryContext(ctx, `
		SELECT id, name, body_color, created_at
		FROM living_characters
		WHERE account_id = ?
		ORDER BY created_at ASC, id ASC`,
		accountID,
	)
	if err != nil {
		return Roster{}, fmt.Errorf("list living characters: %w", err)
	}
	defer rows.Close()

	for rows.Next() {
		character := Character{}
		var createdAt string
		if err := rows.Scan(&character.ID, &character.Name, &character.BodyColor, &createdAt); err != nil {
			return Roster{}, fmt.Errorf("read living character: %w", err)
		}
		created, err := parseTimestamp(createdAt)
		if err != nil {
			return Roster{}, fmt.Errorf("parse character creation time: %w", err)
		}
		character.CreatedAt = created
		roster.Characters = append(roster.Characters, character)
	}
	if err := rows.Err(); err != nil {
		return Roster{}, fmt.Errorf("list living characters: %w", err)
	}
	return roster, nil
}

// Archive returns the public dead archive, newest death first. It exposes only
// the display name and death time. The schema trigger keeps the table at
// ArchiveLimit rows, so the query needs no account filter or extra retention
// logic.
func (s *Service) Archive(ctx context.Context) ([]DeadCharacter, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT name, died_at
		FROM dead_characters
		ORDER BY died_at DESC, id DESC
		LIMIT ?`,
		ArchiveLimit,
	)
	if err != nil {
		return nil, fmt.Errorf("list dead characters: %w", err)
	}
	defer rows.Close()

	archive := make([]DeadCharacter, 0, ArchiveLimit)
	for rows.Next() {
		var (
			entry  DeadCharacter
			diedAt string
		)
		if err := rows.Scan(&entry.Name, &diedAt); err != nil {
			return nil, fmt.Errorf("read dead character: %w", err)
		}
		parsed, err := parseTimestamp(diedAt)
		if err != nil {
			return nil, fmt.Errorf("parse character death time: %w", err)
		}
		entry.DiedAt = parsed
		archive = append(archive, entry)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("list dead characters: %w", err)
	}
	return archive, nil
}

// Create validates and adds a living character. The first character for an
// account becomes the saved selection; later creations never steal it. A
// fourth living character returns ErrLimitReached.
func (s *Service) Create(ctx context.Context, accountID int64, name, bodyColor string) (Character, error) {
	if err := s.allowMutation(accountID); err != nil {
		return Character{}, err
	}
	displayName, normalizedName, err := ValidateName(name)
	if err != nil {
		return Character{}, err
	}
	colour, err := ValidateBodyColor(bodyColor)
	if err != nil {
		return Character{}, err
	}

	now := s.clock.Now()
	nowText := timestamp(now)

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return Character{}, fmt.Errorf("begin character creation: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	result, err := tx.ExecContext(ctx, `
		INSERT INTO living_characters
			(account_id, name, name_normalized, body_color, created_at, updated_at)
		VALUES (?, ?, ?, ?, ?, ?)`,
		accountID, displayName, normalizedName, colour, nowText, nowText,
	)
	if err != nil {
		return Character{}, mapWriteError("create character", err)
	}
	characterID, err := result.LastInsertId()
	if err != nil {
		return Character{}, fmt.Errorf("read character id: %w", err)
	}

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO character_selections (account_id, character_id, selected_at)
		VALUES (?, ?, ?)
		ON CONFLICT(account_id) DO NOTHING`,
		accountID, characterID, nowText,
	); err != nil {
		return Character{}, fmt.Errorf("select new character: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return Character{}, fmt.Errorf("commit character creation: %w", err)
	}

	return Character{
		ID:        characterID,
		Name:      displayName,
		BodyColor: colour,
		CreatedAt: now.UTC().Truncate(time.Millisecond),
	}, nil
}

// Select saves the account's chosen character. A character that does not exist
// or belongs to another account returns ErrNotFound.
func (s *Service) Select(ctx context.Context, accountID, characterID int64) (Character, error) {
	if err := s.allowMutation(accountID); err != nil {
		return Character{}, err
	}
	character, err := s.load(ctx, accountID, characterID)
	if err != nil {
		return Character{}, err
	}

	nowText := timestamp(s.clock.Now())
	if _, err := s.db.ExecContext(ctx, `
		INSERT INTO character_selections (account_id, character_id, selected_at)
		VALUES (?, ?, ?)
		ON CONFLICT(account_id) DO UPDATE
		SET character_id = excluded.character_id, selected_at = excluded.selected_at`,
		accountID, character.ID, nowText,
	); err != nil {
		return Character{}, fmt.Errorf("save character selection: %w", err)
	}
	return character, nil
}

// Delete removes a living character after the caller types its name. The
// comparison ignores case and surrounding whitespace so the player does not
// have to reproduce typographic case exactly, but the name must still be typed.
//
// Deletion frees the account slot, removes the saved selection through the
// schema cascade, and writes an audit row in the same transaction. It never
// writes a dead_characters archive record.
func (s *Service) Delete(ctx context.Context, accountID, characterID int64, typedName string) (Character, error) {
	if err := s.allowMutation(accountID); err != nil {
		return Character{}, err
	}
	character, err := s.load(ctx, accountID, characterID)
	if err != nil {
		return Character{}, err
	}
	if NormalizeName(typedName) != NormalizeName(character.Name) || strings.TrimSpace(typedName) == "" {
		return Character{}, ErrNameMismatch
	}

	nowText := timestamp(s.clock.Now())
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return Character{}, fmt.Errorf("begin character deletion: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	result, err := tx.ExecContext(ctx, `
		DELETE FROM living_characters
		WHERE id = ? AND account_id = ?`,
		character.ID, accountID,
	)
	if err != nil {
		return Character{}, fmt.Errorf("delete character: %w", err)
	}
	removed, err := result.RowsAffected()
	if err != nil {
		return Character{}, fmt.Errorf("delete character: %w", err)
	}
	if removed != 1 {
		return Character{}, ErrNotFound
	}

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO character_audit_log
			(account_id, character_id, character_name, action, occurred_at)
		VALUES (?, ?, ?, 'delete', ?)`,
		accountID, character.ID, character.Name, nowText,
	); err != nil {
		return Character{}, fmt.Errorf("record character deletion: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return Character{}, fmt.Errorf("commit character deletion: %w", err)
	}

	// The character name is public archive material, not a secret. Logging the
	// account and id makes the deletion traceable next to the audit row.
	s.logger.Info("character deleted",
		"account_id", accountID,
		"character_id", character.ID,
		"name", character.Name,
	)
	return character, nil
}

func (s *Service) load(ctx context.Context, accountID, characterID int64) (Character, error) {
	if characterID <= 0 {
		return Character{}, ErrNotFound
	}
	var (
		character Character
		createdAt string
	)
	err := s.db.QueryRowContext(ctx, `
		SELECT id, name, body_color, created_at
		FROM living_characters
		WHERE id = ? AND account_id = ?`,
		characterID, accountID,
	).Scan(&character.ID, &character.Name, &character.BodyColor, &createdAt)
	if errors.Is(err, sql.ErrNoRows) {
		return Character{}, ErrNotFound
	}
	if err != nil {
		return Character{}, fmt.Errorf("read character: %w", err)
	}
	created, err := parseTimestamp(createdAt)
	if err != nil {
		return Character{}, fmt.Errorf("parse character creation time: %w", err)
	}
	character.CreatedAt = created
	return character, nil
}

func (s *Service) allowMutation(accountID int64) error {
	if ok, retryAfter := s.mutate.Allow(accountKey(accountID)); !ok {
		return &RateLimitError{RetryAfter: retryAfter}
	}
	return nil
}

// mapWriteError maps schema backstops to friendly errors. The trigger and the
// unique index enforce the same rules as the service, so a race still produces
// a clear response instead of a generic failure.
func mapWriteError(operation string, err error) error {
	message := err.Error()
	switch {
	case strings.Contains(message, "account already has three living characters"):
		return ErrLimitReached
	case strings.Contains(message, "UNIQUE constraint failed: living_characters.name"):
		return ErrDuplicateName
	case strings.Contains(message, "UNIQUE constraint failed: living_characters.name_normalized"):
		return ErrDuplicateName
	}
	return fmt.Errorf("%s: %w", operation, err)
}

func accountKey(accountID int64) string {
	return fmt.Sprintf("account:%d", accountID)
}

func timestamp(t time.Time) string {
	return t.UTC().Format(timestampLayout)
}

func parseTimestamp(value string) (time.Time, error) {
	for _, layout := range []string{timestampLayout, time.RFC3339Nano, time.RFC3339} {
		if parsed, err := time.Parse(layout, value); err == nil {
			return parsed, nil
		}
	}
	return time.Time{}, fmt.Errorf("unrecognized timestamp %q", value)
}
