package app

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential/credentialtest"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/launcher"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
)

func TestRunOnlineRequiresConnectURL(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := MainWithOptions(nil, []string{
		"run",
		"--godot", filepath.Join(t.TempDir(), "unused-godot"),
		"--mode", "online",
	}, Options{CredentialStore: credentialtest.New()}, &stdout, &stderr)
	if code != ExitUsage {
		t.Fatalf("exit = %d, want %d\nstderr:\n%s", code, ExitUsage, stderr.String())
	}
	if !strings.Contains(stderr.String(), "--connect") {
		t.Fatalf("missing --connect guidance:\n%s", stderr.String())
	}
}

func TestRunOfflineRejectsConnectURL(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := MainWithOptions(nil, []string{
		"run",
		"--godot", filepath.Join(t.TempDir(), "unused-godot"),
		"--mode", "offline",
		"--connect", "wss://game.example.test",
	}, Options{CredentialStore: credentialtest.New()}, &stdout, &stderr)
	if code != ExitUsage {
		t.Fatalf("exit = %d, want %d\nstderr:\n%s", code, ExitUsage, stderr.String())
	}
	if !strings.Contains(stderr.String(), "only valid with --mode online") {
		t.Fatalf("offline --connect guidance missing:\n%s", stderr.String())
	}
}

func TestRunOnlinePassesConnectAsGameArgument(t *testing.T) {
	const (
		savedSessionToken = "saved-session-token-secret"
		freshGameToken    = "fresh-game-token-secret"
	)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/game-token" {
			t.Errorf("path = %q", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, fmt.Sprintf(
			`{"status":"issued","token":%q,"expires_at":%q}`,
			freshGameToken,
			time.Now().Add(time.Minute).UTC().Format(time.RFC3339),
		))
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

	originalRun := runClient
	t.Cleanup(func() { runClient = originalRun })
	var captured launcher.Config
	runClient = func(_ context.Context, config launcher.Config) error {
		captured = config
		return nil
	}

	var stdout, stderr bytes.Buffer
	code := MainWithOptions(nil, []string{
		"run",
		"--godot", filepath.Join(t.TempDir(), "unused-godot"),
		"--mode", "online",
		"--connect", "wss://game.example.test",
		"--session-file", sessionPath,
		"--", "--headless",
	}, Options{CredentialStore: credentialtest.New()}, &stdout, &stderr)
	if code != ExitOK {
		t.Fatalf("exit = %d, want %d\nstdout:\n%s\nstderr:\n%s", code, ExitOK, stdout.String(), stderr.String())
	}
	if len(captured.UserArgs) != 1 || captured.UserArgs[0] != "--connect=wss://game.example.test" {
		t.Fatalf("UserArgs = %v, want the connect URL after the -- separator", captured.UserArgs)
	}
	if len(captured.ExtraArgs) != 1 || captured.ExtraArgs[0] != "--headless" {
		t.Fatalf("ExtraArgs = %v, want engine args before the -- separator", captured.ExtraArgs)
	}
}
