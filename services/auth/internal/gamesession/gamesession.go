// Package gamesession owns authenticated character entry and durable gameplay
// state for the dedicated game server.
//
// The game server never touches the auth database directly. It presents a
// single-use game handoff token to Enter, receives an opaque run token scoped to
// one account, and uses that run token for save, switch, and leave. Enter is the
// point where the one-online-character rule is enforced: active_game_characters
// has one row per account, so a second entry is rejected until the first lease
// is cleanly released or expires.
//
// Only durable gameplay state is stored: health, position, the equipped weapon
// stable ID, absolute skill cooldown deadlines, dodge timing, the last combat
// time used for offline regeneration, and lifetime metadata. Combo counters,
// animation phases, input buffers, velocity, and other transient presentation
// state are intentionally not represented here. Unknown state keys supplied by
// the game server are ignored instead of being stored.
package gamesession

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"regexp"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
)

const (
	// ProtocolVersion is the gameplay protocol this service may accept. A game
	// server validates the network protocol first and passes it here so an
	// incompatible build cannot attach a character even if it reached Enter.
	ProtocolVersion = 1
	// LeaseTTL bounds how long an online character survives a crashed game
	// server. Every save renews the lease.
	LeaseTTL = 2 * time.Minute

	// MaxDodgeCharges is the largest believable stored dodge charge count.
	MaxDodgeCharges = 64
	// MaxHealth bounds a stored health value so corrupt input cannot poison a
	// later spawn.
	MaxHealth = 1_000_000_000.0
	// MaxPlayedSeconds bounds lifetime playtime.
	MaxPlayedSeconds = 1_000_000_000.0
	// MaxTimestampMS bounds milestone timestamps to a plausible epoch range.
	MaxTimestampMS = 1_000_000_000_000_000
	// MaxDeaths bounds lifetime deaths.
	MaxDeaths = 1_000_000_000

	// timestampLayout matches SQLite's strftime('%Y-%m-%dT%H:%M:%fZ') output.
	timestampLayout = "2006-01-02T15:04:05.000Z"
)

var (
	// ErrInvalidRunToken means the presented run token is unknown, expired, or
	// already released.
	ErrInvalidRunToken = errors.New("game run token is invalid or expired")
	// ErrCharacterNotFound means the character does not exist, belongs to
	// another account, or was deleted.
	ErrCharacterNotFound = errors.New("character not found")
	// ErrNoSelectedCharacter means the account has no saved selection and did
	// not name a character.
	ErrNoSelectedCharacter = errors.New("account has no selected character")
	// ErrCharacterOnline means another live character is already online for
	// this account.
	ErrCharacterOnline = errors.New("another character for this account is already online")
	// ErrIncompatibleProtocol means the game server speaks a protocol this
	// service cannot persist.
	ErrIncompatibleProtocol = errors.New("game protocol is incompatible")
	// ErrInvalidState means a supplied state field is malformed or out of range.
	ErrInvalidState = errors.New("character state is invalid")
)

var stableIDPattern = regexp.MustCompile(`^[a-z][a-z0-9_]{0,63}$`)

// State is the durable gameplay state of one character. JSON keys are the wire
// contract with the game server; see docs/NETWORKING.md.
type State struct {
	Health            float64          `json:"health"`
	Position          [3]float64       `json:"position"`
	EquippedWeaponID  string           `json:"equipped_weapon_id"`
	SkillCooldowns    map[string]int64 `json:"skill_cooldowns"`
	DodgeCharges      int              `json:"dodge_charges"`
	DodgeRechargeAtMS int64            `json:"dodge_recharge_at_ms"`
	DodgeCooldownAtMS int64            `json:"dodge_cooldown_at_ms"`
	LastCombatAtMS    int64            `json:"last_combat_at_ms"`
	Deaths            int64            `json:"deaths"`
	PlayedSeconds     float64          `json:"played_seconds"`
}

// Character is one living character plus its durable state.
type Character struct {
	ID        int64
	Name      string
	BodyColor string
	CreatedAt time.Time
	State     State
}

// ArchivedCharacter is the public result of a permanent death. The archive
// intentionally exposes only the display name and death time.
type ArchivedCharacter struct {
	Name   string
	DiedAt time.Time
}

// Session is the result of a successful character entry. Token is an opaque run
// token; only its hash is stored. ExpiresAt is the current lease deadline.
type Session struct {
	Token     string
	ExpiresAt time.Time
	AccountID int64
	Character Character
}

// EnterRequest authenticates one character entry.
type EnterRequest struct {
	AccountID   int64
	SessionID   int64
	CharacterID int64
	Protocol    int
	ServerID    string
}

// Options constructs a Service.
type Options struct {
	DB     *database.DB
	Clock  clock.Clock
	Logger *slog.Logger
	// LeaseTTL overrides the online-character lease. Zero uses LeaseTTL.
	LeaseTTL time.Duration
}

// Service implements authenticated entry and transactional state persistence.
// It is safe for concurrent use.
type Service struct {
	db       *database.DB
	clock    clock.Clock
	logger   *slog.Logger
	leaseTTL time.Duration
}

// New validates options and builds the game-session service.
func New(options Options) (*Service, error) {
	if options.DB == nil {
		return nil, errors.New("game session service requires a database")
	}
	if options.Clock == nil {
		return nil, errors.New("game session service requires a clock")
	}
	logger := options.Logger
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}
	ttl := options.LeaseTTL
	if ttl <= 0 {
		ttl = LeaseTTL
	}
	return &Service{db: options.DB, clock: options.Clock, logger: logger, leaseTTL: ttl}, nil
}

// Enter attaches one character for an already-authenticated account. The caller
// consumes the single-use game handoff token first, so an invalid or expired
// token is rejected before this method runs and no character row is touched.
//
// A second live character for the same account returns ErrCharacterOnline. An
// expired lease is replaced so a crashed server cannot lock a player out
// forever. A character ID of zero selects the account's saved selection.
func (s *Service) Enter(ctx context.Context, request EnterRequest) (Session, error) {
	if request.Protocol != ProtocolVersion {
		return Session{}, ErrIncompatibleProtocol
	}
	if request.AccountID <= 0 || request.SessionID <= 0 {
		return Session{}, ErrCharacterNotFound
	}

	now := s.clock.Now().UTC()
	nowText := timestamp(now)
	expiresAt := now.Add(s.leaseTTL)

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return Session{}, fmt.Errorf("begin character entry: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	characterID := request.CharacterID
	if characterID <= 0 {
		err = tx.QueryRowContext(ctx, `
			SELECT s.character_id
			FROM character_selections AS s
			JOIN living_characters AS c ON c.id = s.character_id
			WHERE s.account_id = ? AND c.account_id = ?`,
			request.AccountID, request.AccountID,
		).Scan(&characterID)
		switch {
		case errors.Is(err, sql.ErrNoRows):
			return Session{}, ErrNoSelectedCharacter
		case err != nil:
			return Session{}, fmt.Errorf("read selected character: %w", err)
		}
	}

	if exists, expired, err := activeLease(ctx, tx, request.AccountID, nowText); err != nil {
		return Session{}, err
	} else if exists && !expired {
		return Session{}, ErrCharacterOnline
	} else if exists {
		if _, err := tx.ExecContext(ctx,
			`DELETE FROM active_game_characters WHERE account_id = ?`, request.AccountID,
		); err != nil {
			return Session{}, fmt.Errorf("release expired character lease: %w", err)
		}
	}

	character, err := loadCharacter(ctx, tx, request.AccountID, characterID)
	if err != nil {
		return Session{}, err
	}

	rawToken, err := newToken()
	if err != nil {
		return Session{}, err
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO active_game_characters
			(account_id, character_id, session_id, run_token_hash, server_id,
			 protocol, entered_at, renewed_at, expires_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		request.AccountID, character.ID, request.SessionID, hashToken(rawToken),
		request.ServerID, request.Protocol, nowText, nowText, timestamp(expiresAt),
	); err != nil {
		return Session{}, mapWriteError("attach online character", err)
	}

	if _, err := tx.ExecContext(ctx, `
		UPDATE living_characters
		SET last_played_at = ?, updated_at = ?
		WHERE id = ? AND account_id = ?`,
		nowText, nowText, character.ID, request.AccountID,
	); err != nil {
		return Session{}, fmt.Errorf("record character entry: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return Session{}, fmt.Errorf("commit character entry: %w", err)
	}

	s.logger.Info("character entered",
		"account_id", request.AccountID,
		"character_id", character.ID,
		"server_id", request.ServerID,
	)
	return Session{
		Token:     rawToken,
		ExpiresAt: expiresAt.Truncate(time.Millisecond),
		AccountID: request.AccountID,
		Character: character,
	}, nil
}

// Save transactionally writes durable state and renews the lease. The returned
// character is the post-write row, so the game server can keep an accurate
// lifetime baseline.
func (s *Service) Save(ctx context.Context, runToken string, state State) (Character, error) {
	if err := ValidateState(state); err != nil {
		return Character{}, err
	}
	return s.persist(ctx, runToken, state, false)
}

// Leave saves the final state and releases the online lease in one transaction.
func (s *Service) Leave(ctx context.Context, runToken string, state State) (Character, error) {
	if err := ValidateState(state); err != nil {
		return Character{}, err
	}
	return s.persist(ctx, runToken, state, true)
}

// Die permanently removes the online character and inserts exactly one public
// dead-archive record in one transaction. The active lease disappears through
// the character foreign-key cascade, so the account slot is free immediately.
//
// characterID is the identity the game server had attached. It is used only to
// make a retried death idempotent after the first transaction committed and
// consumed the run token: the public archive already holds the receipt. A
// retry with an unknown character id still fails authentication, so a caller
// cannot archive a living character by guessing.
func (s *Service) Die(
	ctx context.Context,
	runToken string,
	characterID int64,
) (ArchivedCharacter, error) {
	now := s.clock.Now().UTC()
	nowText := timestamp(now)

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return ArchivedCharacter{}, fmt.Errorf("begin character death: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	lease, err := loadLease(ctx, tx, runToken, nowText)
	if errors.Is(err, ErrInvalidRunToken) {
		// A lost response is retried after the first death consumed the token.
		// The archive row is the durable receipt; return it instead of
		// inserting a duplicate or surfacing a spurious auth failure.
		if characterID > 0 {
			archived, lookupErr := archivedCharacter(ctx, tx, characterID)
			switch {
			case lookupErr == nil:
				return archived, nil
			case !errors.Is(lookupErr, ErrCharacterNotFound):
				return ArchivedCharacter{}, lookupErr
			}
		}
		return ArchivedCharacter{}, ErrInvalidRunToken
	}
	if err != nil {
		return ArchivedCharacter{}, err
	}

	var name string
	err = tx.QueryRowContext(ctx, `
		SELECT name
		FROM living_characters
		WHERE id = ? AND account_id = ?`,
		lease.CharacterID, lease.AccountID,
	).Scan(&name)
	if errors.Is(err, sql.ErrNoRows) {
		return ArchivedCharacter{}, ErrCharacterNotFound
	}
	if err != nil {
		return ArchivedCharacter{}, fmt.Errorf("read dying character: %w", err)
	}

	result, err := tx.ExecContext(ctx, `
		DELETE FROM living_characters
		WHERE id = ? AND account_id = ?`,
		lease.CharacterID, lease.AccountID,
	)
	if err != nil {
		return ArchivedCharacter{}, fmt.Errorf("remove dead character: %w", err)
	}
	removed, err := result.RowsAffected()
	if err != nil {
		return ArchivedCharacter{}, fmt.Errorf("read removed character count: %w", err)
	}
	if removed != 1 {
		return ArchivedCharacter{}, ErrCharacterNotFound
	}

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO dead_characters (name, died_at, character_id)
		VALUES (?, ?, ?)`,
		name, nowText, lease.CharacterID,
	); err != nil {
		return ArchivedCharacter{}, fmt.Errorf("archive dead character: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return ArchivedCharacter{}, fmt.Errorf("commit character death: %w", err)
	}

	s.logger.Info("character died",
		"account_id", lease.AccountID,
		"character_id", lease.CharacterID,
		"name", name,
	)
	return ArchivedCharacter{
		Name:   name,
		DiedAt: now.Truncate(time.Millisecond),
	}, nil
}

func archivedCharacter(
	ctx context.Context, tx *sql.Tx, characterID int64,
) (ArchivedCharacter, error) {
	var (
		archived ArchivedCharacter
		diedAt   string
	)
	err := tx.QueryRowContext(ctx, `
		SELECT name, died_at
		FROM dead_characters
		WHERE character_id = ?`,
		characterID,
	).Scan(&archived.Name, &diedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return ArchivedCharacter{}, ErrCharacterNotFound
	}
	if err != nil {
		return ArchivedCharacter{}, fmt.Errorf("read archived character: %w", err)
	}
	parsed, err := parseTimestamp(diedAt)
	if err != nil {
		return ArchivedCharacter{}, fmt.Errorf("parse archived death time: %w", err)
	}
	archived.DiedAt = parsed
	return archived, nil
}

// Switch saves the outgoing character and attaches the selected one in a single
// transaction. Either both changes commit or neither does, so a failed switch
// never leaves the outgoing body unsaved or the account pointing at a character
// that was not attached.
func (s *Service) Switch(
	ctx context.Context,
	runToken string,
	targetCharacterID int64,
	outgoing State,
) (Character, error) {
	if err := ValidateState(outgoing); err != nil {
		return Character{}, err
	}

	now := s.clock.Now().UTC()
	nowText := timestamp(now)
	expiresAt := now.Add(s.leaseTTL)

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return Character{}, fmt.Errorf("begin character switch: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	lease, err := loadLease(ctx, tx, runToken, nowText)
	if err != nil {
		return Character{}, err
	}

	if targetCharacterID <= 0 || targetCharacterID == lease.CharacterID {
		// A no-op switch still persists the outgoing state and renews.
		if err := saveTx(ctx, tx, lease.AccountID, lease.CharacterID, outgoing, nowText); err != nil {
			return Character{}, err
		}
		if err := renewTx(ctx, tx, lease.AccountID, lease.CharacterID, nowText, timestamp(expiresAt)); err != nil {
			return Character{}, err
		}
		character, err := loadCharacter(ctx, tx, lease.AccountID, lease.CharacterID)
		if err != nil {
			return Character{}, err
		}
		if err := tx.Commit(); err != nil {
			return Character{}, fmt.Errorf("commit character switch: %w", err)
		}
		return character, nil
	}

	incoming, err := loadCharacter(ctx, tx, lease.AccountID, targetCharacterID)
	if err != nil {
		return Character{}, err
	}

	// Save the outgoing character before the active row points at the incoming
	// one. Both statements share this transaction.
	if err := saveTx(ctx, tx, lease.AccountID, lease.CharacterID, outgoing, nowText); err != nil {
		return Character{}, err
	}
	if err := renewTx(ctx, tx, lease.AccountID, targetCharacterID, nowText, timestamp(expiresAt)); err != nil {
		return Character{}, err
	}
	if err := tx.Commit(); err != nil {
		return Character{}, fmt.Errorf("commit character switch: %w", err)
	}

	s.logger.Info("character switched",
		"account_id", lease.AccountID,
		"from_character_id", lease.CharacterID,
		"to_character_id", incoming.ID,
	)
	return incoming, nil
}

func (s *Service) persist(
	ctx context.Context,
	runToken string,
	state State,
	release bool,
) (Character, error) {
	now := s.clock.Now().UTC()
	nowText := timestamp(now)
	expiresAt := timestamp(now.Add(s.leaseTTL))

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return Character{}, fmt.Errorf("begin character save: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	lease, err := loadLease(ctx, tx, runToken, nowText)
	if err != nil {
		return Character{}, err
	}
	if err := saveTx(ctx, tx, lease.AccountID, lease.CharacterID, state, nowText); err != nil {
		return Character{}, err
	}
	if release {
		if _, err := tx.ExecContext(ctx,
			`DELETE FROM active_game_characters WHERE account_id = ? AND run_token_hash = ?`,
			lease.AccountID, hashToken(runToken),
		); err != nil {
			return Character{}, fmt.Errorf("release character lease: %w", err)
		}
	} else if err := renewTx(ctx, tx, lease.AccountID, lease.CharacterID, nowText, expiresAt); err != nil {
		return Character{}, err
	}

	character, err := loadCharacter(ctx, tx, lease.AccountID, lease.CharacterID)
	if err != nil {
		return Character{}, err
	}
	if err := tx.Commit(); err != nil {
		return Character{}, fmt.Errorf("commit character save: %w", err)
	}
	return character, nil
}

type lease struct {
	AccountID   int64
	CharacterID int64
	SessionID   int64
}

func loadLease(ctx context.Context, tx *sql.Tx, runToken, nowText string) (lease, error) {
	runToken = strings.TrimSpace(runToken)
	if runToken == "" {
		return lease{}, ErrInvalidRunToken
	}
	var value lease
	err := tx.QueryRowContext(ctx, `
		SELECT account_id, character_id, session_id
		FROM active_game_characters
		WHERE run_token_hash = ? AND expires_at > ?`,
		hashToken(runToken), nowText,
	).Scan(&value.AccountID, &value.CharacterID, &value.SessionID)
	if errors.Is(err, sql.ErrNoRows) {
		return lease{}, ErrInvalidRunToken
	}
	if err != nil {
		return lease{}, fmt.Errorf("read character lease: %w", err)
	}
	return value, nil
}

func activeLease(ctx context.Context, tx *sql.Tx, accountID int64, nowText string) (bool, bool, error) {
	var expiresAt string
	err := tx.QueryRowContext(ctx,
		`SELECT expires_at FROM active_game_characters WHERE account_id = ?`,
		accountID,
	).Scan(&expiresAt)
	if errors.Is(err, sql.ErrNoRows) {
		return false, false, nil
	}
	if err != nil {
		return false, false, fmt.Errorf("read active character lease: %w", err)
	}
	return true, expiresAt <= nowText, nil
}

func saveTx(
	ctx context.Context,
	tx *sql.Tx,
	accountID, characterID int64,
	state State,
	nowText string,
) error {
	cooldowns, err := json.Marshal(state.SkillCooldowns)
	if err != nil {
		return ErrInvalidState
	}
	result, err := tx.ExecContext(ctx, `
		UPDATE living_characters
		SET health = ?, position_x = ?, position_y = ?, position_z = ?,
		    equipped_weapon_id = ?, cooldowns_json = ?, dodge_charges = ?,
		    dodge_recharge_at_ms = ?, dodge_cooldown_at_ms = ?,
		    last_combat_at_ms = ?, deaths = ?, played_seconds = ?,
		    last_played_at = ?, updated_at = ?
		WHERE id = ? AND account_id = ?`,
		state.Health,
		state.Position[0], state.Position[1], state.Position[2],
		nullableWeapon(state.EquippedWeaponID), string(cooldowns),
		state.DodgeCharges, state.DodgeRechargeAtMS, state.DodgeCooldownAtMS,
		state.LastCombatAtMS, state.Deaths, state.PlayedSeconds, nowText, nowText,
		characterID, accountID,
	)
	if err != nil {
		return fmt.Errorf("save character state: %w", err)
	}
	updated, err := result.RowsAffected()
	if err != nil {
		return fmt.Errorf("read saved character count: %w", err)
	}
	if updated != 1 {
		return ErrCharacterNotFound
	}
	return nil
}

func renewTx(
	ctx context.Context,
	tx *sql.Tx,
	accountID, characterID int64,
	nowText, expiresAt string,
) error {
	result, err := tx.ExecContext(ctx, `
		UPDATE active_game_characters
		SET character_id = ?, renewed_at = ?, expires_at = ?
		WHERE account_id = ?`,
		characterID, nowText, expiresAt, accountID,
	)
	if err != nil {
		return fmt.Errorf("renew character lease: %w", err)
	}
	updated, err := result.RowsAffected()
	if err != nil {
		return fmt.Errorf("read renewed character count: %w", err)
	}
	if updated != 1 {
		return ErrInvalidRunToken
	}
	return nil
}

func loadCharacter(
	ctx context.Context,
	tx *sql.Tx,
	accountID, characterID int64,
) (Character, error) {
	if characterID <= 0 {
		return Character{}, ErrCharacterNotFound
	}
	var (
		character    Character
		createdAt    string
		cooldowns    string
		weapon       sql.NullString
		positionX    float64
		positionY    float64
		positionZ    float64
		played       float64
		deaths       int64
		dodgeCharges int
		rechargeAt   int64
		cooldownAt   int64
		lastCombatAt int64
	)
	err := tx.QueryRowContext(ctx, `
		SELECT id, name, body_color, created_at, health,
		       position_x, position_y, position_z, equipped_weapon_id,
		       cooldowns_json, dodge_charges, dodge_recharge_at_ms,
		       dodge_cooldown_at_ms, last_combat_at_ms, deaths, played_seconds
		FROM living_characters
		WHERE id = ? AND account_id = ?`,
		characterID, accountID,
	).Scan(
		&character.ID, &character.Name, &character.BodyColor, &createdAt,
		&character.State.Health, &positionX, &positionY, &positionZ, &weapon,
		&cooldowns, &dodgeCharges, &rechargeAt, &cooldownAt, &lastCombatAt,
		&deaths, &played,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return Character{}, ErrCharacterNotFound
	}
	if err != nil {
		return Character{}, fmt.Errorf("read character: %w", err)
	}

	created, err := parseTimestamp(createdAt)
	if err != nil {
		return Character{}, fmt.Errorf("parse character creation time: %w", err)
	}
	character.CreatedAt = created

	decoded := map[string]int64{}
	if cooldowns != "" {
		if err := json.Unmarshal([]byte(cooldowns), &decoded); err != nil {
			return Character{}, fmt.Errorf("decode stored skill cooldowns: %w", err)
		}
	}
	character.State.Position = [3]float64{positionX, positionY, positionZ}
	character.State.EquippedWeaponID = weapon.String
	character.State.SkillCooldowns = decoded
	character.State.DodgeCharges = dodgeCharges
	character.State.DodgeRechargeAtMS = rechargeAt
	character.State.DodgeCooldownAtMS = cooldownAt
	character.State.LastCombatAtMS = lastCombatAt
	character.State.Deaths = deaths
	character.State.PlayedSeconds = played
	return character, nil
}

// ValidateState rejects malformed or out-of-range durable state. Unknown keys
// never reach this function because the wire type ignores them.
func ValidateState(state State) error {
	if math.IsNaN(state.Health) || math.IsInf(state.Health, 0) ||
		state.Health < 0 || state.Health > MaxHealth {
		return fmt.Errorf("%w: health", ErrInvalidState)
	}
	for _, component := range state.Position {
		if math.IsNaN(component) || math.IsInf(component, 0) || math.Abs(component) > 1e9 {
			return fmt.Errorf("%w: position", ErrInvalidState)
		}
	}
	if state.EquippedWeaponID != "" && !stableIDPattern.MatchString(state.EquippedWeaponID) {
		return fmt.Errorf("%w: equipped weapon", ErrInvalidState)
	}
	if len(state.SkillCooldowns) > 64 {
		return fmt.Errorf("%w: too many skill cooldowns", ErrInvalidState)
	}
	for id, deadline := range state.SkillCooldowns {
		if !stableIDPattern.MatchString(id) || deadline < 0 || deadline > MaxTimestampMS {
			return fmt.Errorf("%w: skill cooldown", ErrInvalidState)
		}
	}
	if state.DodgeCharges < 0 || state.DodgeCharges > MaxDodgeCharges {
		return fmt.Errorf("%w: dodge charges", ErrInvalidState)
	}
	if state.DodgeRechargeAtMS < 0 || state.DodgeRechargeAtMS > MaxTimestampMS ||
		state.DodgeCooldownAtMS < 0 || state.DodgeCooldownAtMS > MaxTimestampMS {
		return fmt.Errorf("%w: dodge timing", ErrInvalidState)
	}
	if state.LastCombatAtMS < 0 || state.LastCombatAtMS > MaxTimestampMS {
		return fmt.Errorf("%w: last combat time", ErrInvalidState)
	}
	if state.Deaths < 0 || state.Deaths > MaxDeaths {
		return fmt.Errorf("%w: deaths", ErrInvalidState)
	}
	if math.IsNaN(state.PlayedSeconds) || math.IsInf(state.PlayedSeconds, 0) ||
		state.PlayedSeconds < 0 || state.PlayedSeconds > MaxPlayedSeconds {
		return fmt.Errorf("%w: played seconds", ErrInvalidState)
	}
	return nil
}

func nullableWeapon(id string) any {
	if id == "" {
		return nil
	}
	return id
}

func mapWriteError(operation string, err error) error {
	if err == nil {
		return nil
	}
	message := err.Error()
	switch {
	case strings.Contains(message, "UNIQUE constraint failed: active_game_characters.account_id"):
		return ErrCharacterOnline
	case strings.Contains(message, "FOREIGN KEY constraint failed"):
		return ErrCharacterNotFound
	}
	return fmt.Errorf("%s: %w", operation, err)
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

func hashToken(raw string) string {
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:])
}

func newToken() (string, error) {
	buffer := make([]byte, 32)
	if _, err := rand.Read(buffer); err != nil {
		return "", fmt.Errorf("generate game run token: %w", err)
	}
	return base64.RawURLEncoding.EncodeToString(buffer), nil
}
