package app

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential/credentialtest"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/presenter"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
)

const windowPassword = "window secret passphrase"

type fakePortal struct {
	mu            sync.Mutex
	sessionStatus int
	loginStatus   int
	logouts       []string
	expiresAt     time.Time
	server        *httptest.Server
}

func newFakePortal(t *testing.T) *fakePortal {
	t.Helper()
	portal := &fakePortal{expiresAt: time.Now().Add(2 * time.Hour).UTC().Truncate(time.Second)}
	portal.server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		portal.mu.Lock()
		defer portal.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/v1/login":
			if portal.loginStatus != 0 {
				w.WriteHeader(portal.loginStatus)
				_, _ = io.WriteString(w, `{"status":"invalid_credentials","error":"email or password is incorrect"}`)
				return
			}
			var request map[string]string
			_ = json.NewDecoder(r.Body).Decode(&request)
			if request["password"] != windowPassword {
				w.WriteHeader(http.StatusUnauthorized)
				_, _ = io.WriteString(w, `{"status":"invalid_credentials","error":"email or password is incorrect"}`)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status": "authenticated", "token": "window-session", "account_id": 7,
				"email": "player@example.com", "expires_at": portal.expiresAt.Format(time.RFC3339),
			})
		case "/api/v1/session":
			if portal.sessionStatus != 0 {
				w.WriteHeader(portal.sessionStatus)
				_, _ = io.WriteString(w, `{"status":"invalid_session","error":"session is invalid or expired"}`)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status": "valid", "account_id": 7, "email": "player@example.com",
				"session_id": 1, "expires_at": portal.expiresAt.Format(time.RFC3339),
			})
		case "/api/v1/logout":
			portal.logouts = append(portal.logouts, r.Header.Get("Authorization"))
			_, _ = io.WriteString(w, `{"status":"logged_out"}`)
		default:
			t.Errorf("unexpected path %q", r.URL.Path)
		}
	}))
	t.Cleanup(portal.server.Close)
	return portal
}

func newTestWindow(t *testing.T, portal *fakePortal, store credential.Store) (*presenter.Presenter, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "state", "session.json")
	ports := newWindowPorts(windowConfig{
		SessionPath: path,
		AuthURL:     portal.server.URL,
		GameURL:     "wss://game.example.test",
		Credentials: store,
		Stdout:      io.Discard,
		Stderr:      io.Discard,
	})
	ports.CheckUpdate = nil
	return presenter.New(ports), path
}

func filesContaining(t *testing.T, root, needle string) []string {
	t.Helper()
	var found []string
	_ = filepath.WalkDir(root, func(path string, entry os.DirEntry, err error) error {
		if err != nil || entry.IsDir() {
			return nil
		}
		if raw, readErr := os.ReadFile(path); readErr == nil && strings.Contains(string(raw), needle) {
			found = append(found, path)
		}
		return nil
	})
	return found
}

func TestWindowRememberPasswordGoesOnlyToTheCredentialStore(t *testing.T) {
	portal := newFakePortal(t)
	store := credentialtest.New()
	p, path := newTestWindow(t, portal, store)
	p.SetRememberPassword(true)

	if err := p.SignIn(context.Background(), "player@example.com", windowPassword); err != nil {
		t.Fatalf("SignIn() error = %v", err)
	}
	saved, ok := store.Saved()
	if !ok || saved.Password != windowPassword || saved.AuthURL != portal.server.URL {
		t.Fatalf("credential store = %+v ok=%v", saved, ok)
	}
	if hits := filesContaining(t, filepath.Dir(filepath.Dir(path)), windowPassword); len(hits) != 0 {
		t.Fatalf("the password reached the filesystem: %v", hits)
	}
	stored, err := session.Load(path)
	if err != nil {
		t.Fatalf("session.Load() error = %v", err)
	}
	if stored.ExpiresAt != portal.expiresAt.Unix() {
		t.Fatalf("session expiry = %d, want the service's %d", stored.ExpiresAt, portal.expiresAt.Unix())
	}
	if runtime.GOOS != "windows" {
		if info, err := os.Stat(path); err != nil || info.Mode().Perm() != 0o600 {
			t.Fatalf("session file mode = %v err=%v", info, err)
		}
	}
}

func TestWindowDefaultStoresNoPasswordAnywhere(t *testing.T) {
	portal := newFakePortal(t)
	store := credentialtest.New()
	p, path := newTestWindow(t, portal, store)
	if err := p.SignIn(context.Background(), "player@example.com", windowPassword); err != nil {
		t.Fatalf("SignIn() error = %v", err)
	}
	if _, ok := store.Saved(); ok {
		t.Fatal("a password was remembered without opt-in")
	}
	if hits := filesContaining(t, filepath.Dir(filepath.Dir(path)), windowPassword); len(hits) != 0 {
		t.Fatalf("the password reached the filesystem: %v", hits)
	}
}

func TestWindowUnavailableCredentialStoreWarnsAndWritesNoFile(t *testing.T) {
	portal := newFakePortal(t)
	store := credentialtest.New()
	store.SaveErr = credential.ErrUnavailable
	p, path := newTestWindow(t, portal, store)
	p.SetRememberPassword(true)
	if err := p.SignIn(context.Background(), "player@example.com", windowPassword); err != nil {
		t.Fatalf("SignIn() error = %v", err)
	}
	got := p.Snapshot()
	if !got.SignedIn || got.PasswordRemembered || got.Warning == "" {
		t.Fatalf("snapshot = %+v", got)
	}
	if hits := filesContaining(t, filepath.Dir(filepath.Dir(path)), windowPassword); len(hits) != 0 {
		t.Fatalf("a plaintext fallback exists: %v", hits)
	}
}

func TestWindowRestoresSavedSessionAtStartup(t *testing.T) {
	portal := newFakePortal(t)
	p, path := newTestWindow(t, portal, credentialtest.New())
	if err := session.Save(path, session.Session{
		Version: session.Version, AuthURL: portal.server.URL, Token: "saved-session",
		ExpiresAt: portal.expiresAt.Unix(), Email: "player@example.com",
	}); err != nil {
		t.Fatal(err)
	}
	p.Start(context.Background())
	if got := p.Snapshot(); !got.SignedIn || got.Screen != presenter.ScreenMain || got.AccountEmail != "player@example.com" {
		t.Fatalf("snapshot = %+v", got)
	}
}

func TestWindowClearsExpiredAndRejectedSessionsToLogin(t *testing.T) {
	cases := []struct {
		name   string
		expiry func(*fakePortal) int64
		reject bool
		want   string
	}{
		{"expired", func(*fakePortal) int64 { return time.Now().Add(-time.Minute).Unix() }, false, "expired"},
		{"rejected", func(p *fakePortal) int64 { return p.expiresAt.Unix() }, true, "rejected"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			portal := newFakePortal(t)
			if tc.reject {
				portal.sessionStatus = http.StatusUnauthorized
			}
			p, path := newTestWindow(t, portal, credentialtest.New())
			if err := session.Save(path, session.Session{
				Version: session.Version, AuthURL: portal.server.URL, Token: "saved-session",
				ExpiresAt: tc.expiry(portal), Email: "player@example.com",
			}); err != nil {
				t.Fatal(err)
			}
			p.Start(context.Background())
			got := p.Snapshot()
			if got.SignedIn || got.Screen != presenter.ScreenSignIn || !strings.Contains(got.Notice, tc.want) {
				t.Fatalf("snapshot = %+v", got)
			}
			if _, err := session.Load(path); !errors.Is(err, session.ErrNoSession) {
				t.Fatalf("the dead session file survived: %v", err)
			}
		})
	}
}

func TestWindowLogoutRevokesSessionAndDeletesTheCredential(t *testing.T) {
	portal := newFakePortal(t)
	store := credentialtest.New()
	p, path := newTestWindow(t, portal, store)
	p.SetRememberPassword(true)
	if err := p.SignIn(context.Background(), "player@example.com", windowPassword); err != nil {
		t.Fatalf("SignIn() error = %v", err)
	}
	p.Logout(context.Background())
	if len(portal.logouts) != 1 || portal.logouts[0] != "Bearer window-session" {
		t.Fatalf("logout calls = %v", portal.logouts)
	}
	if _, ok := store.Saved(); ok {
		t.Fatal("logout left the remembered password behind")
	}
	if _, err := session.Load(path); !errors.Is(err, session.ErrNoSession) {
		t.Fatalf("session file survived logout: %v", err)
	}
}

func TestWindowRememberedPasswordSignsInAfterSessionExpiry(t *testing.T) {
	portal := newFakePortal(t)
	store := credentialtest.New()
	_ = store.Save(context.Background(), credential.Credential{
		Email: "player@example.com", AuthURL: portal.server.URL, Password: windowPassword,
	})
	p, path := newTestWindow(t, portal, store)
	p.Start(context.Background())
	if got := p.Snapshot(); !got.SignedIn || !got.PasswordRemembered {
		t.Fatalf("snapshot = %+v", got)
	}
	if stored, err := session.Load(path); err != nil || stored.Token != "window-session" {
		t.Fatalf("session = %+v err=%v", stored, err)
	}
}

func TestWindowStaleRememberedPasswordIsRemoved(t *testing.T) {
	portal := newFakePortal(t)
	store := credentialtest.New()
	_ = store.Save(context.Background(), credential.Credential{
		Email: "player@example.com", AuthURL: portal.server.URL, Password: "an old password",
	})
	p, _ := newTestWindow(t, portal, store)
	p.Start(context.Background())
	if _, ok := store.Saved(); ok {
		t.Fatal("a rejected remembered password was kept")
	}
	if got := p.Snapshot(); got.SignedIn || got.Screen != presenter.ScreenSignIn {
		t.Fatalf("snapshot = %+v", got)
	}
}
