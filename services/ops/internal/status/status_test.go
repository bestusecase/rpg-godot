package status

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/ops/internal/config"
)

func TestReadDeployReport(t *testing.T) {
	dir := t.TempDir()
	document := `{
  "schema_version": 1,
  "sequence": 4,
  "active": {
    "branch": "main", "version": "1.9.0", "commit": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "path": "/packs/a", "valid": true, "activated_at": "2026-12-01T12:00:00Z"
  },
  "previous": {
    "branch": "main", "version": "1.8.0", "commit": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    "path": "/packs/b", "valid": true, "activated_at": "2026-12-01T11:00:00Z"
  },
  "staged": {
    "feat/z": {"branch": "feat/z", "version": "2.0.0", "commit": "cccccccccccccccccccccccccccccccccccccccc", "valid": false, "errors": ["bad"]},
    "feat/a": {"branch": "feat/a", "version": "1.9.1", "commit": "dddddddddddddddddddddddddddddddddddddddd", "valid": true}
  },
  "main_outcome": "activated",
  "last_poll_at": "2026-12-01T12:00:00Z"
}`
	if err := os.WriteFile(filepath.Join(dir, "state.json"), []byte(document), 0o600); err != nil {
		t.Fatal(err)
	}
	report := readDeployReport(dir)
	if report.Status != "ok" {
		t.Fatalf("status = %q (%s)", report.Status, report.Error)
	}
	if report.Sequence != 4 {
		t.Fatalf("sequence = %d", report.Sequence)
	}
	if report.Active == nil || report.Active.Version != "1.9.0" {
		t.Fatalf("active = %+v", report.Active)
	}
	if report.Previous == nil || report.Previous.Version != "1.8.0" {
		t.Fatalf("previous = %+v", report.Previous)
	}
	if len(report.Staged) != 2 || report.Staged[0].Branch != "feat/a" {
		t.Fatalf("staged not sorted: %+v", report.Staged)
	}
	if report.LastPollAt == nil || !report.LastPollAt.Equal(time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)) {
		t.Fatalf("last poll = %v", report.LastPollAt)
	}
}

func TestReadDeployReportMissingStateIsEmpty(t *testing.T) {
	report := readDeployReport(t.TempDir())
	if report.Status != "ok" {
		t.Fatalf("status = %q", report.Status)
	}
	if report.Active != nil || report.Previous != nil || len(report.Staged) != 0 {
		t.Fatalf("unexpected state: %+v", report)
	}
}

func TestMigrationsReport(t *testing.T) {
	current := 8
	latest := 8
	auth := AuthReport{Status: "ok", Schema: SchemaReport{CurrentVersion: &current, LatestVersion: &latest}}
	db := DatabaseReport{Schema: SchemaReport{Status: "ok", CurrentVersion: &current}}
	report := migrationsReport(auth, db)
	if report.Status != "ok" {
		t.Fatalf("status = %q", report.Status)
	}

	behind := 7
	db.Schema.CurrentVersion = &behind
	report = migrationsReport(auth, db)
	if report.Status != "behind" {
		t.Fatalf("status = %q", report.Status)
	}

	db.Schema.Status = "incomplete"
	report = migrationsReport(auth, db)
	if report.Status != "incomplete" {
		t.Fatalf("status = %q", report.Status)
	}
}

func TestAutosaveReportStaleWithActivePlayer(t *testing.T) {
	players := 1
	saved := time.Now().Add(-2 * time.Minute)
	age := 120.0
	game := GameReport{
		Status:                "ok",
		ConnectedPlayers:      &players,
		ConnectedPlayersKnown: true,
		Autosave: GameAutosave{
			CharacterIntervalSeconds: 10,
			TownIntervalSeconds:      5,
			CharacterLastSavedAt:     &saved,
			CharacterAgeSeconds:      &age,
		},
	}
	report := autosaveReport(game, 45*time.Second)
	if report.Status != "stale" {
		t.Fatalf("status = %q", report.Status)
	}
	if report.Character.Status != "stale" {
		t.Fatalf("character = %q", report.Character.Status)
	}
}

func TestAutosaveReportIdleWithNoPlayers(t *testing.T) {
	players := 0
	game := GameReport{
		Status:                "ok",
		ConnectedPlayers:      &players,
		ConnectedPlayersKnown: true,
		Autosave: GameAutosave{
			CharacterIntervalSeconds: 10,
			TownIntervalSeconds:      5,
		},
	}
	report := autosaveReport(game, 45*time.Second)
	if report.Status != "ok" || report.Character.Status != "idle" {
		t.Fatalf("report = %+v", report)
	}
}

func TestContentReportPrefersGameServer(t *testing.T) {
	game := GameReport{Content: ContentVersion{Version: "2.0.0"}}
	deployVersion := "1.9.0"
	deploy := DeployReport{Active: &DeployPack{Version: deployVersion}}
	database := DatabaseReport{Content: DatabaseContent{ActiveVersion: &deployVersion}}
	report := contentReport(game, deploy, database)
	if report.Status != "ok" || report.Source != "game_server" || *report.ActiveVersion != "2.0.0" {
		t.Fatalf("report = %+v", report)
	}
}

func TestCollectFailsClosedWhenPlayersMissing(t *testing.T) {
	address, stop := startFakeAdmin(t, map[string]any{
		"build":       "0.1.0",
		"max_players": 4,
	})
	defer stop()

	report, code := Collect(context.Background(), Options{
		Status: config.Status{
			AuthURL:         "http://127.0.0.1:1",
			GameAdmin:       address,
			AuthTimeout:     "200ms",
			GameTimeout:     "1s",
			DatabaseTimeout: "200ms",
		},
	})
	if code != ExitUnknownPlayers {
		t.Fatalf("exit = %d, want %d", code, ExitUnknownPlayers)
	}
	if report.ConnectedPlayersKnown {
		t.Fatal("players must be unknown")
	}
	if report.ConnectedPlayers != nil {
		t.Fatalf("players = %v, want nil", *report.ConnectedPlayers)
	}
	if report.Overall != OverallFailed {
		t.Fatalf("overall = %q", report.Overall)
	}
	if report.Liveness != "ok" {
		t.Fatalf("liveness = %q, want ok", report.Liveness)
	}
	if report.Readiness.Status != "failed" {
		t.Fatalf("readiness = %q, want failed", report.Readiness.Status)
	}
	if report.Readiness.Checks["game_server"] != "error" {
		t.Fatalf("game readiness = %q, want error", report.Readiness.Checks["game_server"])
	}
}

func TestCollectReportsZeroPlayersAsKnown(t *testing.T) {
	address, stop := startFakeAdmin(t, map[string]any{
		"players":     0,
		"build":       "0.1.0",
		"max_players": 4,
	})
	defer stop()

	report, code := Collect(context.Background(), Options{
		Status: config.Status{
			AuthURL:         "http://127.0.0.1:1",
			GameAdmin:       address,
			AuthTimeout:     "200ms",
			GameTimeout:     "1s",
			DatabaseTimeout: "200ms",
		},
	})
	// Auth is deliberately unreachable, so the report is degraded, but the
	// player count is known and must be zero, not unknown.
	if code != ExitDegraded {
		t.Fatalf("exit = %d, want %d", code, ExitDegraded)
	}
	if !report.ConnectedPlayersKnown || report.ConnectedPlayers == nil {
		t.Fatal("players must be known")
	}
	if *report.ConnectedPlayers != 0 {
		t.Fatalf("players = %d", *report.ConnectedPlayers)
	}
}

func startFakeAdmin(t *testing.T, payload map[string]any) (string, func()) {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				reader := bufio.NewReader(conn)
				if _, err := reader.ReadString('\n'); err != nil {
					return
				}
				body := map[string]any{"ok": true, "command": "status", "status": payload}
				raw, _ := json.Marshal(body)
				fmt.Fprintf(conn, "%s%s\n", adminResponsePrefix, raw)
			}(conn)
		}
	}()
	stop := func() {
		_ = listener.Close()
		<-done
	}
	return listener.Addr().String(), stop
}

func TestParseSQLiteTime(t *testing.T) {
	for _, input := range []string{
		"2026-12-01T12:00:00Z",
		"2026-12-01T12:00:00.123Z",
		"2026-12-01T12:00:00.123456789Z",
	} {
		if parsed := parseSQLiteTime(input); parsed == nil {
			t.Fatalf("failed to parse %q", input)
		}
	}
	if parsed := parseSQLiteTime("not a time"); parsed != nil {
		t.Fatalf("parsed invalid time as %v", parsed)
	}
}

func TestGameReadinessDegradedFailsClosed(t *testing.T) {
	address, stop := startFakeAdmin(t, map[string]any{
		"players": 0,
		"health": map[string]any{
			"liveness":  "ok",
			"readiness": "degraded",
			"checks":    map[string]string{"content": "unavailable"},
		},
	})
	defer stop()

	report, code := Collect(context.Background(), Options{
		Status: config.Status{
			AuthURL:         "http://127.0.0.1:1",
			GameAdmin:       address,
			AuthTimeout:     "200ms",
			GameTimeout:     "1s",
			DatabaseTimeout: "200ms",
		},
	})
	if code != ExitDegraded {
		t.Fatalf("exit = %d, want %d", code, ExitDegraded)
	}
	if report.GameServer.Status != "degraded" {
		t.Fatalf("game status = %q, want degraded", report.GameServer.Status)
	}
	if report.Readiness.Checks["game_server"] != "error" {
		t.Fatalf("readiness = %+v", report.Readiness)
	}
}
