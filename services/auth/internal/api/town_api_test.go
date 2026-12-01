package api_test

import (
	"net/http"
	"testing"
	"time"
)

func townTimeline(deadline int64) map[string]any {
	return map[string]any{
		"version":       1,
		"phase":         "countdown",
		"respawn_at_ms": deadline,
		"enemies": []map[string]any{
			{"slot": 0, "content_id": "summoner", "post": []float64{8, 0.05, 1}, "alive": false, "health": 0},
			{"slot": 1, "content_id": "grunt", "post": []float64{3, 0.05, -2}, "alive": false, "health": 0},
		},
	}
}

func TestTownTimelineRoundTripsThroughSQLite(t *testing.T) {
	f := newFixture(t)

	status, _, body := f.post(t, "/api/v1/game/town/load", map[string]any{
		"server_id": "api-test",
	}, nil)
	if status != http.StatusOK {
		t.Fatalf("first load status = %d (body %s)", status, body)
	}
	if decodeBody(t, body)["found"] != false {
		t.Fatalf("first load = %s, want found:false", body)
	}

	deadline := baseTime.Add(time.Minute).UnixMilli()
	status, _, body = f.post(t, "/api/v1/game/town/save", map[string]any{
		"server_id": "api-test",
		"town":      townTimeline(deadline),
	}, nil)
	if status != http.StatusOK || decodeBody(t, body)["status"] != "saved" {
		t.Fatalf("save = %d %s", status, body)
	}

	status, _, body = f.post(t, "/api/v1/game/town/load", map[string]any{
		"server_id": "api-test",
	}, nil)
	if status != http.StatusOK {
		t.Fatalf("load status = %d (body %s)", status, body)
	}
	loaded := decodeBody(t, body)
	town, ok := loaded["town"].(map[string]any)
	if !ok || loaded["found"] != true {
		t.Fatalf("load = %s, want found town", body)
	}
	if town["phase"] != "countdown" || int64(town["respawn_at_ms"].(float64)) != deadline {
		t.Fatalf("town = %v, want the same phase and absolute deadline", town)
	}
	enemies := town["enemies"].([]any)
	if len(enemies) != 2 {
		t.Fatalf("enemies = %d, want 2", len(enemies))
	}

	var stored int
	if err := f.db.QueryRow(`SELECT COUNT(*) FROM world_state WHERE key = 'town_timeline'`).Scan(&stored); err != nil {
		t.Fatalf("count world_state: %v", err)
	}
	if stored != 1 {
		t.Fatalf("world_state town rows = %d, want 1", stored)
	}
}

func TestTownEndpointsRejectInvalidTimelines(t *testing.T) {
	f := newFixture(t)

	broken := townTimeline(0)
	broken["phase"] = "paused"
	status, _, body := f.post(t, "/api/v1/game/town/save", map[string]any{"town": broken}, nil)
	if status != http.StatusBadRequest || decodeBody(t, body)["status"] != "invalid_town_state" {
		t.Fatalf("invalid town = %d %s, want 400 invalid_town_state", status, body)
	}

	future := townTimeline(1)
	future["version"] = 2
	status, _, body = f.post(t, "/api/v1/game/town/save", map[string]any{"town": future}, nil)
	if status != http.StatusConflict || decodeBody(t, body)["status"] != "unsupported_town_state_version" {
		t.Fatalf("future version = %d %s, want 409 unsupported_town_state_version", status, body)
	}

	status, _, body = f.post(t, "/api/v1/game/town/load", map[string]any{}, nil)
	if status != http.StatusOK || decodeBody(t, body)["found"] != false {
		t.Fatalf("load after rejected saves = %d %s, want still empty", status, body)
	}
}
