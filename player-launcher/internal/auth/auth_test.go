package auth_test

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
)

func TestRegisterSendsCredentialsAndReportsDelivery(t *testing.T) {
	var received map[string]string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/api/v1/register" {
			t.Errorf("request = %s %s", r.Method, r.URL.Path)
		}
		if contentType := r.Header.Get("Content-Type"); contentType != "application/json" {
			t.Errorf("Content-Type = %q", contentType)
		}
		if err := json.NewDecoder(r.Body).Decode(&received); err != nil {
			t.Errorf("decode request: %v", err)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"status":"accepted","delivery":"sent","message":"check your mail"}`)
	}))
	t.Cleanup(server.Close)

	client, err := auth.New(server.URL)
	if err != nil {
		t.Fatalf("auth.New() error = %v", err)
	}
	result, err := client.Register(context.Background(), auth.RegisterRequest{
		Email:    "player@example.com",
		Password: "correct horse battery staple",
		JoinCode: "correct-horse-join",
	})
	if err != nil {
		t.Fatalf("Register() error = %v", err)
	}
	if result.Status != "accepted" || result.Delivery != auth.DeliverySent {
		t.Fatalf("result = %+v", result)
	}
	if result.Delayed() {
		t.Fatal("sent result reported delayed")
	}
	if received["email"] != "player@example.com" ||
		received["password"] != "correct horse battery staple" ||
		received["join_code"] != "correct-horse-join" {
		t.Fatalf("request body = %v", received)
	}
}

func TestRegisterReportsDelayedEmail(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"status":"accepted","delivery":"delayed","message":"try later"}`)
	}))
	t.Cleanup(server.Close)

	client, err := auth.New(server.URL)
	if err != nil {
		t.Fatalf("auth.New() error = %v", err)
	}
	result, err := client.Register(context.Background(), auth.RegisterRequest{
		Email:    "player@example.com",
		Password: "correct horse battery staple",
	})
	if err != nil {
		t.Fatalf("Register() error = %v", err)
	}
	if !result.Delayed() {
		t.Fatalf("result = %+v, want delayed", result)
	}
}

func TestVerifyAndResend(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/v1/verify":
			_, _ = io.WriteString(w, `{"status":"verified","message":"done"}`)
		case "/api/v1/resend":
			_, _ = io.WriteString(w, `{"status":"accepted","delivery":"sent","message":"sent"}`)
		default:
			t.Errorf("unexpected path %q", r.URL.Path)
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(server.Close)

	client, err := auth.New(server.URL)
	if err != nil {
		t.Fatalf("auth.New() error = %v", err)
	}

	verified, err := client.Verify(context.Background(), "verification-token")
	if err != nil {
		t.Fatalf("Verify() error = %v", err)
	}
	if verified.Status != "verified" {
		t.Fatalf("verify result = %+v", verified)
	}

	resend, err := client.Resend(context.Background(), "player@example.com")
	if err != nil {
		t.Fatalf("Resend() error = %v", err)
	}
	if resend.Delivery != auth.DeliverySent {
		t.Fatalf("resend result = %+v", resend)
	}
}

func TestPasswordResetRequestAndCompletion(t *testing.T) {
	var (
		requestBody  map[string]string
		completeBody map[string]string
	)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/v1/reset-request":
			if err := json.NewDecoder(r.Body).Decode(&requestBody); err != nil {
				t.Errorf("decode reset request: %v", err)
			}
			_, _ = io.WriteString(w, `{"status":"accepted","message":"if registered, mail is on its way"}`)
		case "/api/v1/reset-complete":
			if err := json.NewDecoder(r.Body).Decode(&completeBody); err != nil {
				t.Errorf("decode reset completion: %v", err)
			}
			_, _ = io.WriteString(w, `{"status":"password_reset","message":"sign in"}`)
		default:
			t.Errorf("unexpected path %q", r.URL.Path)
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(server.Close)

	client, err := auth.New(server.URL)
	if err != nil {
		t.Fatalf("auth.New() error = %v", err)
	}

	request, err := client.RequestPasswordReset(context.Background(), "player@example.com")
	if err != nil {
		t.Fatalf("RequestPasswordReset() error = %v", err)
	}
	if request.Status != "accepted" || request.Message == "" {
		t.Fatalf("reset request = %+v", request)
	}
	if requestBody["email"] != "player@example.com" {
		t.Fatalf("reset request body = %v", requestBody)
	}

	complete, err := client.CompletePasswordReset(context.Background(), "reset-token", "replacement password")
	if err != nil {
		t.Fatalf("CompletePasswordReset() error = %v", err)
	}
	if complete.Status != "password_reset" {
		t.Fatalf("reset completion = %+v", complete)
	}
	if completeBody["token"] != "reset-token" || completeBody["password"] != "replacement password" {
		t.Fatalf("reset completion body = %v", completeBody)
	}
}

func TestAPIErrorsAreTypedAndReadable(t *testing.T) {
	cases := []struct {
		status     int
		body       string
		want       string
		retryAfter string
	}{
		{http.StatusBadRequest, `{"status":"rejected","error":"invalid email address"}`, "invalid email address", ""},
		{http.StatusForbidden, `{"status":"rejected","error":"invalid join code"}`, "invalid join code", ""},
		{http.StatusTooManyRequests, `{"status":"rate_limited","error":"too many attempts; try again later"}`, "too many attempts", "45"},
		{http.StatusInternalServerError, `not json`, "server returned 500", ""},
	}
	for _, tc := range cases {
		t.Run(http.StatusText(tc.status), func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if tc.retryAfter != "" {
					w.Header().Set("Retry-After", tc.retryAfter)
				}
				w.WriteHeader(tc.status)
				_, _ = io.WriteString(w, tc.body)
			}))
			t.Cleanup(server.Close)

			client, err := auth.New(server.URL)
			if err != nil {
				t.Fatalf("auth.New() error = %v", err)
			}
			_, err = client.Register(context.Background(), auth.RegisterRequest{
				Email:    "player@example.com",
				Password: "correct horse battery staple",
			})
			if err == nil {
				t.Fatal("Register() accepted an error response")
			}
			var apiErr *auth.APIError
			if !errors.As(err, &apiErr) {
				t.Fatalf("error = %T, want *auth.APIError", err)
			}
			if apiErr.StatusCode != tc.status {
				t.Fatalf("status = %d, want %d", apiErr.StatusCode, tc.status)
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("error = %q, want it to contain %q", err, tc.want)
			}
			if tc.retryAfter != "" && apiErr.RetryAfter != 45*time.Second {
				t.Fatalf("RetryAfter = %v, want 45s", apiErr.RetryAfter)
			}
		})
	}
}

func TestLoginLogoutSessionAndGameToken(t *testing.T) {
	var (
		loginBody      map[string]string
		logoutAuth     string
		sessionAuth    string
		gameTokenAuth  string
		gameTokenCalls int
	)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/v1/login":
			if err := json.NewDecoder(r.Body).Decode(&loginBody); err != nil {
				t.Errorf("decode login: %v", err)
			}
			_, _ = io.WriteString(w, `{
				"status":"authenticated",
				"token":"session-token",
				"expires_at":"2026-03-02T10:00:00Z",
				"account_id":42,
				"email":"player@example.com"
			}`)
		case "/api/v1/logout":
			logoutAuth = r.Header.Get("Authorization")
			_, _ = io.WriteString(w, `{"status":"logged_out","message":"done"}`)
		case "/api/v1/session":
			sessionAuth = r.Header.Get("Authorization")
			_, _ = io.WriteString(w, `{
				"status":"valid",
				"account_id":42,
				"email":"player@example.com",
				"session_id":7,
				"expires_at":"2026-03-02T10:00:00Z"
			}`)
		case "/api/v1/game-token":
			gameTokenCalls++
			gameTokenAuth = r.Header.Get("Authorization")
			_, _ = io.WriteString(w, `{
				"status":"issued",
				"token":"game-token",
				"expires_at":"2026-03-01T10:01:00Z"
			}`)
		default:
			t.Errorf("unexpected path %q", r.URL.Path)
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(server.Close)

	client, err := auth.New(server.URL)
	if err != nil {
		t.Fatalf("auth.New() error = %v", err)
	}

	login, err := client.Login(context.Background(), auth.LoginRequest{
		Email:    "player@example.com",
		Password: "correct horse battery staple",
	})
	if err != nil {
		t.Fatalf("Login() error = %v", err)
	}
	if login.Token != "session-token" || login.AccountID != 42 || login.Email != "player@example.com" {
		t.Fatalf("login = %+v", login)
	}
	if want := time.Date(2026, time.March, 2, 10, 0, 0, 0, time.UTC); !login.ExpiresAt.Equal(want) {
		t.Fatalf("login expiry = %s, want %s", login.ExpiresAt, want)
	}
	if loginBody["email"] != "player@example.com" || loginBody["password"] != "correct horse battery staple" {
		t.Fatalf("login body = %v", loginBody)
	}

	session, err := client.Session(context.Background(), "session-token")
	if err != nil {
		t.Fatalf("Session() error = %v", err)
	}
	if session.AccountID != 42 || session.SessionID != 7 || session.Email != "player@example.com" {
		t.Fatalf("session = %+v", session)
	}
	if sessionAuth != "Bearer session-token" {
		t.Fatalf("session Authorization = %q", sessionAuth)
	}

	gameToken, err := client.GameToken(context.Background(), "session-token")
	if err != nil {
		t.Fatalf("GameToken() error = %v", err)
	}
	if gameToken.Token != "game-token" || gameTokenCalls != 1 {
		t.Fatalf("game token = %+v, calls = %d", gameToken, gameTokenCalls)
	}
	if gameTokenAuth != "Bearer session-token" {
		t.Fatalf("game token Authorization = %q", gameTokenAuth)
	}
	if want := time.Date(2026, time.March, 1, 10, 1, 0, 0, time.UTC); !gameToken.ExpiresAt.Equal(want) {
		t.Fatalf("game token expiry = %s, want %s", gameToken.ExpiresAt, want)
	}

	if err := client.Logout(context.Background(), "session-token"); err != nil {
		t.Fatalf("Logout() error = %v", err)
	}
	if logoutAuth != "Bearer session-token" {
		t.Fatalf("logout Authorization = %q", logoutAuth)
	}
}

func TestLoginAlreadyOnlineIsATypedError(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusConflict)
		_, _ = io.WriteString(w, `{"status":"already_online","error":"this account already has an active session"}`)
	}))
	t.Cleanup(server.Close)

	client, err := auth.New(server.URL)
	if err != nil {
		t.Fatalf("auth.New() error = %v", err)
	}
	_, err = client.Login(context.Background(), auth.LoginRequest{
		Email:    "player@example.com",
		Password: "correct horse battery staple",
	})
	if err == nil {
		t.Fatal("Login() accepted a conflict response")
	}
	var apiErr *auth.APIError
	if !errors.As(err, &apiErr) {
		t.Fatalf("error = %T, want *auth.APIError", err)
	}
	if apiErr.StatusCode != http.StatusConflict || apiErr.Status != "already_online" {
		t.Fatalf("APIError = %+v", apiErr)
	}
}

func TestNewRejectsInvalidBaseURLs(t *testing.T) {
	for _, value := range []string{"", "localhost:8091", "ftp://example.com", "http://"} {
		if _, err := auth.New(value); err == nil {
			t.Errorf("auth.New(%q) was accepted", value)
		}
	}
}

func TestClientDoesNotFollowRedirectsWithCredentials(t *testing.T) {
	var redirected bool
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		redirected = true
	}))
	t.Cleanup(target.Close)

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, target.URL, http.StatusTemporaryRedirect)
	}))
	t.Cleanup(server.Close)

	client, err := auth.New(server.URL)
	if err != nil {
		t.Fatalf("auth.New() error = %v", err)
	}
	if _, err := client.Register(context.Background(), auth.RegisterRequest{
		Email:    "player@example.com",
		Password: "correct horse battery staple",
	}); err == nil {
		t.Fatal("Register() accepted a redirect response")
	}
	if redirected {
		t.Fatal("client followed a redirect and forwarded credentials")
	}
}
