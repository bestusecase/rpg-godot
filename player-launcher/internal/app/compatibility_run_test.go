package app

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/compat"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential/credentialtest"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/launcher"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
)

func TestRunOnlineCompatibilityMismatchOffersUpdateWithoutLeakingTokens(t *testing.T) {
	const (
		savedSessionToken = "saved-session-token-secret"
		freshGameToken    = "fresh-game-token-secret"
	)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/game-token" {
			t.Errorf("path = %q", r.URL.Path)
		}
		if got := r.Header.Get("Authorization"); got != "Bearer "+savedSessionToken {
			t.Errorf("Authorization = %q", got)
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
	originalCheck := checkCompatibleRelease
	runClient = func(_ context.Context, config launcher.Config) error {
		// The real Godot client prints this one structured line after the
		// server's pre-entry gate rejects it.
		_, _ = io.WriteString(config.Stderr, `CLIENT REJECTED {"code":"incompatible_protocol","reason":"client_too_old",`+
			`"reason_code":"update_required","update_required":true,`+
			`"required_protocol":1,"client_protocol":0,"required_content_schema":1}`+"\n")
		return errors.New("godot exited: exit status 1")
	}
	checkCompatibleRelease = func(context.Context, compat.CheckConfig) compat.ReleaseStatus {
		return compat.ReleaseStatus{Status: compat.StatusAvailable, Version: "0.2.0", Available: true}
	}
	t.Cleanup(func() {
		runClient = originalRun
		checkCompatibleRelease = originalCheck
	})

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
		t.Fatalf("exit = %d, want %d\nstdout:\n%s\nstderr:\n%s",
			code, ExitError, stdout.String(), stderr.String())
	}
	output := stderr.String()
	for _, want := range []string{
		"update required",
		"network protocol",
		"compatible release 0.2.0 is available",
		"player-launcher update --with-client",
		"--required-protocol=1",
		"--required-content-schema=1",
	} {
		if !strings.Contains(output, want) {
			t.Fatalf("compatibility output missing %q:\n%s", want, output)
		}
	}
	for _, secret := range []string{savedSessionToken, freshGameToken} {
		if strings.Contains(stdout.String(), secret) || strings.Contains(output, secret) {
			t.Fatalf("launcher output leaked %q:\nstdout:\n%s\nstderr:\n%s",
				secret, stdout.String(), output)
		}
	}
}
