package api_test

import (
	"net/http"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/gamesession"
)

// openTestLobby registers an account, creates one character, and opens a lobby.
func (f *fixture) openTestLobby(t *testing.T, emailAddress string) (sessionToken, lobbyToken string, opened map[string]any) {
	t.Helper()
	sessionToken = f.characterSessionToken(t, emailAddress)
	f.createCharacter(t, sessionToken, "Ayla", "#aabbcc")
	status, _, body := f.post(t, "/api/v1/game/lobby", map[string]any{
		"game_token": f.issueGameToken(t, sessionToken), "protocol": 1,
	}, nil)
	if status != http.StatusOK {
		t.Fatalf("open lobby = %d (body %s)", status, body)
	}
	opened = decodeBody(t, body)
	return sessionToken, opened["lobby_token"].(string), opened
}

func (f *fixture) expectLobbyRefusal(t *testing.T, lobbyToken, wantCode string) {
	t.Helper()
	status, _, body := f.authedPost(t, "/api/v1/game/lobby/list", lobbyToken, struct{}{})
	if status != http.StatusUnauthorized {
		t.Fatalf("refused lobby = %d (body %s), want 401", status, body)
	}
	if got := decodeBody(t, body)["status"]; got != wantCode {
		t.Fatalf("lobby refusal = %v, want %s", got, wantCode)
	}
}

func TestLobbyTokenExpiresOnTheInjectedClock(t *testing.T) {
	f := newFixture(t)
	_, lobbyToken, opened := f.openTestLobby(t, "expiry@example.com")
	if got := int64(opened["expires_in_ms"].(float64)); got != gamesession.LobbyTTL.Milliseconds() {
		t.Fatalf("expires_in_ms = %d, want the single lobby TTL %d", got, gamesession.LobbyTTL.Milliseconds())
	}

	f.clock.Advance(gamesession.LobbyTTL - time.Second)
	if status, _, body := f.authedPost(t, "/api/v1/game/lobby/list", lobbyToken, struct{}{}); status != http.StatusOK {
		t.Fatalf("lobby just before expiry = %d (body %s)", status, body)
	}
	f.clock.Advance(2 * time.Second)
	f.expectLobbyRefusal(t, lobbyToken, "lobby_expired")

	// Entry is refused with the same reason and the retained record is pruned
	// by the same clock, after which the token is simply unknown.
	status, _, body := f.authedPost(t, "/api/v1/game/lobby/enter", lobbyToken, map[string]any{"protocol": 1})
	if status != http.StatusUnauthorized || decodeBody(t, body)["status"] != "lobby_expired" {
		t.Fatalf("enter with an expired lobby = %d %s", status, body)
	}
	f.clock.Advance(2 * gamesession.LobbyTTL)
	f.expectLobbyRefusal(t, lobbyToken, "invalid_lobby_token")
}

func TestLobbyTokenRevokedByLogoutHasItsOwnReason(t *testing.T) {
	f := newFixture(t)
	sessionToken, lobbyToken, _ := f.openTestLobby(t, "logout-reason@example.com")
	if status, _, body := f.authedPost(t, "/api/v1/logout", sessionToken, struct{}{}); status != http.StatusOK {
		t.Fatalf("logout = %d (body %s)", status, body)
	}
	f.expectLobbyRefusal(t, lobbyToken, "lobby_logged_out")
}

func TestLobbyTokenRevokedByPasswordResetHasItsOwnReason(t *testing.T) {
	f := newFixture(t)
	_, lobbyToken, _ := f.openTestLobby(t, "reset-reason@example.com")
	if status, _, body := f.requestReset(t, "reset-reason@example.com", "203.0.113.20"); status != http.StatusAccepted {
		t.Fatalf("reset request = %d (body %s)", status, body)
	}
	code := resetCode(t, f.mail.Messages()[len(f.mail.Messages())-1])
	if status, _, body := f.completeReset(t, code, "replacement password", "203.0.113.20"); status != http.StatusOK {
		t.Fatalf("reset complete = %d (body %s)", status, body)
	}
	f.expectLobbyRefusal(t, lobbyToken, "lobby_reset")
}

func TestLobbyTokenFromAnotherInstanceIsUnknown(t *testing.T) {
	first := newFixture(t)
	second := newFixture(t)
	_, lobbyToken, _ := first.openTestLobby(t, "foreign@example.com")
	second.expectLobbyRefusal(t, lobbyToken, "invalid_lobby_token")
}

func TestCharacterLobbyLifecycle(t *testing.T) {
	f := newFixture(t)
	sessionToken := f.characterSessionToken(t, "lobby@example.com")
	first := f.createCharacter(t, sessionToken, "Ayla", "#aabbcc")
	gameToken := f.issueGameToken(t, sessionToken)

	status, _, body := f.post(t, "/api/v1/game/lobby", map[string]any{
		"game_token": gameToken,
		"protocol":   1,
		"server_id":  "lobby-test",
	}, nil)
	if status != http.StatusOK {
		t.Fatalf("open lobby = %d (body %s)", status, body)
	}
	opened := decodeBody(t, body)
	lobbyToken, _ := opened["lobby_token"].(string)
	if lobbyToken == "" {
		t.Fatal("lobby response has no lobby token")
	}
	if int(opened["limit"].(float64)) != 3 {
		t.Fatalf("lobby limit = %v, want 3", opened["limit"])
	}
	if len(opened["characters"].([]any)) != 1 || int64(opened["selected_id"].(float64)) != first {
		t.Fatalf("lobby roster = %v", opened)
	}

	// The game token was consumed: opening again with it is refused.
	status, _, body = f.post(t, "/api/v1/game/lobby", map[string]any{
		"game_token": gameToken, "protocol": 1,
	}, nil)
	if status != http.StatusUnauthorized {
		t.Fatalf("reused game token = %d (body %s), want 401", status, body)
	}

	status, _, body = f.authedPost(t, "/api/v1/game/lobby/list", lobbyToken, struct{}{})
	if status != http.StatusOK {
		t.Fatalf("lobby list = %d (body %s)", status, body)
	}
	listed := decodeBody(t, body)
	if len(listed["characters"].([]any)) != 1 {
		t.Fatalf("lobby list characters = %v", listed["characters"])
	}

	status, _, body = f.authedPost(t, "/api/v1/game/lobby/create", lobbyToken, map[string]string{
		"name": "Bran", "body_color": "#112233",
	})
	if status != http.StatusOK {
		t.Fatalf("lobby create = %d (body %s)", status, body)
	}
	created := decodeBody(t, body)
	if len(created["characters"].([]any)) != 2 {
		t.Fatalf("lobby after create = %v", created)
	}
	second := int64(created["selected_id"].(float64))
	if second == 0 || second == first {
		t.Fatalf("creating a character must select it (selected_id %d)", second)
	}

	status, _, body = f.authedPost(t, "/api/v1/game/lobby/create", lobbyToken, map[string]string{
		"name": "Bran", "body_color": "#112233",
	})
	if status != http.StatusConflict {
		t.Fatalf("duplicate lobby name = %d (body %s), want 409", status, body)
	}

	status, _, body = f.authedPost(t, "/api/v1/game/lobby/select", lobbyToken, map[string]any{
		"character_id": first,
	})
	if status != http.StatusOK {
		t.Fatalf("lobby select = %d (body %s)", status, body)
	}
	if selected := int64(decodeBody(t, body)["selected_id"].(float64)); selected != first {
		t.Fatalf("selected_id = %d, want %d", selected, first)
	}

	status, _, body = f.authedPost(t, "/api/v1/game/lobby/delete", lobbyToken, map[string]any{
		"character_id": second, "name": "wrong",
	})
	if status != http.StatusBadRequest {
		t.Fatalf("typed-name mismatch = %d (body %s), want 400", status, body)
	}
	status, _, body = f.authedPost(t, "/api/v1/game/lobby/delete", lobbyToken, map[string]any{
		"character_id": second, "name": "Bran",
	})
	if status != http.StatusOK {
		t.Fatalf("lobby delete = %d (body %s)", status, body)
	}
	if remaining := decodeBody(t, body)["characters"].([]any); len(remaining) != 1 {
		t.Fatalf("lobby delete left %d characters, want 1", len(remaining))
	}

	status, _, body = f.authedPost(t, "/api/v1/game/lobby/enter", lobbyToken, map[string]any{
		"character_id": first, "protocol": 1, "server_id": "lobby-test",
	})
	if status != http.StatusOK {
		t.Fatalf("lobby enter = %d (body %s)", status, body)
	}
	entered := decodeBody(t, body)
	if entered["status"] != "entered" || entered["token"] == "" {
		t.Fatalf("lobby enter response = %v", entered)
	}
	if gameCharacter(t, entered)["id"].(float64) != float64(first) {
		t.Fatalf("entered character = %v, want %d", gameCharacter(t, entered), first)
	}

	// Single use: the lobby token cannot attach a second body.
	status, _, body = f.authedPost(t, "/api/v1/game/lobby/enter", lobbyToken, map[string]any{
		"character_id": first, "protocol": 1,
	})
	if status != http.StatusUnauthorized || decodeBody(t, body)["status"] != "invalid_lobby_token" {
		t.Fatalf("reused lobby token = %d (body %s), want 401 invalid_lobby_token", status, body)
	}
}

func TestLobbyRejectsUnknownAndStaleTokens(t *testing.T) {
	f := newFixture(t)
	status, _, body := f.authedPost(t, "/api/v1/game/lobby/list", "not-a-token", struct{}{})
	if status != http.StatusUnauthorized {
		t.Fatalf("unknown lobby token = %d (body %s), want 401", status, body)
	}
	decoded := decodeBody(t, body)
	if decoded["status"] != "invalid_lobby_token" {
		t.Fatalf("unknown lobby token status = %v", decoded["status"])
	}

	sessionToken := f.characterSessionToken(t, "stale@example.com")
	gameToken := f.issueGameToken(t, sessionToken)
	status, _, body = f.post(t, "/api/v1/game/lobby", map[string]any{
		"game_token": gameToken, "protocol": 2,
	}, nil)
	if status != http.StatusConflict {
		t.Fatalf("incompatible protocol = %d (body %s), want 409", status, body)
	}
	// The incompatible protocol must not burn the token.
	status, _, body = f.post(t, "/api/v1/game/lobby", map[string]any{
		"game_token": gameToken, "protocol": 1,
	}, nil)
	if status != http.StatusOK {
		t.Fatalf("token after incompatible protocol = %d (body %s), want 200", status, body)
	}
}

func TestLogoutInvalidatesAnOpenLobby(t *testing.T) {
	f := newFixture(t)
	sessionToken := f.characterSessionToken(t, "logout-lobby@example.com")
	f.createCharacter(t, sessionToken, "Ayla", "#aabbcc")
	status, _, body := f.post(t, "/api/v1/game/lobby", map[string]any{
		"game_token": f.issueGameToken(t, sessionToken), "protocol": 1,
	}, nil)
	if status != http.StatusOK {
		t.Fatalf("open lobby = %d (body %s)", status, body)
	}
	lobbyToken := decodeBody(t, body)["lobby_token"].(string)

	status, _, body = f.authedPost(t, "/api/v1/logout", sessionToken, struct{}{})
	if status != http.StatusOK {
		t.Fatalf("logout = %d (body %s)", status, body)
	}
	status, _, body = f.authedPost(t, "/api/v1/game/lobby/list", lobbyToken, struct{}{})
	if status != http.StatusUnauthorized {
		t.Fatalf("lobby after logout = %d (body %s), want 401", status, body)
	}
	if decodeBody(t, body)["status"] != "lobby_logged_out" {
		t.Fatalf("lobby-after-logout status = %v", decodeBody(t, body)["status"])
	}
}
