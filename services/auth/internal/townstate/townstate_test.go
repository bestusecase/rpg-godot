package townstate_test

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
	"github.com/bestusecase/rpg-godot/services/auth/internal/townstate"
)

var baseTime = time.Date(2026, time.December, 1, 12, 0, 0, 0, time.UTC)

func openDatabase(t *testing.T) *database.DB {
	t.Helper()
	db, err := database.Open(context.Background(), filepath.Join(t.TempDir(), "auth.db"))
	if err != nil {
		t.Fatalf("database.Open() error = %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if _, err := db.Migrate(context.Background()); err != nil {
		t.Fatalf("Migrate() error = %v", err)
	}
	return db
}

func countdownState(deadline int64) townstate.State {
	return townstate.State{
		Version:     townstate.StateVersion,
		Phase:       townstate.PhaseCountdown,
		RespawnAtMS: deadline,
		Enemies: []townstate.EnemySlot{
			{Slot: 0, ContentID: "summoner", Post: [3]float64{8, 0.05, 1}, Alive: false},
			{Slot: 1, ContentID: "grunt", Post: [3]float64{3, 0.05, -2}, Alive: false},
			{Slot: 2, ContentID: "archer", Post: [3]float64{-4, 0.05, 6}, Alive: false},
		},
	}
}

// TestTownTimelineSurvivesDatabaseRestart is the restart integration test: it
// writes a cleared timeline, closes the database, opens a new one against the
// same file (a simulated server restart), and reads the same absolute deadline
// and roster state back.
func TestTownTimelineSurvivesDatabaseRestart(t *testing.T) {
	path := filepath.Join(t.TempDir(), "auth.db")
	open := func() *database.DB {
		db, err := database.Open(context.Background(), path)
		if err != nil {
			t.Fatalf("database.Open() error = %v", err)
		}
		if _, err := db.Migrate(context.Background()); err != nil {
			db.Close()
			t.Fatalf("Migrate() error = %v", err)
		}
		return db
	}

	first := open()
	firstClock := clock.NewFake(baseTime)
	firstService, err := townstate.New(townstate.Options{DB: first, Clock: firstClock})
	if err != nil {
		t.Fatalf("townstate.New() error = %v", err)
	}
	deadline := baseTime.Add(60 * time.Second).UnixMilli()
	want := countdownState(deadline)
	if err := firstService.Save(context.Background(), want); err != nil {
		t.Fatalf("Save() error = %v", err)
	}
	if err := first.Close(); err != nil {
		t.Fatalf("first close error = %v", err)
	}

	second := open()
	t.Cleanup(func() { _ = second.Close() })
	secondClock := clock.NewFake(baseTime.Add(17 * time.Second))
	secondService, err := townstate.New(townstate.Options{DB: second, Clock: secondClock})
	if err != nil {
		t.Fatalf("townstate.New() error = %v", err)
	}
	got, found, err := secondService.Load(context.Background())
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if !found {
		t.Fatal("Load() found = false after restart, want the persisted town")
	}
	if got.Version != want.Version || got.Phase != want.Phase {
		t.Fatalf("restored envelope = %+v, want phase %q version %d", got, want.Phase, want.Version)
	}
	if got.RespawnAtMS != deadline {
		t.Fatalf("restored deadline = %d, want the same absolute %d (remaining %d ms)",
			got.RespawnAtMS, deadline, deadline-secondClock.Now().UnixMilli())
	}
	if len(got.Enemies) != len(want.Enemies) {
		t.Fatalf("restored enemies = %d, want %d", len(got.Enemies), len(want.Enemies))
	}
	for index := range want.Enemies {
		if got.Enemies[index] != want.Enemies[index] {
			t.Fatalf("restored enemy %d = %+v, want %+v", index, got.Enemies[index], want.Enemies[index])
		}
	}

	// The stored deadline is absolute: after forty-eight more seconds (sixty-
	// five seconds since the save) it is in the past, not shifted forward by
	// the restart.
	secondClock.Advance(48 * time.Second)
	again, found, err := secondService.Load(context.Background())
	if err != nil || !found {
		t.Fatalf("second Load() = %+v found=%v err=%v", again, found, err)
	}
	if remaining := again.RespawnAtMS - secondClock.Now().UnixMilli(); remaining != -5_000 {
		t.Fatalf("remaining deadline after restart = %d ms, want -5000 (never reset)", remaining)
	}
}

func TestTownTimelineKeepsAliveHealthAndReplacesAtomically(t *testing.T) {
	db := openDatabase(t)
	service, err := townstate.New(townstate.Options{DB: db, Clock: clock.NewFake(baseTime)})
	if err != nil {
		t.Fatalf("townstate.New() error = %v", err)
	}
	initial := townstate.State{
		Version: townstate.StateVersion,
		Phase:   townstate.PhaseActive,
		Enemies: []townstate.EnemySlot{
			{Slot: 0, ContentID: "grunt", Post: [3]float64{1, 0.05, 2}, Alive: true, Health: 37.5},
			{Slot: 1, ContentID: "brute", Post: [3]float64{3, 0.05, 4}, Alive: false},
		},
	}
	if err := service.Save(context.Background(), initial); err != nil {
		t.Fatalf("Save() error = %v", err)
	}
	got, found, err := service.Load(context.Background())
	if err != nil || !found {
		t.Fatalf("Load() = %+v found=%v err=%v", got, found, err)
	}
	if got.Enemies[0].Health != 37.5 || !got.Enemies[0].Alive || got.Enemies[1].Alive {
		t.Fatalf("alive/health did not round-trip: %+v", got.Enemies)
	}

	// A later save replaces the whole document, so a stale roster can never be
	// combined with a newer deadline.
	next := countdownState(baseTime.Add(time.Minute).UnixMilli())
	if err := service.Save(context.Background(), next); err != nil {
		t.Fatalf("second Save() error = %v", err)
	}
	got, found, err = service.Load(context.Background())
	if err != nil || !found {
		t.Fatalf("Load() after replace = %+v found=%v err=%v", got, found, err)
	}
	if got.Phase != townstate.PhaseCountdown || len(got.Enemies) != 3 {
		t.Fatalf("replacement did not win atomically: %+v", got)
	}

	var rows int
	if err := db.QueryRow(`SELECT COUNT(*) FROM world_state WHERE key = ?`, townstate.StateKey).Scan(&rows); err != nil {
		t.Fatalf("count world_state: %v", err)
	}
	if rows != 1 {
		t.Fatalf("world_state rows = %d, want exactly one timeline row", rows)
	}
}

func TestLoadReturnsNotFoundBeforeTheFirstSave(t *testing.T) {
	db := openDatabase(t)
	service, err := townstate.New(townstate.Options{DB: db, Clock: clock.NewFake(baseTime)})
	if err != nil {
		t.Fatalf("townstate.New() error = %v", err)
	}
	state, found, err := service.Load(context.Background())
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if found || state.Version != 0 {
		t.Fatalf("first Load() = %+v found=%v, want an empty miss", state, found)
	}
}

func TestValidateRejectsMalformedTimelines(t *testing.T) {
	validSlot := townstate.EnemySlot{
		Slot: 0, ContentID: "grunt", Post: [3]float64{0, 0, 0}, Alive: true, Health: 10,
	}
	cases := map[string]townstate.State{
		"unsupported version": {
			Version: 2, Phase: townstate.PhaseActive,
		},
		"unknown phase": {
			Version: townstate.StateVersion, Phase: "paused",
		},
		"active with deadline": {
			Version: townstate.StateVersion, Phase: townstate.PhaseActive, RespawnAtMS: 1,
		},
		"countdown without deadline": {
			Version: townstate.StateVersion, Phase: townstate.PhaseCountdown,
		},
		"duplicate slot": {
			Version: townstate.StateVersion, Phase: townstate.PhaseActive,
			Enemies: []townstate.EnemySlot{validSlot, validSlot},
		},
		"bad content id": {
			Version: townstate.StateVersion, Phase: townstate.PhaseActive,
			Enemies: []townstate.EnemySlot{{Slot: 0, ContentID: "../escape", Alive: true, Health: 1}},
		},
		"alive without health": {
			Version: townstate.StateVersion, Phase: townstate.PhaseActive,
			Enemies: []townstate.EnemySlot{{Slot: 0, ContentID: "grunt", Alive: true}},
		},
		"dead with health": {
			Version: townstate.StateVersion, Phase: townstate.PhaseActive,
			Enemies: []townstate.EnemySlot{{Slot: 0, ContentID: "grunt", Health: 5}},
		},
	}
	for name, state := range cases {
		if err := townstate.Validate(state); !errors.Is(err, townstate.ErrInvalidState) &&
			!errors.Is(err, townstate.ErrUnsupportedVersion) {
			t.Fatalf("%s: Validate() error = %v, want a stable validation error", name, err)
		}
	}
	if err := townstate.Validate(townstate.State{
		Version: townstate.StateVersion, Phase: townstate.PhaseActive,
		Enemies: []townstate.EnemySlot{validSlot},
	}); err != nil {
		t.Fatalf("valid state rejected: %v", err)
	}
}
