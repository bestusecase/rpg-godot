package auth_test

import (
	"context"
	"errors"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/account"
	"github.com/bestusecase/rpg-godot/services/auth/internal/character"
	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
	"github.com/bestusecase/rpg-godot/services/auth/internal/email"
	"github.com/bestusecase/rpg-godot/services/auth/internal/gamesession"
	"github.com/bestusecase/rpg-godot/services/auth/internal/password"
	"github.com/bestusecase/rpg-godot/services/auth/internal/townstate"
)

const (
	parityJoinCode = "correct-horse-join"
	parityPassword = "correct-horse-battery-staple"
)

// world is one isolated auth database with the same services online and
// offline play use. The only construction difference is the join-code policy.
type world struct {
	db              *database.DB
	accounts        *account.Service
	characters      *character.Service
	games           *gamesession.Service
	town            *townstate.Service
	mail            *email.Fake
	requireJoinCode bool
}

func newWorld(t *testing.T, root string, requireJoinCode bool) *world {
	t.Helper()
	db, err := database.Open(context.Background(), filepath.Join(root, "auth.db"))
	if err != nil {
		t.Fatalf("database.Open: %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if _, err := db.Migrate(context.Background()); err != nil {
		t.Fatalf("Migrate: %v", err)
	}

	hasher, err := password.NewWithIterations(1000)
	if err != nil {
		t.Fatalf("password.NewWithIterations: %v", err)
	}
	fakeClock := clock.NewFake(time.Date(2026, time.December, 1, 12, 0, 0, 0, time.UTC))
	mail := email.NewFake()
	accounts, err := account.New(account.Options{
		DB:              db,
		Mail:            mail,
		Clock:           fakeClock,
		Hasher:          hasher,
		JoinCode:        parityJoinCode,
		RequireJoinCode: requireJoinCode,
	})
	if err != nil {
		t.Fatalf("account.New: %v", err)
	}
	characters, err := character.New(character.Options{DB: db, Clock: fakeClock})
	if err != nil {
		t.Fatalf("character.New: %v", err)
	}
	games, err := gamesession.New(gamesession.Options{DB: db, Clock: fakeClock})
	if err != nil {
		t.Fatalf("gamesession.New: %v", err)
	}
	town, err := townstate.New(townstate.Options{DB: db, Clock: fakeClock})
	if err != nil {
		t.Fatalf("townstate.New: %v", err)
	}
	return &world{
		db:              db,
		accounts:        accounts,
		characters:      characters,
		games:           games,
		town:            town,
		mail:            mail,
		requireJoinCode: requireJoinCode,
	}
}

func (w *world) register(t *testing.T, address string) {
	t.Helper()
	request := account.RegisterRequest{
		Email:    address,
		Password: parityPassword,
		ClientIP: "127.0.0.1",
	}
	if w.requireJoinCode {
		request.JoinCode = parityJoinCode
	}
	if _, err := w.accounts.Register(context.Background(), request); err != nil {
		t.Fatalf("Register(%s): %v", address, err)
	}
}

func (w *world) login(t *testing.T, address string) account.LoginResult {
	t.Helper()
	result, err := w.accounts.Login(context.Background(), account.LoginRequest{
		Email:    address,
		Password: parityPassword,
		ClientIP: "127.0.0.1",
	})
	if err != nil {
		t.Fatalf("Login(%s): %v", address, err)
	}
	return result
}

func verificationCode(t *testing.T, messages []email.Message) string {
	t.Helper()
	for i := len(messages) - 1; i >= 0; i-- {
		for _, line := range strings.Split(messages[i].Text, "\n") {
			if code, ok := strings.CutPrefix(line, "Verification code: "); ok {
				return strings.TrimSpace(code)
			}
		}
	}
	t.Fatalf("no verification code in %d messages", len(messages))
	return ""
}

func count(t *testing.T, db *database.DB, table string) int {
	t.Helper()
	var value int
	if err := db.QueryRow("SELECT COUNT(*) FROM " + table).Scan(&value); err != nil {
		t.Fatalf("count %s: %v", table, err)
	}
	return value
}

// TestOfflineRegistrationSkipsJoinCodeButStillRequiresVerification proves the
// offline account policy directly against the service that the local portal
// runs: no join code is demanded, but an unverified account cannot log in, and
// a verified session can.
func TestOfflineRegistrationSkipsJoinCodeButStillRequiresVerification(t *testing.T) {
	ctx := context.Background()
	offline := newWorld(t, filepath.Join(t.TempDir(), "offline"), false)

	const address = "offline@example.com"
	offline.register(t, address)

	if _, err := offline.accounts.Login(ctx, account.LoginRequest{
		Email: address, Password: parityPassword, ClientIP: "127.0.0.1",
	}); !errors.Is(err, account.ErrInvalidCredentials) {
		t.Fatalf("unverified offline login error = %v, want ErrInvalidCredentials", err)
	}

	code := verificationCode(t, offline.mail.Messages())
	if err := offline.accounts.Verify(ctx, code, "127.0.0.1"); err != nil {
		t.Fatalf("Verify: %v", err)
	}
	result := offline.login(t, address)
	if result.Token == "" || result.Principal.AccountID <= 0 {
		t.Fatalf("verified offline login = %+v", result)
	}

	online := newWorld(t, filepath.Join(t.TempDir(), "online"), true)
	if _, err := online.accounts.Register(ctx, account.RegisterRequest{
		Email:    "online@example.com",
		Password: parityPassword,
		ClientIP: "127.0.0.1",
	}); !errors.Is(err, account.ErrInvalidJoinCode) {
		t.Fatalf("online registration without a join code error = %v, want ErrInvalidJoinCode", err)
	}
	online.register(t, "online@example.com")
	if _, err := online.accounts.Login(ctx, account.LoginRequest{
		Email: "online@example.com", Password: parityPassword, ClientIP: "127.0.0.1",
	}); !errors.Is(err, account.ErrInvalidCredentials) {
		t.Fatalf("unverified online login error = %v, want ErrInvalidCredentials", err)
	}
}

// TestOfflineAndOnlineDatabasesAreIsolated creates a full account and character
// in each database and proves neither world sees the other's rows.
func TestOfflineAndOnlineDatabasesAreIsolated(t *testing.T) {
	ctx := context.Background()
	offline := newWorld(t, filepath.Join(t.TempDir(), "offline"), false)
	online := newWorld(t, filepath.Join(t.TempDir(), "online"), true)

	if offline.db.Path() == online.db.Path() {
		t.Fatalf("offline and online share the database %q", offline.db.Path())
	}

	offline.register(t, "local@example.com")
	online.register(t, "public@example.com")
	for _, item := range []struct {
		world   *world
		address string
	}{
		{offline, "local@example.com"},
		{online, "public@example.com"},
	} {
		if err := item.world.accounts.Verify(ctx,
			verificationCode(t, item.world.mail.Messages()), "127.0.0.1"); err != nil {
			t.Fatalf("Verify: %v", err)
		}
		result := item.world.login(t, item.address)
		if _, err := item.world.characters.Create(ctx, result.Principal.AccountID, "Ayla", "#aabbcc"); err != nil {
			t.Fatalf("Create character: %v", err)
		}
	}

	if got := count(t, offline.db, "accounts"); got != 1 {
		t.Fatalf("offline accounts = %d, want 1", got)
	}
	if got := count(t, online.db, "accounts"); got != 1 {
		t.Fatalf("online accounts = %d, want 1", got)
	}
	if got := count(t, offline.db, "living_characters"); got != 1 {
		t.Fatalf("offline characters = %d, want 1", got)
	}
	if got := count(t, online.db, "living_characters"); got != 1 {
		t.Fatalf("online characters = %d, want 1", got)
	}

	var offlineEmail, onlineEmail string
	if err := offline.db.QueryRow("SELECT email FROM accounts").Scan(&offlineEmail); err != nil {
		t.Fatalf("read offline account: %v", err)
	}
	if err := online.db.QueryRow("SELECT email FROM accounts").Scan(&onlineEmail); err != nil {
		t.Fatalf("read online account: %v", err)
	}
	if offlineEmail != "local@example.com" || onlineEmail != "public@example.com" {
		t.Fatalf("database contents crossed modes: offline=%q online=%q", offlineEmail, onlineEmail)
	}
}

type outcome struct {
	FourthLimited      bool
	RestoredHealth     float64
	RestoredWeapon     string
	LeaseReleased      bool
	Archived           int
	ArchivedName       string
	DeletedStillLiving bool
	DeletedArchived    int
	TownPhase          string
	TownDeadline       int64
}

// runParityScenario exercises the same roster, entry, persistence, permadeath,
// and town rules in one world and returns the observable outcomes. The test
// runs it against both the offline and online worlds and requires equality.
func runParityScenario(t *testing.T, w *world) outcome {
	t.Helper()
	ctx := context.Background()
	address := "parity@example.com"
	if w.requireJoinCode {
		address = "parity-online@example.com"
	}
	w.register(t, address)
	if err := w.accounts.Verify(ctx, verificationCode(t, w.mail.Messages()), "127.0.0.1"); err != nil {
		t.Fatalf("Verify: %v", err)
	}
	login := w.login(t, address)

	first, err := w.characters.Create(ctx, login.Principal.AccountID, "Ayla", "#aabbcc")
	if err != nil {
		t.Fatalf("Create first: %v", err)
	}
	second, err := w.characters.Create(ctx, login.Principal.AccountID, "Bran", "#112233")
	if err != nil {
		t.Fatalf("Create second: %v", err)
	}
	if _, err := w.characters.Create(ctx, login.Principal.AccountID, "Corin", "#445566"); err != nil {
		t.Fatalf("Create third: %v", err)
	}
	_, fourthErr := w.characters.Create(ctx, login.Principal.AccountID, "Dara", "#778899")

	enter := func() gamesession.Session {
		t.Helper()
		token, err := w.accounts.IssueGameToken(ctx, login.Token)
		if err != nil {
			t.Fatalf("IssueGameToken: %v", err)
		}
		principal, err := w.accounts.ConsumeGameToken(ctx, token.Token)
		if err != nil {
			t.Fatalf("ConsumeGameToken: %v", err)
		}
		session, err := w.games.Enter(ctx, gamesession.EnterRequest{
			AccountID:   principal.AccountID,
			SessionID:   principal.SessionID,
			CharacterID: first.ID,
			Protocol:    gamesession.ProtocolVersion,
			ServerID:    "parity",
		})
		if err != nil {
			t.Fatalf("Enter: %v", err)
		}
		return session
	}

	session := enter()
	state := gameState()
	state.Health = 63.5
	state.EquippedWeaponID = "bow"
	if _, err := w.games.Save(ctx, session.Token, state); err != nil {
		t.Fatalf("Save: %v", err)
	}
	if _, err := w.games.Leave(ctx, session.Token, state); err != nil {
		t.Fatalf("Leave: %v", err)
	}
	rejoined := enter()
	_, onlineErrAfterLeave := w.games.Enter(ctx, gamesession.EnterRequest{
		AccountID:   login.Principal.AccountID,
		SessionID:   login.Principal.SessionID,
		CharacterID: second.ID,
		Protocol:    gamesession.ProtocolVersion,
		ServerID:    "parity",
	})
	// The second entry is expected while the first is live; it proves the
	// one-online-character rule. Release the first before the death scenario.
	leaseReleased := errors.Is(onlineErrAfterLeave, gamesession.ErrCharacterOnline)
	w.games.Leave(ctx, rejoined.Token, state)

	deathSession := enter()
	archived, err := w.games.Die(ctx, deathSession.Token, first.ID)
	if err != nil {
		t.Fatalf("Die: %v", err)
	}
	archive, err := w.characters.Archive(ctx)
	if err != nil {
		t.Fatalf("Archive: %v", err)
	}

	beforeDelete := len(archive)
	if _, err := w.characters.Delete(ctx, login.Principal.AccountID, second.ID, second.Name); err != nil {
		t.Fatalf("Delete: %v", err)
	}
	afterArchive, err := w.characters.Archive(ctx)
	if err != nil {
		t.Fatalf("Archive after delete: %v", err)
	}
	roster, err := w.characters.List(ctx, login.Principal.AccountID)
	if err != nil {
		t.Fatalf("List: %v", err)
	}

	town := townstate.State{
		Version:     townstate.StateVersion,
		Phase:       townstate.PhaseCountdown,
		RespawnAtMS: 1_796_100_000_000,
		Enemies: []townstate.EnemySlot{{
			Slot: 0, ContentID: "grunt", Post: [3]float64{1, 0, 2}, Alive: false, Health: 0,
		}},
	}
	if err := w.town.Save(ctx, town); err != nil {
		t.Fatalf("town.Save: %v", err)
	}
	loaded, found, err := w.town.Load(ctx)
	if err != nil || !found {
		t.Fatalf("town.Load found=%v err=%v", found, err)
	}

	deletedStillLiving := false
	for _, item := range roster.Characters {
		if item.ID == second.ID {
			deletedStillLiving = true
		}
	}

	return outcome{
		FourthLimited:      errors.Is(fourthErr, character.ErrLimitReached),
		RestoredHealth:     rejoined.Character.State.Health,
		RestoredWeapon:     rejoined.Character.State.EquippedWeaponID,
		LeaseReleased:      leaseReleased,
		Archived:           beforeDelete,
		ArchivedName:       archived.Name,
		DeletedStillLiving: deletedStillLiving,
		DeletedArchived:    len(afterArchive) - beforeDelete,
		TownPhase:          loaded.Phase,
		TownDeadline:       loaded.RespawnAtMS,
	}
}

func gameState() gamesession.State {
	return gamesession.State{
		Health:           100,
		Position:         [3]float64{44, 0.05, 11},
		EquippedWeaponID: "greatsword",
		SkillCooldowns:   map[string]int64{},
		DodgeCharges:     2,
	}
}

func TestOfflineAndOnlineRuleOutcomesMatch(t *testing.T) {
	offline := newWorld(t, filepath.Join(t.TempDir(), "offline"), false)
	online := newWorld(t, filepath.Join(t.TempDir(), "online"), true)

	offlineOutcome := runParityScenario(t, offline)
	onlineOutcome := runParityScenario(t, online)

	if !reflect.DeepEqual(offlineOutcome, onlineOutcome) {
		t.Fatalf("offline outcome %+v differs from online outcome %+v", offlineOutcome, onlineOutcome)
	}
	if !offlineOutcome.FourthLimited {
		t.Fatal("the fourth living character was not rejected")
	}
	if offlineOutcome.RestoredHealth != 63.5 || offlineOutcome.RestoredWeapon != "bow" {
		t.Fatalf("durable state did not restore: %+v", offlineOutcome)
	}
	if !offlineOutcome.LeaseReleased {
		t.Fatal("the second live entry did not report character_online")
	}
	if offlineOutcome.Archived != 1 || offlineOutcome.ArchivedName != "Ayla" {
		t.Fatalf("permadeath archive outcome = %+v", offlineOutcome)
	}
	if offlineOutcome.DeletedStillLiving || offlineOutcome.DeletedArchived != 0 {
		t.Fatalf("manual deletion outcome = %+v", offlineOutcome)
	}
	if offlineOutcome.TownPhase != townstate.PhaseCountdown || offlineOutcome.TownDeadline != 1_796_100_000_000 {
		t.Fatalf("town persistence outcome = %+v", offlineOutcome)
	}
}
