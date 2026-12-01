package gamesession_test

import (
	"context"
	"errors"
	"fmt"
	"math"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
	"github.com/bestusecase/rpg-godot/services/auth/internal/gamesession"
)

var baseTime = time.Date(2026, time.March, 1, 10, 0, 0, 0, time.UTC)

type fixture struct {
	db      *database.DB
	clock   *clock.Fake
	service *gamesession.Service
}

func newFixture(t *testing.T) *fixture {
	t.Helper()

	db, err := database.Open(context.Background(), filepath.Join(t.TempDir(), "auth.db"))
	if err != nil {
		t.Fatalf("database.Open() error = %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if _, err := db.Migrate(context.Background()); err != nil {
		t.Fatalf("Migrate() error = %v", err)
	}

	fakeClock := clock.NewFake(baseTime)
	service, err := gamesession.New(gamesession.Options{DB: db, Clock: fakeClock})
	if err != nil {
		t.Fatalf("gamesession.New() error = %v", err)
	}
	return &fixture{db: db, clock: fakeClock, service: service}
}

// reopen builds a second service over the same database file, simulating an
// auth-process restart between a leave and the next entry.
func (f *fixture) reopen(t *testing.T) *gamesession.Service {
	t.Helper()
	service, err := gamesession.New(gamesession.Options{DB: f.db, Clock: f.clock})
	if err != nil {
		t.Fatalf("gamesession.New() after restart error = %v", err)
	}
	return service
}

func (f *fixture) account(t *testing.T, email string) int64 {
	t.Helper()
	result, err := f.db.Exec(`
		INSERT INTO accounts (email, password_hash, email_verified_at, created_at, updated_at)
		VALUES (?, 'hash-value', ?, ?, ?)`,
		email, stamp(baseTime), stamp(baseTime), stamp(baseTime),
	)
	if err != nil {
		t.Fatalf("insert account %q: %v", email, err)
	}
	id, err := result.LastInsertId()
	if err != nil {
		t.Fatalf("account id: %v", err)
	}
	return id
}

func (f *fixture) session(t *testing.T, accountID int64, label string) int64 {
	t.Helper()
	result, err := f.db.Exec(`
		INSERT INTO sessions (account_id, token_hash, created_at, expires_at)
		VALUES (?, ?, ?, ?)`,
		accountID, fmt.Sprintf("session-token-hash-%s-0123456789abcdef", label),
		stamp(baseTime), stamp(baseTime.Add(24*time.Hour)),
	)
	if err != nil {
		t.Fatalf("insert session: %v", err)
	}
	id, err := result.LastInsertId()
	if err != nil {
		t.Fatalf("session id: %v", err)
	}
	return id
}

func (f *fixture) character(
	t *testing.T,
	accountID int64,
	name, colour string,
	state gamesession.State,
) int64 {
	t.Helper()
	cooldowns := "{}"
	if len(state.SkillCooldowns) > 0 {
		cooldowns = fmt.Sprintf(`{"dash_attack":%d}`, state.SkillCooldowns["dash_attack"])
	}
	result, err := f.db.Exec(`
		INSERT INTO living_characters
			(account_id, name, name_normalized, body_color, health,
			 position_x, position_y, position_z, equipped_weapon_id,
			 cooldowns_json, dodge_charges, dodge_recharge_at_ms,
			 dodge_cooldown_at_ms, last_combat_at_ms, deaths, played_seconds,
			 created_at, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		accountID, name, normalize(name), colour, state.Health,
		state.Position[0], state.Position[1], state.Position[2],
		nullString(state.EquippedWeaponID), cooldowns,
		state.DodgeCharges, state.DodgeRechargeAtMS, state.DodgeCooldownAtMS,
		state.LastCombatAtMS, state.Deaths, state.PlayedSeconds,
		stamp(baseTime), stamp(baseTime),
	)
	if err != nil {
		t.Fatalf("insert character %q: %v", name, err)
	}
	id, err := result.LastInsertId()
	if err != nil {
		t.Fatalf("character id: %v", err)
	}
	return id
}

func (f *fixture) selectCharacter(t *testing.T, accountID, characterID int64) {
	t.Helper()
	_, err := f.db.Exec(`
		INSERT INTO character_selections (account_id, character_id, selected_at)
		VALUES (?, ?, ?)
		ON CONFLICT(account_id) DO UPDATE SET character_id = excluded.character_id`,
		accountID, characterID, stamp(baseTime),
	)
	if err != nil {
		t.Fatalf("select character: %v", err)
	}
}

func (f *fixture) enter(t *testing.T, accountID, sessionID, characterID int64) gamesession.Session {
	t.Helper()
	session, err := f.service.Enter(context.Background(), gamesession.EnterRequest{
		AccountID:   accountID,
		SessionID:   sessionID,
		CharacterID: characterID,
		Protocol:    gamesession.ProtocolVersion,
		ServerID:    "test-server",
	})
	if err != nil {
		t.Fatalf("Enter() error = %v", err)
	}
	return session
}

func TestEnterRejectsIncompatibleProtocolBeforeAttaching(t *testing.T) {
	f := newFixture(t)
	account := f.account(t, "protocol@example.com")
	session := f.session(t, account, "protocol")
	character := f.character(t, account, "Ayla", "#aabbcc", defaultState())

	_, err := f.service.Enter(context.Background(), gamesession.EnterRequest{
		AccountID: account, SessionID: session, CharacterID: character,
		Protocol: gamesession.ProtocolVersion + 1, ServerID: "test-server",
	})
	if !errors.Is(err, gamesession.ErrIncompatibleProtocol) {
		t.Fatalf("Enter() error = %v, want ErrIncompatibleProtocol", err)
	}
	assertNoLease(t, f, account)
}

func TestEnterUsesSelectionAndEnforcesOneOnlineCharacter(t *testing.T) {
	f := newFixture(t)
	account := f.account(t, "online@example.com")
	session := f.session(t, account, "online")
	first := f.character(t, account, "Ayla", "#aabbcc", defaultState())
	second := f.character(t, account, "Bran", "#112233", defaultState())
	f.selectCharacter(t, account, second)

	entered := f.enter(t, account, session, 0)
	if entered.Character.ID != second {
		t.Fatalf("entered character = %d, want selected %d", entered.Character.ID, second)
	}
	if entered.Token == "" {
		t.Fatal("Enter() returned no run token")
	}

	_, err := f.service.Enter(context.Background(), gamesession.EnterRequest{
		AccountID: account, SessionID: session, CharacterID: first,
		Protocol: gamesession.ProtocolVersion, ServerID: "test-server",
	})
	if !errors.Is(err, gamesession.ErrCharacterOnline) {
		t.Fatalf("second Enter() error = %v, want ErrCharacterOnline", err)
	}

	if _, err := f.service.Leave(context.Background(), entered.Token, defaultState()); err != nil {
		t.Fatalf("Leave() error = %v", err)
	}
	third := f.enter(t, account, session, first)
	if third.Character.ID != first {
		t.Fatalf("re-entry character = %d, want %d", third.Character.ID, first)
	}
}

func TestSavePersistsDurableStateAcrossRestartAndTimeJump(t *testing.T) {
	f := newFixture(t)
	account := f.account(t, "reload@example.com")
	session := f.session(t, account, "reload")
	character := f.character(t, account, "Ayla", "#aabbcc", defaultState())

	entered := f.enter(t, account, session, character)
	deadline := f.clock.Now().Add(90 * time.Second).UnixMilli()
	lastCombat := f.clock.Now().Add(-5 * time.Second).UnixMilli()
	state := gamesession.State{
		Health:            42.5,
		Position:          [3]float64{12.25, 0.05, -8.5},
		EquippedWeaponID:  "bow",
		SkillCooldowns:    map[string]int64{"evasive_shot": deadline},
		DodgeCharges:      1,
		DodgeRechargeAtMS: deadline + 1000,
		DodgeCooldownAtMS: deadline + 2000,
		LastCombatAtMS:    lastCombat,
		Deaths:            2,
		PlayedSeconds:     91.5,
	}
	saved, err := f.service.Save(context.Background(), entered.Token, state)
	if err != nil {
		t.Fatalf("Save() error = %v", err)
	}
	if saved.State.Health != state.Health || saved.State.EquippedWeaponID != "bow" {
		t.Fatalf("Save() returned %+v, want %+v", saved.State, state)
	}

	// A clean leave releases the online lease; a second auth process then reads
	// the same durable row. This is the restart-and-rejoin path.
	if _, err := f.service.Leave(context.Background(), entered.Token, state); err != nil {
		t.Fatalf("Leave() error = %v", err)
	}

	// Simulate the character being offline long enough for every stored
	// deadline to pass. Deadlines are absolute epoch milliseconds, so the
	// restart and the clock jump must return them unchanged rather than
	// restarting a timer or shifting it by the offline gap.
	f.clock.Advance(10 * time.Minute)
	restarted := f.reopen(t)
	rejoined, err := restarted.Enter(context.Background(), gamesession.EnterRequest{
		AccountID: account, SessionID: session, CharacterID: character,
		Protocol: gamesession.ProtocolVersion, ServerID: "second-server",
	})
	if err != nil {
		t.Fatalf("Enter() after restart error = %v", err)
	}
	got := rejoined.Character.State
	if got.Health != 42.5 || got.Position != state.Position ||
		got.EquippedWeaponID != "bow" || got.SkillCooldowns["evasive_shot"] != deadline ||
		got.DodgeCharges != 1 || got.DodgeRechargeAtMS != deadline+1000 ||
		got.DodgeCooldownAtMS != deadline+2000 || got.LastCombatAtMS != lastCombat ||
		got.Deaths != 2 || got.PlayedSeconds != 91.5 {
		t.Fatalf("reloaded state = %+v, want %+v", got, state)
	}
	if rejoined.Character.Name != "Ayla" || rejoined.Character.BodyColor != "#aabbcc" {
		t.Fatalf("reloaded identity = %q/%q", rejoined.Character.Name, rejoined.Character.BodyColor)
	}
	// The game server, not the auth service, replays the offline rules. It
	// receives the original absolute deadlines, which are now in the past.
	now := f.clock.Now().UnixMilli()
	if got.SkillCooldowns["evasive_shot"] >= now {
		t.Fatalf("skill deadline %d did not pass during the simulated jump to %d",
			got.SkillCooldowns["evasive_shot"], now)
	}
	if got.DodgeRechargeAtMS >= now || got.DodgeCooldownAtMS >= now {
		t.Fatalf("dodge deadlines did not pass during the simulated jump: %+v", got)
	}
	if got.LastCombatAtMS >= now {
		t.Fatalf("last combat time %d did not stay in the past (now %d)", got.LastCombatAtMS, now)
	}

	// Saving the replayed state after the jump keeps the absolute contract: a
	// second restart reads back exactly what the game server wrote.
	replayed := gamesession.State{
		Health:            90,
		Position:          state.Position,
		EquippedWeaponID:  "bow",
		SkillCooldowns:    map[string]int64{"evasive_shot": now},
		DodgeCharges:      2,
		DodgeRechargeAtMS: 0,
		DodgeCooldownAtMS: 0,
		LastCombatAtMS:    lastCombat,
		Deaths:            got.Deaths,
		PlayedSeconds:     got.PlayedSeconds,
	}
	if _, err := restarted.Leave(context.Background(), rejoined.Token, replayed); err != nil {
		t.Fatalf("Leave() after time jump error = %v", err)
	}
	again := f.reopen(t)
	f.clock.Advance(30 * time.Second)
	final, err := again.Enter(context.Background(), gamesession.EnterRequest{
		AccountID: account, SessionID: session, CharacterID: character,
		Protocol: gamesession.ProtocolVersion, ServerID: "third-server",
	})
	if err != nil {
		t.Fatalf("Enter() after second restart error = %v", err)
	}
	if final.Character.State.Health != 90 ||
		final.Character.State.LastCombatAtMS != lastCombat ||
		final.Character.State.SkillCooldowns["evasive_shot"] != now {
		t.Fatalf("state after second restart = %+v, want %+v",
			final.Character.State, replayed)
	}
}

func TestSwitchSavesOutgoingCharacterBeforeAttachingSelected(t *testing.T) {
	f := newFixture(t)
	account := f.account(t, "switch@example.com")
	session := f.session(t, account, "switch")
	first := f.character(t, account, "Ayla", "#aabbcc", gamesession.State{
		Health: 90, Position: [3]float64{1, 0, 2}, EquippedWeaponID: "greatsword",
	})
	second := f.character(t, account, "Bran", "#112233", gamesession.State{
		Health: 71, Position: [3]float64{9, 0, 4}, EquippedWeaponID: "bow",
	})

	entered := f.enter(t, account, session, first)
	outgoing := gamesession.State{
		Health:            55,
		Position:          [3]float64{4.5, 0.05, 6.5},
		EquippedWeaponID:  "greatsword",
		SkillCooldowns:    map[string]int64{"dash_attack": f.clock.Now().Add(time.Minute).UnixMilli()},
		DodgeCharges:      0,
		DodgeRechargeAtMS: f.clock.Now().Add(2 * time.Second).UnixMilli(),
		DodgeCooldownAtMS: f.clock.Now().Add(300 * time.Millisecond).UnixMilli(),
		Deaths:            3,
		PlayedSeconds:     120,
	}
	incoming, err := f.service.Switch(context.Background(), entered.Token, second, outgoing)
	if err != nil {
		t.Fatalf("Switch() error = %v", err)
	}
	if incoming.ID != second || incoming.Name != "Bran" {
		t.Fatalf("Switch() attached %d/%q, want %d/Bran", incoming.ID, incoming.Name, second)
	}
	if incoming.State.Health != 71 || incoming.State.Position != [3]float64{9, 0, 4} {
		t.Fatalf("incoming state = %+v, want the saved Bran state", incoming.State)
	}

	// The outgoing row must already contain the live body's final state.
	var health, posX float64
	var deaths int64
	if err := f.db.QueryRow(`
		SELECT health, position_x, deaths FROM living_characters WHERE id = ?`,
		first,
	).Scan(&health, &posX, &deaths); err != nil {
		t.Fatalf("read outgoing character: %v", err)
	}
	if health != outgoing.Health || posX != outgoing.Position[0] || deaths != outgoing.Deaths {
		t.Fatalf("outgoing row health=%v x=%v deaths=%d, want %v/%v/%d",
			health, posX, deaths, outgoing.Health, outgoing.Position[0], outgoing.Deaths)
	}

	// Switching back saves Bran and returns the saved Ayla state.
	returned, err := f.service.Switch(context.Background(), entered.Token, first, gamesession.State{
		Health: 44, Position: [3]float64{9.5, 0.05, 4.5}, EquippedWeaponID: "bow",
		Deaths: 4, PlayedSeconds: 130,
	})
	if err != nil {
		t.Fatalf("Switch() back error = %v", err)
	}
	if returned.ID != first || returned.State.Health != outgoing.Health {
		t.Fatalf("switch back = %+v, want Ayla at %v health", returned, outgoing.Health)
	}
	var branHealth float64
	if err := f.db.QueryRow(`SELECT health FROM living_characters WHERE id = ?`, second).
		Scan(&branHealth); err != nil {
		t.Fatalf("read incoming character: %v", err)
	}
	if branHealth != 44 {
		t.Fatalf("Bran health = %v, want the outgoing 44", branHealth)
	}
}

func TestExpiredLeaseIsReplacedAndStaleRunTokenIsRejected(t *testing.T) {
	f := newFixture(t)
	account := f.account(t, "lease@example.com")
	session := f.session(t, account, "lease")
	character := f.character(t, account, "Ayla", "#aabbcc", defaultState())

	entered := f.enter(t, account, session, character)
	f.clock.Advance(gamesession.LeaseTTL + time.Second)

	if _, err := f.service.Save(context.Background(), entered.Token, defaultState()); !errors.Is(err, gamesession.ErrInvalidRunToken) {
		t.Fatalf("Save() with expired lease error = %v, want ErrInvalidRunToken", err)
	}
	reentered := f.enter(t, account, session, character)
	if reentered.Character.ID != character {
		t.Fatalf("re-entry character = %d, want %d", reentered.Character.ID, character)
	}
	if reentered.Token == entered.Token {
		t.Fatal("re-entry reused the expired run token")
	}
}

func TestInvalidStateIsRejectedAndNothingChanges(t *testing.T) {
	f := newFixture(t)
	account := f.account(t, "invalid@example.com")
	session := f.session(t, account, "invalid")
	character := f.character(t, account, "Ayla", "#aabbcc", defaultState())
	entered := f.enter(t, account, session, character)

	cases := map[string]gamesession.State{
		"nan health": {
			Health: math.NaN(), Position: [3]float64{0, 0, 0}, DodgeCharges: 2,
		},
		"negative deaths": {
			Health: 100, Position: [3]float64{0, 0, 0}, DodgeCharges: 2, Deaths: -1,
		},
		"bad weapon id": {
			Health: 100, Position: [3]float64{0, 0, 0}, DodgeCharges: 2,
			EquippedWeaponID: "../../etc/passwd",
		},
		"bad cooldown id": {
			Health: 100, Position: [3]float64{0, 0, 0}, DodgeCharges: 2,
			SkillCooldowns: map[string]int64{"Bad ID": 1},
		},
		"negative last combat": {
			Health: 100, Position: [3]float64{0, 0, 0}, DodgeCharges: 2,
			LastCombatAtMS: -1,
		},
		"impossible last combat": {
			Health: 100, Position: [3]float64{0, 0, 0}, DodgeCharges: 2,
			LastCombatAtMS: gamesession.MaxTimestampMS + 1,
		},
	}
	for label, state := range cases {
		if _, err := f.service.Save(context.Background(), entered.Token, state); !errors.Is(err, gamesession.ErrInvalidState) {
			t.Fatalf("%s: Save() error = %v, want ErrInvalidState", label, err)
		}
	}
	var health float64
	if err := f.db.QueryRow(`SELECT health FROM living_characters WHERE id = ?`, character).
		Scan(&health); err != nil {
		t.Fatalf("read character: %v", err)
	}
	if health != 100 {
		t.Fatalf("health after rejected saves = %v, want the untouched 100", health)
	}
}

func TestEnterRejectsMissingSelectionAndForeignCharacter(t *testing.T) {
	f := newFixture(t)
	account := f.account(t, "owner@example.com")
	other := f.account(t, "other@example.com")
	session := f.session(t, account, "owner-session")
	otherSession := f.session(t, other, "other-session")
	foreign := f.character(t, other, "Bran", "#112233", defaultState())

	_, err := f.service.Enter(context.Background(), gamesession.EnterRequest{
		AccountID: account, SessionID: session, CharacterID: 0,
		Protocol: gamesession.ProtocolVersion, ServerID: "test-server",
	})
	if !errors.Is(err, gamesession.ErrNoSelectedCharacter) {
		t.Fatalf("Enter() with no selection error = %v, want ErrNoSelectedCharacter", err)
	}

	_, err = f.service.Enter(context.Background(), gamesession.EnterRequest{
		AccountID: account, SessionID: session, CharacterID: foreign,
		Protocol: gamesession.ProtocolVersion, ServerID: "test-server",
	})
	if !errors.Is(err, gamesession.ErrCharacterNotFound) {
		t.Fatalf("Enter() with a foreign character error = %v, want ErrCharacterNotFound", err)
	}

	// The other account can still enter its own character.
	f.enter(t, other, otherSession, foreign)
}

func TestUnknownStateKeysAreNotPersisted(t *testing.T) {
	f := newFixture(t)
	account := f.account(t, "transient@example.com")
	session := f.session(t, account, "transient")
	character := f.character(t, account, "Ayla", "#aabbcc", defaultState())
	entered := f.enter(t, account, session, character)

	// The game server never sends these, but a wire decode that ignored unknown
	// keys must not add them. State is a closed struct, so this is enforced by
	// construction; the database assertion guards against a future refactor that
	// stores a free-form blob.
	if _, err := f.service.Save(context.Background(), entered.Token, gamesession.State{
		Health: 88, Position: [3]float64{3, 0, 4}, DodgeCharges: 2,
	}); err != nil {
		t.Fatalf("Save() error = %v", err)
	}
	var columns []string
	rows, err := f.db.Query(`SELECT name FROM pragma_table_info('living_characters')`)
	if err != nil {
		t.Fatalf("read table info: %v", err)
	}
	defer rows.Close()
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			t.Fatalf("scan column: %v", err)
		}
		columns = append(columns, name)
	}
	for _, forbidden := range []string{"combo_index", "animation", "input_buffer", "velocity"} {
		for _, column := range columns {
			if column == forbidden {
				t.Fatalf("living_characters unexpectedly persists transient column %q", forbidden)
			}
		}
	}
}

func TestDieArchivesExactlyOnceAndFreesTheLease(t *testing.T) {
	f := newFixture(t)
	account := f.account(t, "permadeath@example.com")
	session := f.session(t, account, "permadeath")
	character := f.character(t, account, "Ayla", "#aabbcc", defaultState())
	entered := f.enter(t, account, session, character)

	archived, err := f.service.Die(context.Background(), entered.Token, character)
	if err != nil {
		t.Fatalf("Die() error = %v", err)
	}
	if archived.Name != "Ayla" {
		t.Fatalf("archived name = %q, want Ayla", archived.Name)
	}
	if !archived.DiedAt.Equal(baseTime) {
		t.Fatalf("archived death time = %v, want %v", archived.DiedAt, baseTime)
	}

	var living int
	if err := f.db.QueryRow(
		`SELECT COUNT(*) FROM living_characters WHERE id = ?`, character,
	).Scan(&living); err != nil {
		t.Fatalf("count living character: %v", err)
	}
	if living != 0 {
		t.Fatalf("living character rows = %d, want 0", living)
	}
	assertNoLease(t, f, account)

	var (
		name   string
		diedAt string
	)
	if err := f.db.QueryRow(
		`SELECT name, died_at FROM dead_characters WHERE character_id = ?`, character,
	).Scan(&name, &diedAt); err != nil {
		t.Fatalf("read dead archive: %v", err)
	}
	if name != "Ayla" || diedAt != stamp(baseTime) {
		t.Fatalf("dead archive row = %q %q", name, diedAt)
	}

	// A retried death after the first commit must not add a second row, even
	// though the run token is already consumed.
	retried, err := f.service.Die(context.Background(), entered.Token, character)
	if err != nil {
		t.Fatalf("retried Die() error = %v", err)
	}
	if retried.Name != archived.Name || !retried.DiedAt.Equal(archived.DiedAt) {
		t.Fatalf("retried archive = %+v, want %+v", retried, archived)
	}
	var archivedRows int
	if err := f.db.QueryRow(`SELECT COUNT(*) FROM dead_characters`).Scan(&archivedRows); err != nil {
		t.Fatalf("count dead archive: %v", err)
	}
	if archivedRows != 1 {
		t.Fatalf("dead archive rows = %d, want exactly 1", archivedRows)
	}

	// The account can create a replacement because the slot is free.
	var used int
	if err := f.db.QueryRow(
		`SELECT COUNT(*) FROM living_characters WHERE account_id = ?`, account,
	).Scan(&used); err != nil {
		t.Fatalf("count account characters: %v", err)
	}
	if used != 0 {
		t.Fatalf("account living characters = %d, want 0", used)
	}
}

func TestDieRejectsAnUnknownRunTokenAndLivingCharacter(t *testing.T) {
	f := newFixture(t)
	account := f.account(t, "notdead@example.com")
	session := f.session(t, account, "notdead")
	character := f.character(t, account, "Bran", "#112233", defaultState())
	entered := f.enter(t, account, session, character)

	if _, err := f.service.Die(
		context.Background(), "not-a-run-token", character,
	); !errors.Is(err, gamesession.ErrInvalidRunToken) {
		t.Fatalf("unknown token error = %v, want ErrInvalidRunToken", err)
	}
	var living int
	if err := f.db.QueryRow(
		`SELECT COUNT(*) FROM living_characters WHERE id = ?`, character,
	).Scan(&living); err != nil {
		t.Fatalf("count living character: %v", err)
	}
	if living != 1 {
		t.Fatalf("living character rows = %d, want 1", living)
	}

	// A valid run token cannot archive a different character.
	if _, err := f.service.Die(
		context.Background(), entered.Token, character+1000,
	); err != nil {
		t.Fatalf("Die() with a mismatched id error = %v", err)
	}
	var archivedID int64
	if err := f.db.QueryRow(
		`SELECT character_id FROM dead_characters`,
	).Scan(&archivedID); err != nil {
		t.Fatalf("read archived character: %v", err)
	}
	if archivedID != character {
		t.Fatalf("archived character = %d, want the attached character %d", archivedID, character)
	}
}

func defaultState() gamesession.State {
	return gamesession.State{
		Health:           100,
		Position:         [3]float64{44, 0.05, 14},
		EquippedWeaponID: "greatsword",
		DodgeCharges:     2,
	}
}

func assertNoLease(t *testing.T, f *fixture, accountID int64) {
	t.Helper()
	var count int
	if err := f.db.QueryRow(
		`SELECT COUNT(*) FROM active_game_characters WHERE account_id = ?`, accountID,
	).Scan(&count); err != nil {
		t.Fatalf("read lease count: %v", err)
	}
	if count != 0 {
		t.Fatalf("active lease rows = %d, want 0", count)
	}
}

func stamp(value time.Time) string {
	return value.UTC().Format("2006-01-02T15:04:05.000Z")
}

func normalize(value string) string {
	return strings.ToLower(strings.TrimSpace(value))
}

func nullString(value string) any {
	if value == "" {
		return nil
	}
	return value
}
