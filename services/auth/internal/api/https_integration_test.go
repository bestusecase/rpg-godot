package api_test

import (
	"net/http"
	"strings"
	"testing"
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
