package api_test

import (
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/account"
	"github.com/bestusecase/rpg-godot/services/auth/internal/email"
)

func resetCode(t *testing.T, message email.Message) string {
	t.Helper()
	for _, line := range strings.Split(message.Text, "\n") {
		if code, ok := strings.CutPrefix(line, "Reset code: "); ok {
			return strings.TrimSpace(code)
		}
	}
	t.Fatalf("message has no reset code:\n%s", message.Text)
	return ""
}

func (f *fixture) requestReset(t *testing.T, emailAddress, clientIP string) (int, http.Header, []byte) {
	t.Helper()
	return f.post(t, "/api/v1/reset-request", map[string]string{
		"email": emailAddress,
	}, map[string]string{"X-Forwarded-For": clientIP})
}

func (f *fixture) completeReset(t *testing.T, token, plaintext, clientIP string) (int, http.Header, []byte) {
	t.Helper()
	return f.post(t, "/api/v1/reset-complete", map[string]string{
		"token":    token,
		"password": plaintext,
	}, map[string]string{"X-Forwarded-For": clientIP})
}

func TestPasswordResetRequestIsGenericAndDoesNotDiscloseRegistration(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "player@example.com")

	knownStatus, knownHeaders, knownBody := f.requestReset(t, " PLAYER@example.com ", "203.0.113.10")
	unknownStatus, unknownHeaders, unknownBody := f.requestReset(t, "unknown@example.com", "203.0.113.11")

	if knownStatus != http.StatusAccepted || unknownStatus != http.StatusAccepted {
		t.Fatalf("statuses = %d/%d, want 202/202", knownStatus, unknownStatus)
	}
	if string(knownBody) != string(unknownBody) {
		t.Fatalf("reset responses differ:\nknown:   %s\nunknown: %s", knownBody, unknownBody)
	}
	if strings.Contains(strings.ToLower(string(knownBody)), "delivery") {
		t.Fatalf("reset response exposes delivery state: %s", knownBody)
	}
	if decoded := decodeBody(t, knownBody); decoded["status"] != "accepted" {
		t.Fatalf("status = %v, want accepted", decoded["status"])
	}
	if got := knownHeaders.Get("Cache-Control"); got != "no-store" {
		t.Fatalf("Cache-Control = %q, want no-store", got)
	}
	if got := unknownHeaders.Get("Cache-Control"); got != "no-store" {
		t.Fatalf("unknown Cache-Control = %q, want no-store", got)
	}

	if got := len(f.mail.Messages()); got != 2 {
		t.Fatalf("messages = %d, want registration plus one reset", got)
	}
	if f.mail.Messages()[1].To != "player@example.com" {
		t.Fatalf("reset message recipient = %q", f.mail.Messages()[1].To)
	}
}

func TestPasswordResetEndToEndWithFakeEmail(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "player@example.com")

	status, _, body := f.login(t, "player@example.com", testPassword, "203.0.113.10")
	if status != http.StatusOK {
		t.Fatalf("login status = %d (body %s)", status, body)
	}
	oldSession := decodeBody(t, body)["token"].(string)

	if status, _, body := f.requestReset(t, "player@example.com", "203.0.113.10"); status != http.StatusAccepted {
		t.Fatalf("reset request status = %d (body %s)", status, body)
	}
	code := resetCode(t, f.mail.Messages()[len(f.mail.Messages())-1])

	// The new password is too short: the token must survive the rejected
	// request so the player can correct the mistake.
	if status, _, body := f.completeReset(t, code, "short", "203.0.113.10"); status != http.StatusBadRequest {
		t.Fatalf("short-password status = %d (body %s)", status, body)
	}

	status, _, body = f.completeReset(t, code, "replacement password", "203.0.113.10")
	if status != http.StatusOK {
		t.Fatalf("reset completion status = %d (body %s)", status, body)
	}
	if decoded := decodeBody(t, body); decoded["status"] != "password_reset" {
		t.Fatalf("reset status = %v", decoded["status"])
	}

	// The pre-reset session is revoked immediately.
	status, _, body = f.authedPost(t, "/api/v1/session", oldSession, map[string]string{})
	if status != http.StatusUnauthorized {
		t.Fatalf("old session status = %d (body %s), want 401", status, body)
	}
	if decoded := decodeBody(t, body); decoded["status"] != "invalid_session" {
		t.Fatalf("old session status = %v, want invalid_session", decoded["status"])
	}

	// The old password no longer authenticates and the new one does.
	if status, _, _ := f.login(t, "player@example.com", testPassword, "203.0.113.11"); status != http.StatusUnauthorized {
		t.Fatalf("old-password login status = %d, want 401", status)
	}
	if status, _, body := f.login(t, "player@example.com", "replacement password", "203.0.113.12"); status != http.StatusOK {
		t.Fatalf("new-password login status = %d (body %s)", status, body)
	}

	// A second use of the same reset token is rejected generically.
	status, _, body = f.completeReset(t, code, "second replacement", "203.0.113.13")
	if status != http.StatusBadRequest {
		t.Fatalf("reused token status = %d (body %s), want 400", status, body)
	}
	if decoded := decodeBody(t, body); decoded["status"] != "rejected" {
		t.Fatalf("reused token status = %v, want rejected", decoded["status"])
	}

	// An expired token is rejected before any password change.
	if status, _, body := f.requestReset(t, "player@example.com", "203.0.113.14"); status != http.StatusAccepted {
		t.Fatalf("second reset request status = %d (body %s)", status, body)
	}
	expiredCode := resetCode(t, f.mail.Messages()[len(f.mail.Messages())-1])
	f.clock.Advance(account.ResetTokenTTL + time.Second)
	status, _, body = f.completeReset(t, expiredCode, "expired replacement", "203.0.113.15")
	if status != http.StatusBadRequest {
		t.Fatalf("expired token status = %d (body %s), want 400", status, body)
	}
	if decoded := decodeBody(t, body); decoded["status"] != "rejected" {
		t.Fatalf("expired token status = %v, want rejected", decoded["status"])
	}
	if status, _, _ := f.login(t, "player@example.com", "expired replacement", "203.0.113.16"); status != http.StatusUnauthorized {
		t.Fatalf("expired-token password login status = %d, want 401", status)
	}
}

func TestPasswordResetRequestAndCompletionAreRateLimited(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "player@example.com")

	for i := 0; i < account.DefaultLimits().ResetRequestPerIP; i++ {
		address := "other" + string(rune('a'+i)) + "@example.com"
		if status, _, body := f.requestReset(t, address, "203.0.113.30"); status != http.StatusAccepted {
			t.Fatalf("request %d status = %d (body %s)", i+1, status, body)
		}
	}
	status, headers, body := f.requestReset(t, "another@example.com", "203.0.113.30")
	if status != http.StatusTooManyRequests {
		t.Fatalf("rate-limited request status = %d (body %s), want 429", status, body)
	}
	if headers.Get("Retry-After") == "" {
		t.Fatal("rate-limited response is missing Retry-After")
	}

	for i := 0; i < account.DefaultLimits().ResetCompletePerIP; i++ {
		if status, _, body := f.completeReset(t, "junk-reset-token", "replacement password", "203.0.113.40"); status != http.StatusBadRequest {
			t.Fatalf("completion %d status = %d (body %s)", i+1, status, body)
		}
	}
	status, headers, body = f.completeReset(t, "junk-reset-token", "replacement password", "203.0.113.40")
	if status != http.StatusTooManyRequests {
		t.Fatalf("rate-limited completion status = %d (body %s), want 429", status, body)
	}
	if headers.Get("Retry-After") == "" {
		t.Fatal("rate-limited completion response is missing Retry-After")
	}
}
