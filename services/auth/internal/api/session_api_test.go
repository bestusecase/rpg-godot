package api_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/account"
)

const testPassword = "correct horse battery staple"

func (f *fixture) registerVerified(t *testing.T, emailAddress string) int64 {
	t.Helper()

	status, _, body := f.post(t, "/api/v1/register", map[string]string{
		"email":    emailAddress,
		"password": testPassword,
	}, nil)
	if status != http.StatusAccepted {
		t.Fatalf("register status = %d (body %s)", status, body)
	}
	messages := f.mail.Messages()
	if len(messages) == 0 {
		t.Fatal("registration sent no verification message")
	}
	code := verificationCode(t, messages[len(messages)-1])
	if status, _, body := f.post(t, "/api/v1/verify", map[string]string{"token": code}, nil); status != http.StatusOK {
		t.Fatalf("verify status = %d (body %s)", status, body)
	}

	var accountID int64
	if err := f.db.QueryRow(`SELECT id FROM accounts WHERE email = ?`, strings.ToLower(emailAddress)).Scan(&accountID); err != nil {
		t.Fatalf("read account id: %v", err)
	}
	return accountID
}

func (f *fixture) login(t *testing.T, emailAddress, plaintext, clientIP string) (int, http.Header, []byte) {
	t.Helper()
	return f.post(t, "/api/v1/login", map[string]string{
		"email":    emailAddress,
		"password": plaintext,
	}, map[string]string{"X-Forwarded-For": clientIP})
}

func (f *fixture) authedPost(t *testing.T, path, token string, payload any) (int, http.Header, []byte) {
	t.Helper()
	return f.post(t, path, payload, map[string]string{"Authorization": "Bearer " + token})
}

func decodeBody(t *testing.T, body []byte) map[string]any {
	t.Helper()
	var decoded map[string]any
	if err := json.Unmarshal(body, &decoded); err != nil {
		t.Fatalf("decode response %q: %v", body, err)
	}
	return decoded
}

func parseAPITime(t *testing.T, value any) time.Time {
	t.Helper()
	text, ok := value.(string)
	if !ok {
		t.Fatalf("timestamp %v is not a string", value)
	}
	parsed, err := time.Parse(time.RFC3339, text)
	if err != nil {
		t.Fatalf("parse timestamp %q: %v", text, err)
	}
	return parsed
}

func countSessions(t *testing.T, f *fixture) int {
	t.Helper()
	var count int
	if err := f.db.QueryRow(`SELECT COUNT(*) FROM sessions`).Scan(&count); err != nil {
		t.Fatalf("count sessions: %v", err)
	}
	return count
}

func TestLoginCreatesOpaqueHashedTwentyFourHourSession(t *testing.T) {
	f := newFixture(t)
	accountID := f.registerVerified(t, "player@example.com")

	status, headers, body := f.login(t, " Player@Example.com ", testPassword, "203.0.113.10")
	if status != http.StatusOK {
		t.Fatalf("login status = %d (body %s)", status, body)
	}
	if got := headers.Get("Cache-Control"); got != "no-store" {
		t.Fatalf("Cache-Control = %q, want no-store", got)
	}
	decoded := decodeBody(t, body)
	if decoded["status"] != "authenticated" {
		t.Fatalf("status = %v", decoded["status"])
	}
	token, _ := decoded["token"].(string)
	if token == "" {
		t.Fatal("login response has no session token")
	}
	if strings.Contains(string(body), testPassword) {
		t.Fatal("login response contains the password")
	}
	if got := int64(decoded["account_id"].(float64)); got != accountID {
		t.Fatalf("account_id = %d, want %d", got, accountID)
	}
	if decoded["email"] != "player@example.com" {
		t.Fatalf("email = %v", decoded["email"])
	}
	expiresAt := parseAPITime(t, decoded["expires_at"])
	if want := baseTime.Add(account.SessionTTL); !expiresAt.Equal(want) {
		t.Fatalf("expires_at = %s, want %s", expiresAt, want)
	}

	var (
		storedHash string
		storedExp  string
	)
	if err := f.db.QueryRow(`SELECT token_hash, expires_at FROM sessions`).Scan(&storedHash, &storedExp); err != nil {
		t.Fatalf("read session row: %v", err)
	}
	sum := sha256.Sum256([]byte(token))
	if storedHash != hex.EncodeToString(sum[:]) {
		t.Fatal("session token is not stored as its SHA-256 hash")
	}
	if storedHash == token {
		t.Fatal("raw session token was stored")
	}
	wantStored := baseTime.Add(account.SessionTTL).Format("2006-01-02T15:04:05.000Z")
	if storedExp != wantStored {
		t.Fatalf("stored expiry = %q, want %q", storedExp, wantStored)
	}

	status, _, body = f.authedPost(t, "/api/v1/session", token, map[string]string{})
	if status != http.StatusOK {
		t.Fatalf("session status = %d (body %s)", status, body)
	}
	session := decodeBody(t, body)
	if session["status"] != "valid" ||
		int64(session["account_id"].(float64)) != accountID ||
		session["email"] != "player@example.com" {
		t.Fatalf("session response = %v", session)
	}
	if got := parseAPITime(t, session["expires_at"]); !got.Equal(expiresAt) {
		t.Fatalf("validated expiry = %s, want %s", got, expiresAt)
	}

	// The compatibility body token form validates the same session.
	status, _, body = f.post(t, "/api/v1/session/validate", map[string]string{"token": token}, nil)
	if status != http.StatusOK {
		t.Fatalf("body-token session status = %d (body %s)", status, body)
	}
}

func TestLoginDoesNotDiscloseUnknownWrongOrUnverifiedAccounts(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "verified@example.com")
	if status, _, body := f.post(t, "/api/v1/register", map[string]string{
		"email":    "unverified@example.com",
		"password": testPassword,
	}, nil); status != http.StatusAccepted {
		t.Fatalf("unverified registration status = %d (body %s)", status, body)
	}

	cases := []struct {
		name     string
		email    string
		password string
	}{
		{"wrong password", "verified@example.com", "wrong password entirely"},
		{"unknown email", "missing@example.com", testPassword},
		{"unverified account", "unverified@example.com", testPassword},
		{"malformed email", "not-an-email", testPassword},
	}

	var firstBody []byte
	for i, tc := range cases {
		status, headers, body := f.login(t, tc.email, tc.password, fmt.Sprintf("203.0.113.%d", 20+i))
		if status != http.StatusUnauthorized {
			t.Fatalf("%s status = %d, want 401 (body %s)", tc.name, status, body)
		}
		decoded := decodeBody(t, body)
		if decoded["status"] != "invalid_credentials" {
			t.Fatalf("%s status body = %v", tc.name, decoded)
		}
		lower := strings.ToLower(string(body))
		for _, leaked := range []string{"unknown", "unverified", "not found", "registered", "verification"} {
			if strings.Contains(lower, leaked) {
				t.Fatalf("%s response discloses %q: %s", tc.name, leaked, body)
			}
		}
		if i == 0 {
			firstBody = body
			if headers.Get("Content-Type") != "application/json" {
				t.Fatalf("Content-Type = %q", headers.Get("Content-Type"))
			}
			continue
		}
		if !bytes.Equal(firstBody, body) {
			t.Fatalf("%s response differs from the generic body:\nfirst:  %s\nactual: %s", tc.name, firstBody, body)
		}
	}

	if got := countSessions(t, f); got != 0 {
		t.Fatalf("failed logins created %d sessions, want 0", got)
	}
}

func TestSecondLoginReturnsAlreadyOnlineWithoutCreatingASession(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "player@example.com")

	status, _, body := f.login(t, "player@example.com", testPassword, "203.0.113.10")
	if status != http.StatusOK {
		t.Fatalf("first login status = %d (body %s)", status, body)
	}

	status, _, body = f.login(t, "player@example.com", testPassword, "203.0.113.11")
	if status != http.StatusConflict {
		t.Fatalf("second login status = %d, want 409 (body %s)", status, body)
	}
	decoded := decodeBody(t, body)
	if decoded["status"] != "already_online" {
		t.Fatalf("second login status body = %v", decoded)
	}
	if got := countSessions(t, f); got != 1 {
		t.Fatalf("sessions = %d, want 1", got)
	}

	// A bad password on an online account must not upgrade into an
	// already-online disclosure.
	status, _, body = f.login(t, "player@example.com", "wrong password entirely", "203.0.113.12")
	if status != http.StatusUnauthorized {
		t.Fatalf("wrong-password login status = %d, want 401 (body %s)", status, body)
	}
	if got := decodeBody(t, body)["status"]; got != "invalid_credentials" {
		t.Fatalf("wrong-password status = %v, want invalid_credentials", got)
	}
}

func TestLogoutIsIdempotentAndDoesNotDiscloseTokenValidity(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "player@example.com")

	status, _, body := f.login(t, "player@example.com", testPassword, "203.0.113.10")
	if status != http.StatusOK {
		t.Fatalf("login status = %d (body %s)", status, body)
	}
	token := decodeBody(t, body)["token"].(string)

	status, _, firstBody := f.authedPost(t, "/api/v1/logout", token, map[string]string{})
	if status != http.StatusOK {
		t.Fatalf("logout status = %d (body %s)", status, firstBody)
	}
	if got := decodeBody(t, firstBody)["status"]; got != "logged_out" {
		t.Fatalf("logout status body = %v", got)
	}

	if status, _, body := f.authedPost(t, "/api/v1/session", token, map[string]string{}); status != http.StatusUnauthorized {
		t.Fatalf("session after logout status = %d, want 401 (body %s)", status, body)
	}

	status, _, secondBody := f.authedPost(t, "/api/v1/logout", token, map[string]string{})
	if status != http.StatusOK || !bytes.Equal(firstBody, secondBody) {
		t.Fatalf("repeated logout = %d %s, want the same success as the first", status, secondBody)
	}
	status, _, unknownBody := f.authedPost(t, "/api/v1/logout", "not-a-real-token", map[string]string{})
	if status != http.StatusOK || !bytes.Equal(firstBody, unknownBody) {
		t.Fatalf("unknown-token logout = %d %s, want the same success", status, unknownBody)
	}
	status, _, emptyBody := f.post(t, "/api/v1/logout", nil, nil)
	if status != http.StatusOK || !bytes.Equal(firstBody, emptyBody) {
		t.Fatalf("missing-token logout = %d %s, want the same success", status, emptyBody)
	}

	// Logging in again after logout is allowed and creates a fresh session.
	status, _, body = f.login(t, "player@example.com", testPassword, "203.0.113.13")
	if status != http.StatusOK {
		t.Fatalf("login after logout status = %d (body %s)", status, body)
	}
	if got := countSessions(t, f); got != 2 {
		t.Fatalf("session rows = %d, want the revoked row plus a new one", got)
	}
}

func TestLogoutRevokesUnusedGameTokensButSessionExpiryDoesNot(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "player@example.com")

	status, _, body := f.login(t, "player@example.com", testPassword, "203.0.113.15")
	if status != http.StatusOK {
		t.Fatalf("login status = %d (body %s)", status, body)
	}
	sessionToken := decodeBody(t, body)["token"].(string)

	status, _, body = f.authedPost(t, "/api/v1/game-token", sessionToken, map[string]string{})
	if status != http.StatusOK {
		t.Fatalf("game token status = %d (body %s)", status, body)
	}
	loggedOutGameToken := decodeBody(t, body)["token"].(string)

	status, _, body = f.authedPost(t, "/api/v1/logout", sessionToken, map[string]string{})
	if status != http.StatusOK {
		t.Fatalf("logout status = %d (body %s)", status, body)
	}
	status, _, body = f.post(t, "/api/v1/game-token/consume", map[string]string{"token": loggedOutGameToken}, nil)
	if status != http.StatusUnauthorized || decodeBody(t, body)["status"] != "invalid_game_token" {
		t.Fatalf("consume after logout = %d %s, want a generic 401", status, body)
	}

	// Reconnect and issue a token shortly before session expiry. Session expiry
	// alone must leave that token usable for its own lifetime.
	status, _, body = f.login(t, "player@example.com", testPassword, "203.0.113.16")
	if status != http.StatusOK {
		t.Fatalf("reconnect login status = %d (body %s)", status, body)
	}
	reconnectedToken := decodeBody(t, body)["token"].(string)
	f.clock.Advance(account.SessionTTL - 30*time.Second)
	status, _, body = f.authedPost(t, "/api/v1/game-token", reconnectedToken, map[string]string{})
	if status != http.StatusOK {
		t.Fatalf("game token before expiry status = %d (body %s)", status, body)
	}
	expiringGameToken := decodeBody(t, body)["token"].(string)
	f.clock.Advance(40 * time.Second)

	status, _, body = f.post(t, "/api/v1/game-token/consume", map[string]string{"token": expiringGameToken}, nil)
	if status != http.StatusOK {
		t.Fatalf("consume after session expiry = %d (body %s), want success", status, body)
	}
	if decodeBody(t, body)["email"] != "player@example.com" {
		t.Fatalf("consume response = %s", body)
	}
}

func TestLoginRateLimitsPerIPAndPerAccount(t *testing.T) {
	loginLimits := account.DefaultLimits()
	loginLimits.LoginWindow = 2 * time.Minute
	loginLimits.LoginPerIP = 2
	loginLimits.LoginPerAccount = 2

	t.Run("per IP", func(t *testing.T) {
		f := newFixture(t, func(options *account.Options) {
			options.Limits = loginLimits
		})

		for i := 0; i < loginLimits.LoginPerIP; i++ {
			status, _, _ := f.login(t, fmt.Sprintf("missing%d@example.com", i), testPassword, "203.0.113.60")
			if status != http.StatusUnauthorized {
				t.Fatalf("attempt %d status = %d, want 401", i+1, status)
			}
		}
		status, headers, body := f.login(t, "another@example.com", testPassword, "203.0.113.60")
		if status != http.StatusTooManyRequests {
			t.Fatalf("per-IP status = %d, want 429 (body %s)", status, body)
		}
		if headers.Get("Retry-After") == "" {
			t.Fatal("429 response has no Retry-After header")
		}

		status, _, _ = f.login(t, "another@example.com", testPassword, "203.0.113.61")
		if status != http.StatusUnauthorized {
			t.Fatalf("different IP status = %d, want 401", status)
		}

		f.clock.Advance(loginLimits.LoginWindow)
		status, _, _ = f.login(t, "another@example.com", testPassword, "203.0.113.60")
		if status != http.StatusUnauthorized {
			t.Fatalf("same IP after window status = %d, want 401", status)
		}
	})

	t.Run("per account across IPs", func(t *testing.T) {
		f := newFixture(t, func(options *account.Options) {
			options.Limits = loginLimits
		})
		f.registerVerified(t, "locked@example.com")

		for i := 0; i < loginLimits.LoginPerAccount; i++ {
			status, _, _ := f.login(t, "locked@example.com", "wrong password entirely",
				fmt.Sprintf("198.51.100.%d", 70+i))
			if status != http.StatusUnauthorized {
				t.Fatalf("attempt %d status = %d, want 401", i+1, status)
			}
		}
		status, headers, body := f.login(t, "locked@example.com", testPassword, "198.51.100.99")
		if status != http.StatusTooManyRequests {
			t.Fatalf("per-account status = %d, want 429 (body %s)", status, body)
		}
		if headers.Get("Retry-After") == "" {
			t.Fatal("per-account 429 response has no Retry-After header")
		}
	})
}

func TestGameTokenIsShortLivedHashedAndSingleUse(t *testing.T) {
	f := newFixture(t)
	accountID := f.registerVerified(t, "player@example.com")

	status, _, body := f.login(t, "player@example.com", testPassword, "203.0.113.10")
	if status != http.StatusOK {
		t.Fatalf("login status = %d (body %s)", status, body)
	}
	sessionToken := decodeBody(t, body)["token"].(string)

	status, _, body = f.authedPost(t, "/api/v1/game-token", sessionToken, map[string]string{})
	if status != http.StatusOK {
		t.Fatalf("game token status = %d (body %s)", status, body)
	}
	issued := decodeBody(t, body)
	if issued["status"] != "issued" {
		t.Fatalf("game token status body = %v", issued)
	}
	gameToken := issued["token"].(string)
	if gameToken == "" {
		t.Fatal("game token response has no token")
	}
	if got := parseAPITime(t, issued["expires_at"]); !got.Equal(baseTime.Add(account.GameTokenTTL)) {
		t.Fatalf("game token expiry = %s, want %s", got, baseTime.Add(account.GameTokenTTL))
	}

	var storedHash string
	if err := f.db.QueryRow(`SELECT token_hash FROM game_handoff_tokens`).Scan(&storedHash); err != nil {
		t.Fatalf("read game token row: %v", err)
	}
	sum := sha256.Sum256([]byte(gameToken))
	if storedHash != hex.EncodeToString(sum[:]) || storedHash == gameToken {
		t.Fatal("game token is not stored only as its SHA-256 hash")
	}

	status, _, body = f.post(t, "/api/v1/game-token/consume", map[string]string{"token": gameToken}, nil)
	if status != http.StatusOK {
		t.Fatalf("consume status = %d (body %s)", status, body)
	}
	consumed := decodeBody(t, body)
	if consumed["status"] != "accepted" ||
		int64(consumed["account_id"].(float64)) != accountID ||
		consumed["email"] != "player@example.com" {
		t.Fatalf("consume response = %v", consumed)
	}

	status, _, body = f.post(t, "/api/v1/game-token/consume", map[string]string{"token": gameToken}, nil)
	if status != http.StatusUnauthorized || decodeBody(t, body)["status"] != "invalid_game_token" {
		t.Fatalf("second consume = %d %s, want a generic 401", status, body)
	}

	status, _, body = f.authedPost(t, "/api/v1/game-token", sessionToken, map[string]string{})
	if status != http.StatusOK {
		t.Fatalf("second game token status = %d (body %s)", status, body)
	}
	expiringToken := decodeBody(t, body)["token"].(string)
	f.clock.Advance(account.GameTokenTTL + time.Second)
	status, _, body = f.post(t, "/api/v1/game-token/consume", map[string]string{"token": expiringToken}, nil)
	if status != http.StatusUnauthorized || decodeBody(t, body)["status"] != "invalid_game_token" {
		t.Fatalf("expired consume = %d %s, want a generic 401", status, body)
	}

	status, _, body = f.authedPost(t, "/api/v1/game-token", "not-a-real-session", map[string]string{})
	if status != http.StatusUnauthorized || decodeBody(t, body)["status"] != "invalid_session" {
		t.Fatalf("game token with a bad session = %d %s, want invalid_session", status, body)
	}
}

func TestIssuedGameTokenSurvivesSessionExpiryButReconnectRequiresLogin(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "player@example.com")

	status, _, body := f.login(t, "player@example.com", testPassword, "203.0.113.10")
	if status != http.StatusOK {
		t.Fatalf("login status = %d (body %s)", status, body)
	}
	sessionToken := decodeBody(t, body)["token"].(string)

	// Issue the handoff shortly before the session's absolute expiry. The game
	// token has its own 60-second lifetime.
	f.clock.Advance(account.SessionTTL - 30*time.Second)
	status, _, body = f.authedPost(t, "/api/v1/game-token", sessionToken, map[string]string{})
	if status != http.StatusOK {
		t.Fatalf("game token before expiry status = %d (body %s)", status, body)
	}
	gameToken := decodeBody(t, body)["token"].(string)

	// The session is now expired but the already-issued game token is still in
	// its own window: an active connection is not interrupted.
	f.clock.Advance(40 * time.Second)
	status, _, body = f.post(t, "/api/v1/game-token/consume", map[string]string{"token": gameToken}, nil)
	if status != http.StatusOK {
		t.Fatalf("consume after session expiry = %d (body %s), want the active game to survive", status, body)
	}

	// A reconnect has to authenticate first: the session is gone.
	if _, err := f.service.Authenticate(context.Background(), sessionToken); err == nil {
		t.Fatal("Authenticate accepted an expired session")
	}
	status, _, body = f.authedPost(t, "/api/v1/session", sessionToken, map[string]string{})
	if status != http.StatusUnauthorized || decodeBody(t, body)["status"] != "invalid_session" {
		t.Fatalf("session after expiry = %d %s, want invalid_session", status, body)
	}
	status, _, body = f.authedPost(t, "/api/v1/game-token", sessionToken, map[string]string{})
	if status != http.StatusUnauthorized || decodeBody(t, body)["status"] != "invalid_session" {
		t.Fatalf("game token after expiry = %d %s, want invalid_session", status, body)
	}

	// The expired row no longer blocks a fresh login; the trigger revokes it.
	status, _, body = f.login(t, "player@example.com", testPassword, "203.0.113.11")
	if status != http.StatusOK {
		t.Fatalf("reconnect login status = %d (body %s)", status, body)
	}
	newToken := decodeBody(t, body)["token"].(string)
	if newToken == sessionToken {
		t.Fatal("reconnect reused the expired session token")
	}
}
