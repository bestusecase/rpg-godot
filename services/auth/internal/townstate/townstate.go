// Package townstate owns the durable town timeline: the authored enemy roster,
// each placed enemy's alive/health state, and the absolute clear/respawn
// deadline.
//
// The dedicated game server is the gameplay authority, but this service is the
// only writer of the auth database. The town timeline therefore travels through
// the same loopback HTTP seam as character state and is stored in the existing
// world_state key/value table. One row is one versioned JSON document, written
// in a single transaction, so a restart can never observe a deadline from one
// save and a roster from another.
//
// The service validates the document shape and bounds but deliberately does not
// reinterpret the timeline. Deadlines are absolute Unix-epoch milliseconds;
// whether a deadline has already elapsed is decided by the game server against
// its ServerClock.
package townstate

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"regexp"

	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
)

const (
	// StateKey is the world_state row that holds the town timeline.
	StateKey = "town_timeline"
	// StateVersion is the only town snapshot version this service stores.
	StateVersion = 1
	// PhaseActive is the normal running town.
	PhaseActive = "active"
	// PhaseCountdown is the cleared-town respawn window.
	PhaseCountdown = "countdown"

	// MaxEnemySlots bounds a persisted authored roster.
	MaxEnemySlots = 256
	// MaxHealth bounds a stored enemy health value.
	MaxHealth = 1_000_000_000.0
	// MaxTimestampMS bounds the absolute respawn deadline.
	MaxTimestampMS = 1_000_000_000_000_000
)

var (
	// ErrInvalidState means a supplied timeline is malformed or out of range.
	ErrInvalidState = errors.New("town state is invalid")
	// ErrUnsupportedVersion means the game server speaks a newer snapshot.
	ErrUnsupportedVersion = errors.New("town state version is unsupported")
)

var stableIDPattern = regexp.MustCompile(`^[a-z][a-z0-9_]{0,63}$`)

// EnemySlot is one authored roster slot. Slot is the stable roster index, never
// a node identity. Actor IDs and live positions are runtime values and are not
// persisted: a restarted server respawns the roster at safe posts and issues
// fresh actor identities.
type EnemySlot struct {
	Slot      int        `json:"slot"`
	ContentID string     `json:"content_id"`
	Post      [3]float64 `json:"post"`
	Alive     bool       `json:"alive"`
	Health    float64    `json:"health"`
}

// State is the versioned town timeline stored in world_state.
type State struct {
	Version     int         `json:"version"`
	Phase       string      `json:"phase"`
	RespawnAtMS int64       `json:"respawn_at_ms"`
	Enemies     []EnemySlot `json:"enemies"`
}

// Options constructs a Service.
type Options struct {
	DB    *database.DB
	Clock clock.Clock
}

// Service reads and writes the durable town timeline. It is safe for
// concurrent use.
type Service struct {
	db    *database.DB
	clock clock.Clock
}

// New validates options and builds the town-state service.
func New(options Options) (*Service, error) {
	if options.DB == nil {
		return nil, errors.New("town state service requires a database")
	}
	if options.Clock == nil {
		return nil, errors.New("town state service requires a clock")
	}
	return &Service{db: options.DB, clock: options.Clock}, nil
}

// Load returns the stored timeline. found is false when the database has no
// town row yet, which is the first-run case.
func (s *Service) Load(ctx context.Context) (State, bool, error) {
	var raw string
	err := s.db.QueryRowContext(ctx,
		`SELECT value FROM world_state WHERE key = ?`, StateKey,
	).Scan(&raw)
	if errors.Is(err, sql.ErrNoRows) {
		return State{}, false, nil
	}
	if err != nil {
		return State{}, false, fmt.Errorf("read town state: %w", err)
	}

	var state State
	if err := json.Unmarshal([]byte(raw), &state); err != nil {
		return State{}, false, fmt.Errorf("decode town state: %w", err)
	}
	if err := Validate(state); err != nil {
		return State{}, false, err
	}
	return state, true, nil
}

// Save writes the entire timeline in one transaction. The deadline and every
// roster slot either commit together or not at all.
func (s *Service) Save(ctx context.Context, state State) error {
	if err := Validate(state); err != nil {
		return err
	}
	payload, err := json.Marshal(state)
	if err != nil {
		return fmt.Errorf("encode town state: %w", err)
	}
	nowText := s.clock.Now().UTC().Format("2006-01-02T15:04:05.000Z")

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin town save: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO world_state (key, value, updated_at)
		VALUES (?, ?, ?)
		ON CONFLICT(key) DO UPDATE SET
			value = excluded.value,
			updated_at = excluded.updated_at`,
		StateKey, string(payload), nowText,
	); err != nil {
		return fmt.Errorf("write town state: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("commit town save: %w", err)
	}
	return nil
}

// Validate rejects malformed timelines before they reach the database. Unknown
// JSON fields are ignored by the typed decode, so the game server cannot smuggle
// transient runtime values into persistence.
func Validate(state State) error {
	if state.Version != StateVersion {
		return fmt.Errorf("%w: version %d", ErrUnsupportedVersion, state.Version)
	}
	switch state.Phase {
	case PhaseActive:
		if state.RespawnAtMS != 0 {
			return fmt.Errorf("%w: active phase has a deadline", ErrInvalidState)
		}
	case PhaseCountdown:
		if state.RespawnAtMS <= 0 || state.RespawnAtMS > MaxTimestampMS {
			return fmt.Errorf("%w: countdown deadline", ErrInvalidState)
		}
	default:
		return fmt.Errorf("%w: phase %q", ErrInvalidState, state.Phase)
	}
	if len(state.Enemies) > MaxEnemySlots {
		return fmt.Errorf("%w: too many enemy slots", ErrInvalidState)
	}

	seen := make(map[int]struct{}, len(state.Enemies))
	for _, slot := range state.Enemies {
		if slot.Slot < 0 || slot.Slot >= MaxEnemySlots {
			return fmt.Errorf("%w: enemy slot index", ErrInvalidState)
		}
		if _, duplicate := seen[slot.Slot]; duplicate {
			return fmt.Errorf("%w: duplicate enemy slot %d", ErrInvalidState, slot.Slot)
		}
		seen[slot.Slot] = struct{}{}
		if !stableIDPattern.MatchString(slot.ContentID) {
			return fmt.Errorf("%w: enemy content id", ErrInvalidState)
		}
		for _, component := range slot.Post {
			if math.IsNaN(component) || math.IsInf(component, 0) || math.Abs(component) > 1e9 {
				return fmt.Errorf("%w: enemy post", ErrInvalidState)
			}
		}
		if math.IsNaN(slot.Health) || math.IsInf(slot.Health, 0) ||
			slot.Health < 0 || slot.Health > MaxHealth {
			return fmt.Errorf("%w: enemy health", ErrInvalidState)
		}
		if slot.Alive && slot.Health <= 0 {
			return fmt.Errorf("%w: a living enemy needs positive health", ErrInvalidState)
		}
		if !slot.Alive && slot.Health != 0 {
			return fmt.Errorf("%w: a dead enemy must have zero health", ErrInvalidState)
		}
	}
	return nil
}
