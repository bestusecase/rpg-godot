package api_test

import (
	"net/http"
	"testing"
)

func (f *fixture) characterSessionToken(t *testing.T, emailAddress string) string {
	t.Helper()
	f.registerVerified(t, emailAddress)
	status, _, body := f.login(t, emailAddress, testPassword, "203.0.113.10")
	if status != http.StatusOK {
		t.Fatalf("login status = %d (body %s)", status, body)
	}
	token, _ := decodeBody(t, body)["token"].(string)
	if token == "" {
		t.Fatal("login response has no token")
	}
	return token
}

func (f *fixture) createCharacter(t *testing.T, token, name, colour string) int64 {
	t.Helper()
	status, _, body := f.authedPost(t, "/api/v1/characters/create", token, map[string]string{
		"name":       name,
		"body_color": colour,
	})
	if status != http.StatusCreated {
		t.Fatalf("create character %q status = %d (body %s)", name, status, body)
	}
	character, ok := decodeBody(t, body)["character"].(map[string]any)
	if !ok {
		t.Fatalf("create response has no character: %s", body)
	}
	return int64(character["id"].(float64))
}

func TestCharacterRosterLifecycle(t *testing.T) {
	f := newFixture(t)
	token := f.characterSessionToken(t, "player@example.com")

	first := f.createCharacter(t, token, "Aria", "#AABBCC")
	f.createCharacter(t, token, "Boromir", "#445566")
	third := f.createCharacter(t, token, "Élodie", "#778899")

	status, _, body := f.authedPost(t, "/api/v1/characters/list", token, map[string]string{})
	if status != http.StatusOK {
		t.Fatalf("list status = %d (body %s)", status, body)
	}
	listed := decodeBody(t, body)
	characters := listed["characters"].([]any)
	if len(characters) != 3 {
		t.Fatalf("characters = %d, want 3", len(characters))
	}
	if listed["status"] != "ok" || int(listed["limit"].(float64)) != 3 {
		t.Fatalf("list response = %v", listed)
	}
	if int64(listed["selected_id"].(float64)) != first {
		t.Fatalf("selected_id = %v, want the first character %d", listed["selected_id"], first)
	}
	if characters[2].(map[string]any)["name"] != "Élodie" {
		t.Fatalf("third character = %v", characters[2])
	}

	status, _, body = f.authedPost(t, "/api/v1/characters/select", token, map[string]int64{
		"character_id": third,
	})
	if status != http.StatusOK || decodeBody(t, body)["status"] != "selected" {
		t.Fatalf("select status = %d (body %s)", status, body)
	}

	status, _, body = f.authedPost(t, "/api/v1/characters/delete", token, map[string]any{
		"character_id": first,
		"name":         "Aria",
	})
	if status != http.StatusOK {
		t.Fatalf("delete status = %d (body %s)", status, body)
	}
	deleted := decodeBody(t, body)
	if deleted["status"] != "deleted" || deleted["name"] != "Aria" {
		t.Fatalf("delete response = %v", deleted)
	}

	status, _, body = f.authedPost(t, "/api/v1/characters/list", token, map[string]string{})
	if status != http.StatusOK {
		t.Fatalf("list status = %d (body %s)", status, body)
	}
	if got := len(decodeBody(t, body)["characters"].([]any)); got != 2 {
		t.Fatalf("characters after delete = %d, want 2", got)
	}

	var audits int
	if err := f.db.QueryRow(`SELECT COUNT(*) FROM character_audit_log WHERE action = 'delete'`).Scan(&audits); err != nil {
		t.Fatalf("count audit rows: %v", err)
	}
	if audits != 1 {
		t.Fatalf("audit rows = %d, want 1", audits)
	}
	var archived int
	if err := f.db.QueryRow(`SELECT COUNT(*) FROM dead_characters`).Scan(&archived); err != nil {
		t.Fatalf("count dead archive: %v", err)
	}
	if archived != 0 {
		t.Fatalf("dead archive rows = %d, want 0", archived)
	}
}

func TestCharacterErrorsAreStableAndClear(t *testing.T) {
	f := newFixture(t)
	token := f.characterSessionToken(t, "player@example.com")

	status, _, body := f.authedPost(t, "/api/v1/characters/create", token, map[string]string{
		"name":       "ab",
		"body_color": "#112233",
	})
	if status != http.StatusBadRequest || decodeBody(t, body)["status"] != "invalid_character_name" {
		t.Fatalf("invalid name = %d (body %s)", status, body)
	}

	status, _, body = f.authedPost(t, "/api/v1/characters/create", token, map[string]string{
		"name":       "Aria",
		"body_color": "rgb(1,2,3)",
	})
	if status != http.StatusBadRequest || decodeBody(t, body)["status"] != "invalid_body_color" {
		t.Fatalf("invalid colour = %d (body %s)", status, body)
	}

	f.createCharacter(t, token, "Aria", "#112233")
	status, _, body = f.authedPost(t, "/api/v1/characters/create", token, map[string]string{
		"name":       "ARIA",
		"body_color": "#445566",
	})
	if status != http.StatusConflict || decodeBody(t, body)["status"] != "duplicate_character_name" {
		t.Fatalf("duplicate name = %d (body %s)", status, body)
	}

	f.createCharacter(t, token, "Beta", "#445566")
	f.createCharacter(t, token, "Gamma", "#778899")
	status, _, body = f.authedPost(t, "/api/v1/characters/create", token, map[string]string{
		"name":       "Delta",
		"body_color": "#112233",
	})
	if status != http.StatusConflict || decodeBody(t, body)["status"] != "character_limit" {
		t.Fatalf("character limit = %d (body %s)", status, body)
	}

	var ariaID int64
	if err := f.db.QueryRow(`SELECT id FROM living_characters WHERE name = 'Aria'`).Scan(&ariaID); err != nil {
		t.Fatalf("read character id: %v", err)
	}
	status, _, body = f.authedPost(t, "/api/v1/characters/delete", token, map[string]any{
		"character_id": ariaID,
		"name":         "Not Aria",
	})
	if status != http.StatusBadRequest || decodeBody(t, body)["status"] != "name_mismatch" {
		t.Fatalf("name mismatch = %d (body %s)", status, body)
	}

	status, _, body = f.authedPost(t, "/api/v1/characters/delete", token, map[string]any{
		"character_id": 9999,
		"name":         "Aria",
	})
	if status != http.StatusNotFound || decodeBody(t, body)["status"] != "character_not_found" {
		t.Fatalf("not found = %d (body %s)", status, body)
	}
}

func TestCharacterEndpointsRequireAnAuthenticatedSession(t *testing.T) {
	f := newFixture(t)

	for _, path := range []string{
		"/api/v1/characters/list",
		"/api/v1/characters/create",
		"/api/v1/characters/select",
		"/api/v1/characters/delete",
	} {
		status, _, body := f.post(t, path, map[string]string{}, nil)
		if status != http.StatusUnauthorized {
			t.Fatalf("%s status = %d, want 401 (body %s)", path, status, body)
		}
		if got := decodeBody(t, body)["status"]; got != "invalid_session" {
			t.Fatalf("%s status body = %v, want invalid_session", path, got)
		}
	}
}
