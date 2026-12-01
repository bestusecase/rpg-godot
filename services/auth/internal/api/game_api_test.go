package api_test

import (
	"net/http"
	"testing"
)

func (f *fixture) issueGameToken(t *testing.T, sessionToken string) string {
	t.Helper()
	status, _, body := f.authedPost(t, "/api/v1/game-token", sessionToken, struct{}{})
	if status != http.StatusOK {
		t.Fatalf("game-token status = %d (body %s)", status, body)
	}
	token, _ := decodeBody(t, body)["token"].(string)
	if token == "" {
		t.Fatal("game-token response has no token")
	}
	return token
}

func (f *fixture) enterGame(t *testing.T, gameToken string, characterID int64) (int, map[string]any) {
	t.Helper()
	status, _, body := f.post(t, "/api/v1/game/enter", map[string]any{
		"game_token":   gameToken,
		"character_id": characterID,
		"protocol":     1,
		"server_id":    "api-test",
	}, nil)
	return status, decodeBody(t, body)
}

func gameCharacter(t *testing.T, response map[string]any) map[string]any {
	t.Helper()
	character, ok := response["character"].(map[string]any)
	if !ok {
		t.Fatalf("response has no character: %v", response)
	}
	return character
}

func gameRunToken(t *testing.T, response map[string]any) string {
	t.Helper()
	token, _ := response["token"].(string)
	if token == "" {
		t.Fatalf("game entry response has no run token: %v", response)
	}
	return token
}

func gameState(health float64) map[string]any {
	return map[string]any{
		"health":               health,
		"position":             []float64{4.5, 0.05, 6.5},
		"equipped_weapon_id":   "bow",
		"skill_cooldowns":      map[string]int64{"evasive_shot": 1_800_000_000_000},
		"dodge_charges":        1,
		"dodge_recharge_at_ms": 1_800_000_001_000,
		"dodge_cooldown_at_ms": 1_800_000_002_000,
		"last_combat_at_ms":    1_799_999_990_000,
		"deaths":               2,
		"played_seconds":       31.5,
	}
}

func TestGameEntryRejectsIncompatibleProtocolBeforeConsumingTheToken(t *testing.T) {
	f := newFixture(t)
	sessionToken := f.characterSessionToken(t, "protocol@example.com")
	characterID := f.createCharacter(t, sessionToken, "Ayla", "#aabbcc")
	gameToken := f.issueGameToken(t, sessionToken)

	status, _, body := f.post(t, "/api/v1/game/enter", map[string]any{
		"game_token": gameToken, "character_id": characterID,
		"protocol": 2, "server_id": "api-test",
	}, nil)
	if status != http.StatusConflict {
		t.Fatalf("incompatible protocol status = %d, want 409 (body %s)", status, body)
	}
	if decodeBody(t, body)["status"] != "incompatible_protocol" {
		t.Fatalf("incompatible protocol body = %s", body)
	}

	// The rejected attempt must not have consumed the one-shot token.
	status, entered := f.enterGame(t, gameToken, characterID)
	if status != http.StatusOK {
		t.Fatalf("entry after protocol rejection status = %d, want 200 (%v)", status, entered)
	}
}

func TestGameEntryRejectsInvalidTokenBeforeAttaching(t *testing.T) {
	f := newFixture(t)
	sessionToken := f.characterSessionToken(t, "badtoken@example.com")
	characterID := f.createCharacter(t, sessionToken, "Ayla", "#aabbcc")

	status, body := f.enterGame(t, "not-a-game-token", characterID)
	if status != http.StatusUnauthorized || body["status"] != "invalid_game_token" {
		t.Fatalf("invalid token = %d %v, want 401 invalid_game_token", status, body)
	}
	var leases int
	if err := f.db.QueryRow(`SELECT COUNT(*) FROM active_game_characters`).Scan(&leases); err != nil {
		t.Fatalf("count active characters: %v", err)
	}
	if leases != 0 {
		t.Fatalf("active characters after invalid token = %d, want 0", leases)
	}
}

func TestGameSaveSwitchLeavePersistsDurableState(t *testing.T) {
	f := newFixture(t)
	sessionToken := f.characterSessionToken(t, "state@example.com")
	first := f.createCharacter(t, sessionToken, "Ayla", "#aabbcc")
	second := f.createCharacter(t, sessionToken, "Bran", "#112233")

	enteredStatus, entered := f.enterGame(t, f.issueGameToken(t, sessionToken), first)
	if enteredStatus != http.StatusOK || entered["status"] != "entered" {
		t.Fatalf("entry = %d %v", enteredStatus, entered)
	}
	runToken := gameRunToken(t, entered)
	if int64(gameCharacter(t, entered)["id"].(float64)) != first {
		t.Fatalf("entered character = %v, want %d", gameCharacter(t, entered)["id"], first)
	}

	// A second live character for the account is rejected while the first is
	// online, even with a fresh single-use game token.
	status, secondEntry := f.enterGame(t, f.issueGameToken(t, sessionToken), second)
	if status != http.StatusConflict || secondEntry["status"] != "character_online" {
		t.Fatalf("second entry = %d %v, want 409 character_online", status, secondEntry)
	}

	// Save durable state. Unknown transient keys are ignored, not stored.
	var raw []byte
	state := gameState(61.5)
	state["combo_index"] = 3
	state["animation"] = "attack_2"
	state["input_buffer"] = []int{1, 2, 3}
	status, _, raw = f.authedPost(t, "/api/v1/game/save", runToken, map[string]any{"state": state})
	if status != http.StatusOK || decodeBody(t, raw)["status"] != "saved" {
		t.Fatalf("save = %d %s", status, raw)
	}
	savedState := gameCharacter(t, decodeBody(t, raw))["state"].(map[string]any)
	for _, transient := range []string{"combo_index", "animation", "input_buffer"} {
		if _, ok := savedState[transient]; ok {
			t.Fatalf("saved state exposes transient key %q: %v", transient, savedState)
		}
	}

	// Leave releases the lease, and a fresh entry sees the same durable state.
	status, _, raw = f.authedPost(t, "/api/v1/game/leave", runToken, map[string]any{"state": state})
	if status != http.StatusOK || decodeBody(t, raw)["status"] != "left" {
		t.Fatalf("leave = %d %s", status, raw)
	}
	status, reentered := f.enterGame(t, f.issueGameToken(t, sessionToken), first)
	if status != http.StatusOK {
		t.Fatalf("re-entry = %d %v", status, reentered)
	}
	restored := gameCharacter(t, reentered)["state"].(map[string]any)
	if restored["health"].(float64) != 61.5 || restored["equipped_weapon_id"] != "bow" {
		t.Fatalf("restored state = %v", restored)
	}
	if restored["dodge_charges"].(float64) != 1 || restored["deaths"].(float64) != 2 {
		t.Fatalf("restored lifetime state = %v", restored)
	}
	if restored["played_seconds"].(float64) != 31.5 {
		t.Fatalf("restored played_seconds = %v", restored["played_seconds"])
	}
	if restored["last_combat_at_ms"].(float64) != 1_799_999_990_000 {
		t.Fatalf("restored last_combat_at_ms = %v", restored["last_combat_at_ms"])
	}
	runToken = gameRunToken(t, reentered)

	// Switching saves the outgoing body and attaches the selected character in
	// one transaction.
	status, _, raw = f.authedPost(t, "/api/v1/game/switch", runToken, map[string]any{
		"character_id": second,
		"state":        gameState(44),
	})
	if status != http.StatusOK || decodeBody(t, raw)["status"] != "switched" {
		t.Fatalf("switch = %d %s", status, raw)
	}
	switched := gameCharacter(t, decodeBody(t, raw))
	if int64(switched["id"].(float64)) != second || switched["name"] != "Bran" {
		t.Fatalf("switched character = %v", switched)
	}
	var outgoingHealth float64
	if err := f.db.QueryRow(`SELECT health FROM living_characters WHERE id = ?`, first).
		Scan(&outgoingHealth); err != nil {
		t.Fatalf("read outgoing character: %v", err)
	}
	if outgoingHealth != 44 {
		t.Fatalf("outgoing health = %v, want the switched-away 44", outgoingHealth)
	}
}

func TestGameEndpointsRejectInvalidStateAndRunToken(t *testing.T) {
	f := newFixture(t)
	sessionToken := f.characterSessionToken(t, "invalidstate@example.com")
	characterID := f.createCharacter(t, sessionToken, "Ayla", "#aabbcc")
	status, entered := f.enterGame(t, f.issueGameToken(t, sessionToken), characterID)
	if status != http.StatusOK {
		t.Fatalf("entry = %d %v", status, entered)
	}
	runToken := gameRunToken(t, entered)

	broken := gameState(10)
	broken["equipped_weapon_id"] = "../escape"
	status, _, body := f.authedPost(t, "/api/v1/game/save", runToken, map[string]any{"state": broken})
	if status != http.StatusBadRequest || decodeBody(t, body)["status"] != "invalid_game_state" {
		t.Fatalf("invalid state = %d %s, want 400 invalid_game_state", status, body)
	}

	status, _, body = f.authedPost(t, "/api/v1/game/save", "bogus-run-token", map[string]any{
		"state": gameState(10),
	})
	if status != http.StatusUnauthorized || decodeBody(t, body)["status"] != "invalid_game_token" {
		t.Fatalf("invalid run token = %d %s, want 401 invalid_game_token", status, body)
	}
}
