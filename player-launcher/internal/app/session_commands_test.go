package app

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential/credentialtest"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/handoff"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
)

func TestLoginCommandSavesAPrivateSessionWithoutLeakingSecrets(t *testing.T) {
	var received map[string]string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/login" {
			t.Errorf("path = %q", r.URL.Path)
		}
		if r.URL.RawQuery != "" {
			t.Errorf("request URL contains a query string: %q", r.URL.RawQuery)
		}
		if err := json.NewDecoder(r.Body).Decode(&received); err != nil {
			t.Errorf("decode login request: %v", err)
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

	password := "correct horse battery staple"
	sessionPath := filepath.Join(t.TempDir(), "private", "session.json")
	code, stdout, stderr := runCLI(t, password+"\n",
		"login",
		"--auth-url", server.URL,
		"--email", "player@example.com",
		"--session-file", sessionPath,
	)
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if received["email"] != "player@example.com" || received["password"] != password {
		t.Fatalf("login request = %v", received)
	}
	if !strings.Contains(stdout, "Login successful") || !strings.Contains(stdout, "2026-03-02T10:00:00Z") {
		t.Fatalf("stdout = %q", stdout)
	}
	combined := stdout + stderr
	if strings.Contains(combined, password) || strings.Contains(combined, "opaque-session-token") {
		t.Fatalf("CLI output leaks a password or session token:\n%s", combined)
	}

	loaded, err := session.Load(sessionPath)
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if loaded.Token != "opaque-session-token" ||
		loaded.AuthURL != server.URL ||
		loaded.Email != "player@example.com" ||
		loaded.AccountID != 42 ||
		loaded.ExpiresAt != time.Date(2026, time.March, 2, 10, 0, 0, 0, time.UTC).Unix() {
		t.Fatalf("saved session = %+v", loaded)
	}

	raw, err := os.ReadFile(sessionPath)
	if err != nil {
		t.Fatalf("read session file: %v", err)
	}
	if strings.Contains(strings.ToLower(string(raw)), "password") {
		t.Fatalf("session file contains a password field: %s", raw)
	}
	if runtime.GOOS != "windows" {
		info, err := os.Stat(sessionPath)
		if err != nil {
			t.Fatalf("stat session file: %v", err)
		}
		if got := info.Mode().Perm(); got != 0o600 {
			t.Fatalf("session file mode = %04o, want 0600", got)
		}
		dirInfo, err := os.Stat(filepath.Dir(sessionPath))
		if err != nil {
			t.Fatalf("stat session directory: %v", err)
		}
		if got := dirInfo.Mode().Perm(); got != 0700 {
			t.Fatalf("session directory mode = %04o, want 0700", got)
		}
	}
}

func TestLoginCommandReportsAlreadyOnlineWithoutSavingASession(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusConflict)
		_, _ = io.WriteString(w, `{"status":"already_online","error":"this account already has an active session"}`)
	}))
	t.Cleanup(server.Close)

	sessionPath := filepath.Join(t.TempDir(), "session.json")
	code, stdout, stderr := runCLI(t, "correct horse battery staple\n",
		"login",
		"--auth-url", server.URL,
		"--email", "player@example.com",
		"--session-file", sessionPath,
	)
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if strings.Contains(stdout, "Login successful") {
		t.Fatalf("stdout reports success: %q", stdout)
	}
	if !strings.Contains(stderr, "already online") {
		t.Fatalf("stderr = %q, want a clear already-online message", stderr)
	}
	if _, err := os.Stat(sessionPath); !os.IsNotExist(err) {
		t.Fatalf("already-online login wrote a session file (err=%v)", err)
	}
}

func TestLogoutCommandRevokesAndRemovesTheSessionIdempotently(t *testing.T) {
	var (
		authHeader string
		calls      int
	)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		if r.URL.Path != "/api/v1/logout" {
			t.Errorf("path = %q", r.URL.Path)
		}
		authHeader = r.Header.Get("Authorization")
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"status":"logged_out","message":"done"}`)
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

	code, stdout, stderr := runCLI(t, "", "logout", "--session-file", sessionPath)
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if !strings.Contains(stdout, "Logged out") {
		t.Fatalf("stdout = %q", stdout)
	}
	if authHeader != "Bearer opaque-session-token" {
		t.Fatalf("Authorization = %q", authHeader)
	}
	if calls != 1 {
		t.Fatalf("service calls = %d, want 1", calls)
	}
	if _, err := os.Stat(sessionPath); !os.IsNotExist(err) {
		t.Fatalf("session file still exists after logout (err=%v)", err)
	}

	code, stdout, stderr = runCLI(t, "", "logout", "--session-file", sessionPath)
	if code != ExitOK {
		t.Fatalf("second logout exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if !strings.Contains(stdout, "Already logged out") {
		t.Fatalf("second logout stdout = %q", stdout)
	}
	if calls != 1 {
		t.Fatalf("second logout called the service %d times total", calls)
	}
}

func TestRunOnlineRequiresASavedSession(t *testing.T) {
	sessionPath := filepath.Join(t.TempDir(), "missing.json")
	var stdout, stderr bytes.Buffer
	code := MainWithOptions(nil, []string{
		"run",
		"--godot", filepath.Join(t.TempDir(), "unused-godot"),
		"--game=",
		"--mode", "online",
		"--connect", "wss://game.example.test",
		"--session-file", sessionPath,
	}, Options{CredentialStore: credentialtest.New()}, &stdout, &stderr)
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if !strings.Contains(stderr.String(), "login required") {
		t.Fatalf("stderr = %q, want a login-required message", stderr.String())
	}
	if !strings.Contains(stderr.String(), "player-launcher login") {
		t.Fatalf("stderr = %q, want a login hint", stderr.String())
	}
}

func TestRunOnlineClearsARejectedSavedSessionAndPromptsForLogin(t *testing.T) {
	for _, statusCode := range []int{http.StatusUnauthorized, http.StatusForbidden} {
		t.Run(http.StatusText(statusCode), func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/api/v1/game-token" {
					t.Errorf("path = %q", r.URL.Path)
				}
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(statusCode)
				_, _ = io.WriteString(w, `{"status":"invalid_session","error":"session is invalid or expired"}`)
			}))
			t.Cleanup(server.Close)

			sessionPath := filepath.Join(t.TempDir(), "session.json")
			if err := session.Save(sessionPath, session.Session{
				Version:   session.Version,
				AuthURL:   server.URL,
				Token:     "revoked-session-token",
				ExpiresAt: time.Now().Add(time.Hour).Unix(),
				AccountID: 42,
				Email:     "player@example.com",
			}); err != nil {
				t.Fatalf("save session: %v", err)
			}

			var stdout, stderr bytes.Buffer
			code := MainWithOptions(nil, []string{
				"run",
				"--godot", filepath.Join(t.TempDir(), "unused-godot"),
				"--game=",
				"--mode", "online",
				"--connect", "wss://game.example.test",
				"--session-file", sessionPath,
			}, Options{CredentialStore: credentialtest.New()}, &stdout, &stderr)
			if code != ExitError {
				t.Fatalf("exit = %d, want %d", code, ExitError)
			}
			if !strings.Contains(stderr.String(), "login required") ||
				!strings.Contains(stderr.String(), "no longer valid") ||
				!strings.Contains(stderr.String(), "player-launcher login") {
				t.Fatalf("stderr = %q, want a cleared-session login prompt", stderr.String())
			}
			if strings.Contains(stdout.String(), "revoked-session-token") ||
				strings.Contains(stderr.String(), "revoked-session-token") {
				t.Fatalf("output leaks the rejected token:\n%s\n%s", stdout.String(), stderr.String())
			}
			if _, err := os.Stat(sessionPath); !os.IsNotExist(err) {
				t.Fatalf("rejected session file still exists (err=%v)", err)
			}
		})
	}
}

func TestRunOnlineClearsAnExpiredSavedSession(t *testing.T) {
	sessionPath := filepath.Join(t.TempDir(), "session.json")
	if err := session.Save(sessionPath, session.Session{
		Version:   session.Version,
		AuthURL:   "http://127.0.0.1:1",
		Token:     "expired-session-token",
		ExpiresAt: time.Now().Add(-time.Minute).Unix(),
		AccountID: 42,
		Email:     "player@example.com",
	}); err != nil {
		t.Fatalf("save session: %v", err)
	}

	var stdout, stderr bytes.Buffer
	code := MainWithOptions(nil, []string{
		"run",
		"--godot", filepath.Join(t.TempDir(), "unused-godot"),
		"--game=",
		"--mode", "online",
		"--connect", "wss://game.example.test",
		"--session-file", sessionPath,
	}, Options{CredentialStore: credentialtest.New()}, &stdout, &stderr)
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if !strings.Contains(stderr.String(), "login required") ||
		!strings.Contains(stderr.String(), "expired") ||
		!strings.Contains(stderr.String(), "cleared") {
		t.Fatalf("stderr = %q, want an expired-and-cleared login prompt", stderr.String())
	}
	if _, err := os.Stat(sessionPath); !os.IsNotExist(err) {
		t.Fatalf("expired session file still exists (err=%v)", err)
	}
}

func TestRunOfflineRequiresAnOfflineSession(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := MainWithOptions(nil, []string{
		"run",
		"--godot", filepath.Join(t.TempDir(), "missing-godot"),
		"--game=",
		"--mode", "offline",
		"--session-file", filepath.Join(t.TempDir(), "missing.json"),
		"--offline-data-dir", t.TempDir(),
	}, Options{CredentialStore: credentialtest.New()}, &stdout, &stderr)
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if !strings.Contains(stderr.String(), "login required") {
		t.Fatalf("stderr = %q, want an offline login prompt", stderr.String())
	}
	if !strings.Contains(stderr.String(), "player-launcher login") {
		t.Fatalf("stderr = %q, want a login hint", stderr.String())
	}
}

// lockedBuffer serializes the launcher log and child output, which are written
// from separate goroutines.
type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

type appGodotCapture struct {
	Args       []string `json:"args"`
	Env        []string `json:"env"`
	Descriptor []byte   `json:"descriptor"`
}

// TestAppGodotHelperProcess is the fake Godot executable used by the online
// launch test. It performs the real descriptor handshake and records its argv,
// environment, and descriptor.
func TestAppGodotHelperProcess(t *testing.T) {
	if os.Getenv("GO_WANT_APP_GODOT_HELPER") != "1" {
		return
	}

	capturePath := os.Getenv("APP_GODOT_CAPTURE")
	if capturePath == "" {
		t.Fatal("APP_GODOT_CAPTURE is not set")
	}

	descriptorPath := ""
	for _, arg := range os.Args {
		if strings.HasPrefix(arg, "--handoff-file=") {
			descriptorPath = strings.TrimPrefix(arg, "--handoff-file=")
		}
	}
	if descriptorPath == "" {
		t.Fatal("handoff descriptor argument is missing")
	}

	raw, err := os.ReadFile(descriptorPath)
	if err != nil {
		t.Fatalf("read descriptor: %v", err)
	}
	var descriptor handoff.Descriptor
	if err := json.Unmarshal(raw, &descriptor); err != nil {
		t.Fatalf("decode descriptor: %v", err)
	}
	capture := appGodotCapture{Args: os.Args, Env: os.Environ(), Descriptor: raw}
	encoded, err := json.Marshal(capture)
	if err != nil {
		t.Fatalf("encode capture: %v", err)
	}
	if err := os.WriteFile(capturePath, encoded, 0o600); err != nil {
		t.Fatalf("write capture: %v", err)
	}

	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", descriptor.Port), 5*time.Second)
	if err != nil {
		t.Fatalf("dial handoff: %v", err)
	}
	defer conn.Close()
	if _, err := fmt.Fprintf(conn, "HELLO %s %s\n", descriptor.Protocol, descriptor.Token); err != nil {
		t.Fatalf("write hello: %v", err)
	}
	if err := conn.SetReadDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatalf("set deadline: %v", err)
	}
	reply := make([]byte, 16)
	n, err := conn.Read(reply)
	if err != nil {
		t.Fatalf("read reply: %v", err)
	}
	if got := strings.TrimSpace(string(reply[:n])); got != "OK" {
		t.Fatalf("reply = %q, want OK", got)
	}

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(descriptorPath); os.IsNotExist(err) {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	time.Sleep(50 * time.Millisecond)
}

func TestRunOnlineDeliversAFreshGameTokenToTheDescriptor(t *testing.T) {
	const (
		savedSessionToken = "saved-session-token"
		gameToken         = "fresh-game-token-from-auth-service"
	)
	var (
		gameTokenAuth   string
		gameTokenAuthMu sync.Mutex
	)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/game-token" {
			t.Errorf("path = %q", r.URL.Path)
		}
		gameTokenAuthMu.Lock()
		gameTokenAuth = r.Header.Get("Authorization")
		gameTokenAuthMu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{
			"status":"issued",
			"token":"`+gameToken+`",
			"expires_at":"`+time.Now().Add(time.Minute).UTC().Format(time.RFC3339)+`"
		}`)
	}))
	t.Cleanup(server.Close)

	sessionPath := filepath.Join(t.TempDir(), "session.json")
	if err := session.Save(sessionPath, session.Session{
		Version:   session.Version,
		AuthURL:   server.URL,
		Token:     savedSessionToken,
		ExpiresAt: time.Now().Add(time.Hour).Unix(),
		AccountID: 42,
		Email:     "player@example.com",
	}); err != nil {
		t.Fatalf("save session: %v", err)
	}

	capturePath := filepath.Join(t.TempDir(), "godot-capture.json")
	t.Setenv("GO_WANT_APP_GODOT_HELPER", "1")
	t.Setenv("APP_GODOT_CAPTURE", capturePath)

	var stdout, stderr lockedBuffer
	code := MainWithOptions(nil, []string{
		"run",
		"--godot", os.Args[0],
		"--game=",
		"--mode", "online",
		"--connect", "wss://game.example.test",
		"--session-file", sessionPath,
		"--", "-test.run=TestAppGodotHelperProcess",
	}, Options{CredentialStore: credentialtest.New()}, &stdout, &stderr)
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
	}
	gameTokenAuthMu.Lock()
	authHeader := gameTokenAuth
	gameTokenAuthMu.Unlock()
	if authHeader != "Bearer "+savedSessionToken {
		t.Fatalf("game-token Authorization = %q", authHeader)
	}

	raw, err := os.ReadFile(capturePath)
	if err != nil {
		t.Fatalf("read godot capture: %v", err)
	}
	var capture appGodotCapture
	if err := json.Unmarshal(raw, &capture); err != nil {
		t.Fatalf("decode godot capture: %v", err)
	}
	var descriptor handoff.Descriptor
	if err := json.Unmarshal(capture.Descriptor, &descriptor); err != nil {
		t.Fatalf("decode descriptor: %v", err)
	}
	if descriptor.GameToken != gameToken {
		t.Fatalf("descriptor game token = %q, want the auth service token", descriptor.GameToken)
	}
	if descriptor.GameTokenExpiresAt <= time.Now().Unix() {
		t.Fatalf("descriptor game token expiry = %d, want a future timestamp", descriptor.GameTokenExpiresAt)
	}

	for _, entries := range [][]string{capture.Args, capture.Env} {
		for _, entry := range entries {
			if strings.Contains(entry, gameToken) || strings.Contains(entry, savedSessionToken) {
				t.Fatalf("child process input leaked an auth token: %q", entry)
			}
		}
	}
	combined := stdout.String() + stderr.String()
	if strings.Contains(combined, gameToken) || strings.Contains(combined, savedSessionToken) {
		t.Fatalf("launcher output leaked an auth token:\n%s", combined)
	}
	if strings.Contains(strings.ToLower(string(capture.Descriptor)), "password") {
		t.Fatal("handoff descriptor mentions a password")
	}
}
