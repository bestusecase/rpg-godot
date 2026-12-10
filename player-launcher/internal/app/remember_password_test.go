package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential/credentialtest"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
)

const rememberedPassword = "correct horse battery staple"

func seedCredential(t *testing.T, store credential.Store, authURL, password string) {
	t.Helper()
	if err := store.Save(context.Background(), credential.Credential{
		Email:    "player@example.com",
		AuthURL:  authURL,
		Password: password,
	}); err != nil {
		t.Fatalf("seed credential: %v", err)
	}
}

func loginTestServer(t *testing.T, checkPassword func(string)) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/login" {
			t.Errorf("path = %q", r.URL.Path)
		}
		var request map[string]string
		if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
			t.Errorf("decode login request: %v", err)
		}
		if checkPassword != nil {
			checkPassword(request["password"])
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{
			"status":"authenticated",
			"token":"opaque-session-token",
			"expires_at":"2026-03-02T10:00:00Z",
			"account_id":42,
			"email":"player@example.com"
		}`)
	}))
	t.Cleanup(server.Close)
	return server
}

func TestLoginRememberPasswordIsOptInAndNeverLeaksTheSecret(t *testing.T) {
	server := loginTestServer(t, nil)
	store := credentialtest.New()
	sessionPath := filepath.Join(t.TempDir(), "session.json")

	code, stdout, stderr := runCLIWithStore(t, store, rememberedPassword+"\n",
		"login",
		"--auth-url", server.URL,
		"--email", "player@example.com",
		"--session-file", sessionPath,
		"--remember-password",
	)
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	saved, ok := store.Saved()
	if !ok {
		t.Fatal("--remember-password did not save a credential")
	}
	if saved.Email != "player@example.com" || saved.AuthURL != server.URL || saved.Password != rememberedPassword {
		t.Fatalf("saved credential = %+v", saved)
	}
	combined := stdout + stderr
	if strings.Contains(combined, rememberedPassword) {
		t.Fatalf("CLI output leaks the password:\n%s", combined)
	}
	if strings.Contains(strings.Join(store.Calls(), " "), rememberedPassword) {
		t.Fatalf("credential-store calls leak the password: %v", store.Calls())
	}
	if _, err := session.Load(sessionPath); err != nil {
		t.Fatalf("session was not saved: %v", err)
	}
}

func TestLoginWithoutRememberPasswordStaysOffAndRevokesAnOlderEntry(t *testing.T) {
	server := loginTestServer(t, nil)
	store := credentialtest.New()
	seedCredential(t, store, server.URL, "an older password")
	sessionPath := filepath.Join(t.TempDir(), "session.json")

	code, stdout, stderr := runCLIWithStore(t, store, "a fresh password\n",
		"login",
		"--auth-url", server.URL,
		"--email", "player@example.com",
		"--session-file", sessionPath,
	)
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if _, ok := store.Saved(); ok {
		t.Fatal("login without --remember-password kept a saved credential")
	}
	if !strings.Contains(stdout, "Remember password is off") {
		t.Fatalf("stdout = %q, want the opt-in state to be explicit", stdout)
	}
	if strings.Contains(stdout+stderr, "a fresh password") || strings.Contains(stdout+stderr, "an older password") {
		t.Fatalf("CLI output leaks a password:\n%s\n%s", stdout, stderr)
	}
	calls := strings.Join(store.Calls(), ",")
	if !strings.Contains(calls, "Delete") {
		t.Fatalf("store calls = %v, want the older credential revoked", store.Calls())
	}
}

func TestLoginReportsRememberFailureWithoutLeakingTheSecret(t *testing.T) {
	server := loginTestServer(t, nil)
	store := credentialtest.New()
	store.SaveErr = fmt.Errorf("%w: Secret Service is unavailable", credential.ErrUnavailable)
	sessionPath := filepath.Join(t.TempDir(), "session.json")

	code, stdout, stderr := runCLIWithStore(t, store, rememberedPassword+"\n",
		"login",
		"--auth-url", server.URL,
		"--email", "player@example.com",
		"--session-file", sessionPath,
		"--remember-password",
	)
	if code != ExitOK {
		t.Fatalf("exit = %d, want a completed login with a warning\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if !strings.Contains(stderr, "was not remembered") || !strings.Contains(stderr, "unavailable") {
		t.Fatalf("stderr = %q, want a clear store-failure warning", stderr)
	}
	if _, ok := store.Saved(); ok {
		t.Fatal("a failed save left a credential behind")
	}
	if strings.Contains(stdout+stderr, rememberedPassword) {
		t.Fatalf("CLI output leaks the password:\n%s\n%s", stdout, stderr)
	}
	if _, err := session.Load(sessionPath); err != nil {
		t.Fatalf("the saved session should survive a credential-store failure: %v", err)
	}
}

func TestCredentialForgetRevokesIdempotently(t *testing.T) {
	store := credentialtest.New()
	seedCredential(t, store, "https://auth.example.com", rememberedPassword)

	code, stdout, stderr := runCLIWithStore(t, store, "", "credential", "forget")
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if _, ok := store.Saved(); ok {
		t.Fatal("credential forget left the saved credential behind")
	}
	if !strings.Contains(stdout, "forgotten") {
		t.Fatalf("stdout = %q", stdout)
	}

	code, stdout, stderr = runCLIWithStore(t, store, "", "credential", "forget")
	if code != ExitOK {
		t.Fatalf("second exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if _, ok := store.Saved(); ok {
		t.Fatal("second credential forget left a credential behind")
	}
	if strings.Contains(stdout+stderr, rememberedPassword) {
		t.Fatalf("CLI output leaks the password:\n%s\n%s", stdout, stderr)
	}
}

func TestCredentialForgetReportsStoreFailure(t *testing.T) {
	store := credentialtest.New()
	seedCredential(t, store, "https://auth.example.com", rememberedPassword)
	store.DeleteErr = errors.New("the keyring is locked")

	code, stdout, stderr := runCLIWithStore(t, store, "", "credential", "forget")
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if !strings.Contains(stderr, "could not forget") || !strings.Contains(stderr, "keyring is locked") {
		t.Fatalf("stderr = %q, want a clear store failure", stderr)
	}
	if strings.Contains(stdout+stderr, rememberedPassword) {
		t.Fatalf("CLI output leaks the password:\n%s\n%s", stdout, stderr)
	}
}

func TestRunOnlineSignsInWithARememberedPassword(t *testing.T) {
	var loginPassword string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/login":
			var request map[string]string
			if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
				t.Errorf("decode login request: %v", err)
			}
			loginPassword = request["password"]
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{
				"status":"authenticated",
				"token":"remembered-session-token",
				"expires_at":"2026-03-02T10:00:00Z",
				"account_id":42,
				"email":"player@example.com"
			}`)
		case "/api/v1/game-token":
			if got := r.Header.Get("Authorization"); got != "Bearer remembered-session-token" {
				t.Errorf("game-token Authorization = %q", got)
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, fmt.Sprintf(`{
				"status":"issued",
				"token":"remembered-game-token",
				"expires_at":%q
			}`, time.Now().Add(time.Minute).UTC().Format(time.RFC3339)))
		default:
			t.Errorf("unexpected path %q", r.URL.Path)
		}
	}))
	t.Cleanup(server.Close)

	store := credentialtest.New()
	seedCredential(t, store, server.URL, rememberedPassword)
	sessionPath := filepath.Join(t.TempDir(), "session.json")

	code, stdout, stderr := runCLIWithStore(t, store, "",
		"run",
		"--godot", filepath.Join(t.TempDir(), "missing-godot"),
		"--game=",
		"--mode", "online",
		"--connect", "wss://game.example.test",
		"--session-file", sessionPath,
	)
	if code != ExitError {
		// The fake Godot path does not exist, but authentication and the
		// handoff must have succeeded before the executable check.
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if loginPassword != rememberedPassword {
		t.Fatalf("login password = %q, want the remembered password", loginPassword)
	}
	if strings.Contains(stderr, "login required") {
		t.Fatalf("stderr = %q, want the remembered password to satisfy login", stderr)
	}
	if !strings.Contains(stderr, "start godot") {
		t.Fatalf("stderr = %q, want the launch to fail only at the executable", stderr)
	}
	if strings.Contains(stdout+stderr, rememberedPassword) {
		t.Fatalf("CLI output leaks the password:\n%s\n%s", stdout, stderr)
	}

	savedSession, err := session.Load(sessionPath)
	if err != nil {
		t.Fatalf("remembered login did not save a session: %v", err)
	}
	if savedSession.Token != "remembered-session-token" || savedSession.Email != "player@example.com" {
		t.Fatalf("saved session = %+v", savedSession)
	}
	if _, ok := store.Saved(); !ok {
		t.Fatal("a successful remembered login discarded the credential; it should stay for later launches")
	}
}

func TestRunOnlineClearsARejectedRememberedPasswordAndPromptsForLogin(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/login" {
			t.Errorf("path = %q", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = io.WriteString(w, `{"status":"invalid_credentials","error":"email or password is incorrect"}`)
	}))
	t.Cleanup(server.Close)

	store := credentialtest.New()
	seedCredential(t, store, server.URL, "stale password")
	sessionPath := filepath.Join(t.TempDir(), "session.json")

	code, stdout, stderr := runCLIWithStore(t, store, "",
		"run",
		"--godot", filepath.Join(t.TempDir(), "missing-godot"),
		"--game=",
		"--mode", "online",
		"--connect", "wss://game.example.test",
		"--session-file", sessionPath,
	)
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if !strings.Contains(stderr, "login required") ||
		!strings.Contains(stderr, "remembered password is no longer valid") ||
		!strings.Contains(stderr, "has been removed") ||
		!strings.Contains(stderr, "player-launcher login") {
		t.Fatalf("stderr = %q, want a clear stale-credential login prompt", stderr)
	}
	if _, ok := store.Saved(); ok {
		t.Fatal("an invalid remembered password was not cleared")
	}
	if strings.Contains(stdout+stderr, "stale password") {
		t.Fatalf("CLI output leaks the password:\n%s\n%s", stdout, stderr)
	}
	if _, err := os.Stat(sessionPath); !os.IsNotExist(err) {
		t.Fatalf("an invalid remembered login wrote a session file (err=%v)", err)
	}
}

func TestRunOnlineWithoutARememberedPasswordPromptsForLogin(t *testing.T) {
	store := credentialtest.New()
	sessionPath := filepath.Join(t.TempDir(), "session.json")

	code, _, stderr := runCLIWithStore(t, store, "",
		"run",
		"--godot", filepath.Join(t.TempDir(), "missing-godot"),
		"--game=",
		"--mode", "online",
		"--connect", "wss://game.example.test",
		"--session-file", sessionPath,
	)
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if !strings.Contains(stderr, "login required") || !strings.Contains(stderr, "--remember-password") {
		t.Fatalf("stderr = %q, want a login prompt that names the opt-in flag", stderr)
	}
}

func TestLogoutForgetsARememberedPassword(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/logout" {
			t.Errorf("path = %q", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"status":"logged_out"}`)
	}))
	t.Cleanup(server.Close)

	sessionPath := filepath.Join(t.TempDir(), "session.json")
	if err := session.Save(sessionPath, session.Session{
		Version:   session.Version,
		AuthURL:   server.URL,
		Token:     "opaque-session-token",
		ExpiresAt: time.Now().Add(time.Hour).Unix(),
		AccountID: 42,
		Email:     "player@example.com",
	}); err != nil {
		t.Fatalf("save session: %v", err)
	}
	store := credentialtest.New()
	seedCredential(t, store, server.URL, rememberedPassword)

	code, stdout, stderr := runCLIWithStore(t, store, "", "logout", "--session-file", sessionPath)
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if _, ok := store.Saved(); ok {
		t.Fatal("logout left the remembered password behind")
	}
	if _, err := os.Stat(sessionPath); !os.IsNotExist(err) {
		t.Fatalf("logout left the session file behind (err=%v)", err)
	}
	if strings.Contains(stdout+stderr, rememberedPassword) {
		t.Fatalf("CLI output leaks the password:\n%s\n%s", stdout, stderr)
	}
}
