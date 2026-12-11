package api_test

import (
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/gamesession"
)

// TestHTTPSFullJourneyThroughCharacterManagement is the auth/portal integration
// scenario. It runs the real handler stack, real temporary SQLite database, and
// the recording fake email provider behind a real TLS listener, then drives the
// public HTTPS API through registration, verification, login, session
// validation, password reset, and character management. Every assertion
// observes an HTTP response, never a private service method.
func TestHTTPSFullJourneyThroughCharacterManagement(t *testing.T) {
	f := newTLSFixture(t)
	if !strings.HasPrefix(f.server.URL, "https://") {
		t.Fatalf("fixture URL = %q, want an HTTPS listener", f.server.URL)
	}

	const address = "journey@example.com"
	const oldPassword = testPassword
	const newPassword = "replacement horse battery staple"

	accountID := f.registerVerified(t, address)
	if accountID <= 0 {
		t.Fatalf("account id = %d, want a real account", accountID)
	}

	// Verification mailed a one-time code; login and the session endpoint are
	// the HTTPS gate the launcher uses before opening the game.
	status, _, body := f.login(t, address, oldPassword, "203.0.113.10")
	if status != http.StatusOK {
		t.Fatalf("login status = %d (body %s)", status, body)
	}
	if strings.Contains(string(body), oldPassword) {
		t.Fatal("login response contains the password")
	}
	session := decodeBody(t, body)["token"].(string)
	status, _, body = f.authedPost(t, "/api/v1/session", session, struct{}{})
	if status != http.StatusOK || decodeBody(t, body)["status"] != "valid" {
		t.Fatalf("session validation = %d (body %s)", status, body)
	}

	// The reset request is generic, the emailed code is single use, and
	// completion revokes the old session.
	status, _, body = f.requestReset(t, address, "203.0.113.10")
	if status != http.StatusAccepted {
		t.Fatalf("reset request status = %d (body %s)", status, body)
	}
	messages := f.mail.Messages()
	code := resetCode(t, messages[len(messages)-1])
	status, _, body = f.completeReset(t, code, newPassword, "203.0.113.10")
	if status != http.StatusOK {
		t.Fatalf("reset completion status = %d (body %s)", status, body)
	}
	status, _, body = f.authedPost(t, "/api/v1/session", session, struct{}{})
	if status != http.StatusUnauthorized {
		t.Fatalf("reset kept the old session alive: %d (body %s)", status, body)
	}
	status, _, body = f.completeReset(t, code, newPassword, "203.0.113.10")
	if status != http.StatusBadRequest {
		t.Fatalf("reused reset token status = %d (body %s), want 400", status, body)
	}
	if status, _, _ := f.login(t, address, oldPassword, "203.0.113.11"); status != http.StatusUnauthorized {
		t.Fatalf("old password login status = %d, want 401", status)
	}
	status, _, body = f.login(t, address, newPassword, "203.0.113.12")
	if status != http.StatusOK {
		t.Fatalf("new password login status = %d (body %s)", status, body)
	}
	session = decodeBody(t, body)["token"].(string)

	// Three living characters fill the account roster, and the game API can
	// attach one of them with a single-use handoff token.
	ayla := f.createCharacter(t, session, "Ayla", "#aabbcc")
	f.createCharacter(t, session, "Bran", "#112233")
	f.createCharacter(t, session, "Cyra", "#445566")
	status, _, body = f.authedPost(t, "/api/v1/characters/list", session, struct{}{})
	if status != http.StatusOK {
		t.Fatalf("roster status = %d (body %s)", status, body)
	}
	roster := decodeBody(t, body)
	if got := len(roster["characters"].([]any)); got != 3 || int(roster["limit"].(float64)) != 3 {
		t.Fatalf("roster = %v, want three living characters and limit 3", roster)
	}

	status, entered := f.enterGame(t, f.issueGameToken(t, session), ayla)
	if status != http.StatusOK {
		t.Fatalf("character entry = %d %v", status, entered)
	}
	if gameRunToken(t, entered) == "" {
		t.Fatal("character entry has no run token")
	}
}

// lobbyOpen opens a lobby for the session and returns the lobby token and the
// opening response.
func (f *fixture) lobbyOpen(t *testing.T, session string) (string, map[string]any) {
	t.Helper()
	status, _, body := f.post(t, "/api/v1/game/lobby", map[string]any{
		"game_token": f.issueGameToken(t, session), "protocol": 1, "server_id": "journey",
	}, nil)
	if status != http.StatusOK {
		t.Fatalf("lobby open = %d (body %s)", status, body)
	}
	opened := decodeBody(t, body)
	return opened["lobby_token"].(string), opened
}

func rosterNames(t *testing.T, response map[string]any) []string {
	t.Helper()
	var names []string
	for _, entry := range response["characters"].([]any) {
		names = append(names, entry.(map[string]any)["name"].(string))
	}
	return names
}

func requireRoster(t *testing.T, response map[string]any, selected string, names ...string) {
	t.Helper()
	got := rosterNames(t, response)
	if strings.Join(got, ",") != strings.Join(names, ",") {
		t.Fatalf("roster = %v, want %v", got, names)
	}
	var selectedName string
	for _, entry := range response["characters"].([]any) {
		character := entry.(map[string]any)
		if int64(character["id"].(float64)) == int64(response["selected_id"].(float64)) {
			selectedName = character["name"].(string)
		}
	}
	if selectedName != selected {
		t.Fatalf("selected = %q, want %q (response %v)", selectedName, selected, response)
	}
}

// TestHTTPSLobbyJourneyAndRefusals drives the whole character-lobby lifecycle
// over the real HTTPS stack, then proves each way a lobby token dies is refused
// with its stable reason. The character service is the only validator: the
// lobby forwards the name and colour and relays its verdict. Clock arithmetic
// is covered at the service level in lobby_api_test.go; this advances the fake
// clock once, only to make one real token expire.
func TestHTTPSLobbyJourneyAndRefusals(t *testing.T) {
	f := newTLSFixture(t)
	const address = "lobby-journey@example.com"
	session := f.characterSessionToken(t, address)
	f.createCharacter(t, session, "Ayla", "#aabbcc")

	// Open, list, create, select, delete.
	lobby, opened := f.lobbyOpen(t, session)
	requireRoster(t, opened, "Ayla", "Ayla")
	if int(opened["limit"].(float64)) != 3 {
		t.Fatalf("lobby limit = %v, want 3", opened["limit"])
	}
	status, _, body := f.authedPost(t, "/api/v1/game/lobby/list", lobby, struct{}{})
	if status != http.StatusOK {
		t.Fatalf("lobby list = %d (body %s)", status, body)
	}
	requireRoster(t, decodeBody(t, body), "Ayla", "Ayla")

	// The character service alone validates: a bad name and colour are refused
	// with its statuses and leave the roster untouched.
	status, _, body = f.authedPost(t, "/api/v1/game/lobby/create", lobby, map[string]string{"name": "x", "body_color": "#112233"})
	if status != http.StatusBadRequest || decodeBody(t, body)["status"] != "invalid_character_name" {
		t.Fatalf("lobby create with a bad name = %d (body %s)", status, body)
	}
	status, _, body = f.authedPost(t, "/api/v1/game/lobby/create", lobby, map[string]string{"name": "Bran", "body_color": "nope!"})
	if status != http.StatusBadRequest || decodeBody(t, body)["status"] != "invalid_body_color" {
		t.Fatalf("lobby create with a bad colour = %d (body %s)", status, body)
	}

	status, _, body = f.authedPost(t, "/api/v1/game/lobby/create", lobby, map[string]string{"name": "Bran", "body_color": "#112233"})
	if status != http.StatusOK {
		t.Fatalf("lobby create Bran = %d (body %s)", status, body)
	}
	created := decodeBody(t, body)
	requireRoster(t, created, "Bran", "Ayla", "Bran")
	bran := int64(created["selected_id"].(float64))

	status, _, body = f.authedPost(t, "/api/v1/game/lobby/create", lobby, map[string]string{"name": "Cyra", "body_color": "#445566"})
	if status != http.StatusOK {
		t.Fatalf("lobby create Cyra = %d (body %s)", status, body)
	}
	cyra := int64(decodeBody(t, body)["selected_id"].(float64))
	status, _, body = f.authedPost(t, "/api/v1/game/lobby/create", lobby, map[string]string{"name": "Dara", "body_color": "#778899"})
	if status != http.StatusConflict {
		t.Fatalf("a fourth character = %d (body %s), want 409", status, body)
	}

	status, _, body = f.authedPost(t, "/api/v1/game/lobby/select", lobby, map[string]any{"character_id": bran})
	if status != http.StatusOK {
		t.Fatalf("lobby select = %d (body %s)", status, body)
	}
	requireRoster(t, decodeBody(t, body), "Bran", "Ayla", "Bran", "Cyra")

	status, _, body = f.authedPost(t, "/api/v1/game/lobby/delete", lobby, map[string]any{"character_id": bran, "name": "Bran"})
	if status != http.StatusOK {
		t.Fatalf("lobby delete = %d (body %s)", status, body)
	}
	afterDelete := decodeBody(t, body)
	if got := rosterNames(t, afterDelete); strings.Join(got, ",") != "Ayla,Cyra" {
		t.Fatalf("roster after delete = %v, want Ayla,Cyra", got)
	}

	// Enter with Cyra: the entered character and the saved selection agree.
	status, _, body = f.authedPost(t, "/api/v1/game/lobby/enter", lobby, map[string]any{"character_id": cyra, "protocol": 1, "server_id": "journey"})
	if status != http.StatusOK {
		t.Fatalf("lobby enter = %d (body %s)", status, body)
	}
	entered := decodeBody(t, body)
	if entered["status"] != "entered" || gameRunToken(t, entered) == "" {
		t.Fatalf("lobby enter response = %v", entered)
	}
	if character := gameCharacter(t, entered); int64(character["id"].(float64)) != cyra || character["name"] != "Cyra" {
		t.Fatalf("entered character = %v, want Cyra (%d)", character, cyra)
	}
	status, _, body = f.authedPost(t, "/api/v1/characters/list", session, struct{}{})
	if status != http.StatusOK || int64(decodeBody(t, body)["selected_id"].(float64)) != cyra {
		t.Fatalf("saved selection after entry = %d (body %s), want Cyra", status, body)
	}

	// Reuse: the entered lobby token is spent.
	f.expectLobbyRefusal(t, lobby, "invalid_lobby_token")

	// Expiry: a fresh lobby that outlives the one lifetime.
	expiring, _ := f.lobbyOpen(t, session)
	f.clock.Advance(gamesession.LobbyTTL + time.Second)
	f.expectLobbyRefusal(t, expiring, "lobby_expired")

	// Logout revocation.
	loggedOut, _ := f.lobbyOpen(t, session)
	if status, _, body := f.authedPost(t, "/api/v1/logout", session, struct{}{}); status != http.StatusOK {
		t.Fatalf("logout = %d (body %s)", status, body)
	}
	f.expectLobbyRefusal(t, loggedOut, "lobby_logged_out")

	// Reset revocation: sign in again, open, then reset the password.
	status, _, body = f.login(t, address, testPassword, "203.0.113.30")
	if status != http.StatusOK {
		t.Fatalf("login after logout = %d (body %s)", status, body)
	}
	session = decodeBody(t, body)["token"].(string)
	resetLobby, _ := f.lobbyOpen(t, session)
	if status, _, body := f.requestReset(t, address, "203.0.113.30"); status != http.StatusAccepted {
		t.Fatalf("reset request = %d (body %s)", status, body)
	}
	code := resetCode(t, f.mail.Messages()[len(f.mail.Messages())-1])
	if status, _, body := f.completeReset(t, code, "replacement password", "203.0.113.30"); status != http.StatusOK {
		t.Fatalf("reset complete = %d (body %s)", status, body)
	}
	f.expectLobbyRefusal(t, resetLobby, "lobby_reset")

	// A token from a second auth instance is unknown here.
	other := newTLSFixture(t)
	otherSession := other.characterSessionToken(t, "other-instance@example.com")
	other.createCharacter(t, otherSession, "Elan", "#aabbcc")
	foreign, _ := other.lobbyOpen(t, otherSession)
	f.expectLobbyRefusal(t, foreign, "invalid_lobby_token")
}
