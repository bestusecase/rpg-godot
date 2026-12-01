package api_test

import (
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"
)

// TestHTTPSFullJourneyThroughArchiveCap is the auth/portal integration
// scenario. It runs the real handler stack, real temporary SQLite database, and
// the recording fake email provider behind a real TLS listener, then drives the
// public HTTPS API through registration, verification, login, session
// validation, password reset, character management, permadeath, and the public
// dead archive cap. Every assertion observes an HTTP response or the public
// archive document, never a private service method.
func TestHTTPSFullJourneyThroughArchiveCap(t *testing.T) {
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

	// Three living characters, then a permanent death and a public archive row.
	ayla := f.createCharacter(t, session, "Ayla", "#aabbcc")
	bran := f.createCharacter(t, session, "Bran", "#112233")
	cyra := f.createCharacter(t, session, "Cyra", "#445566")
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
	status, death := f.dieGame(t, gameRunToken(t, entered), ayla)
	if status != http.StatusOK || death["status"] != "dead" || death["name"] != "Ayla" {
		t.Fatalf("permanent death = %d %v", status, death)
	}
	status, _, body = f.authedPost(t, "/api/v1/characters/list", session, struct{}{})
	if status != http.StatusOK {
		t.Fatalf("roster after death status = %d (body %s)", status, body)
	}
	if got := len(decodeBody(t, body)["characters"].([]any)); got != 2 {
		t.Fatalf("roster after death = %d living characters, want 2", got)
	}
	archive := f.archive(t)
	entries := archive["characters"].([]any)
	if archive["status"] != "ok" || len(entries) != 1 {
		t.Fatalf("archive after first death = %v", archive)
	}
	first := entries[0].(map[string]any)
	if len(first) != 2 || first["name"] != "Ayla" {
		t.Fatalf("public archive entry = %v, want only name and died_at", first)
	}

	// Kill through the public game API until the 51st archive insert triggers
	// the cap. The living roster is refilled each round; the fake clock is
	// advanced periodically so the per-account mutation window does not block
	// the scenario.
	f.clock.Advance(15*time.Minute + time.Second)
	living := []int64{bran, cyra}
	for i := 0; i < 50; i++ {
		if len(living) == 0 {
			name := fmt.Sprintf("Hero%02d", i)
			living = append(living, f.createCharacter(t, session, name, "#778899"))
		}
		character := living[0]
		living = living[1:]
		status, entered := f.enterGame(t, f.issueGameToken(t, session), character)
		if status != http.StatusOK {
			t.Fatalf("loop entry %d = %d %v", i, status, entered)
		}
		status, death := f.dieGame(t, gameRunToken(t, entered), character)
		if status != http.StatusOK || death["status"] != "dead" {
			t.Fatalf("loop death %d = %d %v", i, status, death)
		}
		if (i+1)%10 == 0 {
			f.clock.Advance(15*time.Minute + time.Second)
		}
	}

	archive = f.archive(t)
	entries = archive["characters"].([]any)
	if len(entries) != 50 {
		t.Fatalf("archive entries = %d, want the 50-record cap", len(entries))
	}
	for _, raw := range entries {
		if len(raw.(map[string]any)) != 2 {
			t.Fatalf("archive entry exposes extra fields: %v", raw)
		}
	}
	for _, raw := range entries {
		if raw.(map[string]any)["name"] == "Ayla" {
			t.Fatal("the oldest archive record was not evicted at the cap")
		}
	}
}
