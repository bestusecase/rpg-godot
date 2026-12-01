package offline

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/launcher"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
	"github.com/bestusecase/rpg-godot/services/data-deploy/deploy"
)

type fakeContentPoller struct {
	closed *bool
}

func (f fakeContentPoller) Close() error {
	if f.closed != nil {
		*f.closed = true
	}
	return nil
}

func TestNormalizeUsesTheIsolatedOfflineDirectory(t *testing.T) {
	t.Setenv(EnvContentRepo, "")
	t.Setenv(EnvContentState, "")
	t.Setenv(EnvContentPoll, "")
	dataDir := t.TempDir()
	cfg := Config{
		DataDir:     dataDir,
		GodotBinary: "/godot",
		AuthBinary:  "/auth-portal",
		GameDir:     "/game",
		AuthAddress: DefaultAuthAddress,
	}
	if err := cfg.Normalize(); err != nil {
		t.Fatalf("Normalize: %v", err)
	}
	if got, want := cfg.DatabasePath, filepath.Join(dataDir, "auth.db"); got != want {
		t.Fatalf("database path = %q, want %q", got, want)
	}
	if got, want := cfg.SessionFile, filepath.Join(dataDir, "session.json"); got != want {
		t.Fatalf("session file = %q, want %q", got, want)
	}
	if strings.Contains(strings.ToLower(cfg.DatabasePath), "online") {
		t.Fatalf("offline database path mentions online: %q", cfg.DatabasePath)
	}
	if strings.Contains(strings.ToLower(cfg.SessionFile), "online") {
		t.Fatalf("offline session path mentions online: %q", cfg.SessionFile)
	}
	if cfg.ServerBinary != "/godot" {
		t.Fatalf("server binary = %q, want the Godot binary by default", cfg.ServerBinary)
	}
	if got, want := cfg.ContentStatePath, filepath.Join(dataDir, "content", "state.json"); got != want {
		t.Fatalf("content state path = %q, want %q", got, want)
	}
	if cfg.ContentMainBranch != deploy.DefaultMainBranch {
		t.Fatalf("content main branch = %q, want %q", cfg.ContentMainBranch, deploy.DefaultMainBranch)
	}
	if cfg.ContentPollInterval != deploy.DefaultPollInterval {
		t.Fatalf("content poll interval = %s, want %s", cfg.ContentPollInterval, deploy.DefaultPollInterval)
	}
	if cfg.ContentValidateTimeout != deploy.DefaultValidateTimeout {
		t.Fatalf("content validate timeout = %s, want %s", cfg.ContentValidateTimeout, deploy.DefaultValidateTimeout)
	}
	if cfg.ContentPollMS != defaultContentPollMS {
		t.Fatalf("content poll ms = %d, want %d", cfg.ContentPollMS, defaultContentPollMS)
	}
}

func TestNormalizeRejectsNonLoopbackAuthAddress(t *testing.T) {
	cfg := Config{
		DataDir:     t.TempDir(),
		GodotBinary: "/godot",
		AuthBinary:  "/auth-portal",
		AuthAddress: "0.0.0.0:8091",
	}
	err := cfg.Normalize()
	if err == nil || !strings.Contains(err.Error(), "loopback") {
		t.Fatalf("Normalize error = %v, want a loopback-only rejection", err)
	}
}

func TestAuthArgumentsAreOfflineAndIsolated(t *testing.T) {
	cfg := Config{
		DataDir:      "/data/offline",
		DatabasePath: "/data/offline/auth.db",
		AuthAddress:  "127.0.0.1:8091",
	}
	args := authArgs(cfg)
	joined := strings.Join(args, " ")
	for _, want := range []string{
		"-mode offline",
		"-db /data/offline/auth.db",
		"-addr 127.0.0.1:8091",
	} {
		if !strings.Contains(joined, want) {
			t.Fatalf("auth args %q are missing %q", joined, want)
		}
	}
	if strings.Contains(joined, "join-code") {
		t.Fatalf("offline auth args demand a join code: %q", joined)
	}
}

func TestServerArgumentsUseEphemeralLoopbackAndTheLocalAuthURL(t *testing.T) {
	cfg := Config{
		GameDir:          "/game",
		ServerExtraArgs:  []string{"--headless-extra"},
		ContentStatePath: "/data/offline/content/state.json",
		ContentPollMS:    250,
	}
	args := serverArgs(cfg, "http://127.0.0.1:8091")
	joined := strings.Join(args, " ")
	for _, want := range []string{
		"--headless",
		"--path /game",
		"--headless-extra",
		"-- --server",
		"--bind=127.0.0.1",
		"--port=0",
		"--auth-url=http://127.0.0.1:8091",
		"--server-id=offline",
		"--content-state=/data/offline/content/state.json",
		"--content-poll-ms=250",
	} {
		if !strings.Contains(joined, want) {
			t.Fatalf("server args %q are missing %q", joined, want)
		}
	}
}

func TestServerArgumentsOmitContentStateWhenUnset(t *testing.T) {
	args := serverArgs(Config{GameDir: "/game"}, "http://127.0.0.1:8091")
	if joined := strings.Join(args, " "); strings.Contains(joined, "--content-state=") {
		t.Fatalf("server args %q contain a content state without a path", joined)
	}
}

func TestSanitizedAuthEnvironmentDropsOnlineAndJoinCodeSettings(t *testing.T) {
	env := sanitizedAuthEnvironment([]string{
		"PATH=/bin",
		"AUTH_MODE=online",
		"AUTH_DB_PATH=/data/online/auth.db",
		"AUTH_JOIN_CODE=shared-secret",
		"AUTH_TLS_CERT_FILE=/cert.pem",
		"KEEP=value",
	})
	joined := strings.Join(env, "\n")
	for _, forbidden := range []string{"AUTH_MODE", "AUTH_DB_PATH", "AUTH_JOIN_CODE", "AUTH_TLS_CERT_FILE"} {
		if strings.Contains(joined, forbidden) {
			t.Fatalf("sanitized environment still contains %s: %q", forbidden, joined)
		}
	}
	if !strings.Contains(joined, "PATH=/bin") || !strings.Contains(joined, "KEEP=value") {
		t.Fatalf("sanitized environment dropped unrelated variables: %q", joined)
	}
}

func TestLineWriterReportsTheReadyLine(t *testing.T) {
	var output strings.Builder
	var ready serverReady
	writer := &lineWriter{
		out: &output,
		onLine: func(line string) {
			payload, ok := strings.CutPrefix(line, "SERVER READY ")
			if !ok {
				return
			}
			_ = json.Unmarshal([]byte(payload), &ready)
		},
	}
	if _, err := writer.Write([]byte("noise\nSERVER READY {\"bind\":\"127.0.0.1\",\"port\":4567}\n")); err != nil {
		t.Fatalf("Write: %v", err)
	}
	if ready.Port != 4567 || ready.Bind != "127.0.0.1" {
		t.Fatalf("ready line = %+v", ready)
	}
	if !strings.Contains(output.String(), "SERVER READY") {
		t.Fatalf("output was not forwarded: %q", output.String())
	}
}

// TestOfflineProcessHelper is re-executed by the lifecycle test. It acts as
// either the auth/portal service or the authoritative Godot server.
func TestOfflineProcessHelper(t *testing.T) {
	role := os.Getenv("OFFLINE_HELPER_ROLE")
	if role == "" {
		return
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	switch role {
	case "auth":
		address := os.Getenv("OFFLINE_HELPER_ADDR")
		token := os.Getenv("OFFLINE_HELPER_GAME_TOKEN")
		listener, err := net.Listen("tcp4", address)
		if err != nil {
			t.Fatalf("helper listen: %v", err)
		}
		mux := http.NewServeMux()
		server := &http.Server{Handler: mux}
		mux.HandleFunc("/health", func(w http.ResponseWriter, _ *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"status":"ok"}`))
		})
		mux.HandleFunc("/api/v1/game-token", func(w http.ResponseWriter, _ *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			_, _ = fmt.Fprintf(w, `{"status":"issued","token":%q,"expires_at":%q}`,
				token, time.Now().Add(time.Minute).UTC().Format(time.RFC3339))
		})
		go func() { _ = server.Serve(listener) }()
		<-ctx.Done()
		_ = server.Close()
	case "server":
		listener, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatalf("helper listen: %v", err)
		}
		port := listener.Addr().(*net.TCPAddr).Port
		fmt.Printf("SERVER READY {\"bind\":\"127.0.0.1\",\"port\":%d}\n", port)
		<-ctx.Done()
		_ = listener.Close()
	default:
		t.Fatalf("unknown helper role %q", role)
	}
}

func TestRunStartsTheLoopbackStackAndHandsOffAGameToken(t *testing.T) {
	dataDir := t.TempDir()
	sessionFile := filepath.Join(dataDir, "session.json")
	if err := session.Save(sessionFile, session.Session{
		Version:   session.Version,
		AuthURL:   DefaultAuthURL(),
		Token:     "offline-session-token",
		ExpiresAt: time.Now().Add(time.Hour).Unix(),
		AccountID: 7,
		Email:     "offline@example.com",
	}); err != nil {
		t.Fatalf("save session: %v", err)
	}

	authAddress := freeLoopbackAddress(t)
	const gameToken = "offline-game-token"
	var launched launcher.Config
	var contentSeen deploy.Options
	contentClosed := false

	cfg := Config{
		DataDir:        dataDir,
		SessionFile:    sessionFile,
		AuthAddress:    authAddress,
		AuthBinary:     os.Args[0],
		ServerBinary:   os.Args[0],
		GodotBinary:    os.Args[0],
		GameDir:        t.TempDir(),
		ContentRepo:    "local-repository",
		Stdout:         os.Stderr,
		Stderr:         os.Stderr,
		Log:            os.Stderr,
		StartupTimeout: 20 * time.Second,
		contentStarter: func(_ context.Context, options deploy.Options, _ io.Writer) contentPoller {
			contentSeen = options
			return fakeContentPoller{closed: &contentClosed}
		},
		authCommand: func(context.Context) (*exec.Cmd, error) {
			command := exec.Command(os.Args[0], "-test.run=TestOfflineProcessHelper")
			command.Env = append(os.Environ(),
				"OFFLINE_HELPER_ROLE=auth",
				"OFFLINE_HELPER_ADDR="+authAddress,
				"OFFLINE_HELPER_GAME_TOKEN="+gameToken,
			)
			return command, nil
		},
		serverCommand: func(context.Context) (*exec.Cmd, error) {
			command := exec.Command(os.Args[0], "-test.run=TestOfflineProcessHelper")
			command.Env = append(os.Environ(), "OFFLINE_HELPER_ROLE=server")
			return command, nil
		},
		clientRunner: func(_ context.Context, config launcher.Config) error {
			launched = config
			return nil
		},
	}

	if err := Run(context.Background(), cfg); err != nil {
		t.Fatalf("Run: %v", err)
	}

	if launched.Mode != "offline" {
		t.Fatalf("client mode = %q, want offline", launched.Mode)
	}
	if launched.Handoff.GameToken != gameToken {
		t.Fatalf("handoff game token = %q, want the auth-service token", launched.Handoff.GameToken)
	}
	foundConnect := false
	for _, argument := range launched.UserArgs {
		if strings.HasPrefix(argument, "--connect=ws://127.0.0.1:") {
			foundConnect = true
		}
	}
	if !foundConnect {
		t.Fatalf("client user args have no loopback --connect URL: %v", launched.UserArgs)
	}
	if strings.Contains(strings.Join(launched.ExtraArgs, " "), "--connect=") {
		t.Fatalf("--connect was placed before the user-argument separator: %v", launched.ExtraArgs)
	}
	for _, entry := range launched.UserArgs {
		if strings.Contains(entry, gameToken) {
			t.Fatalf("game token leaked into client argv: %q", entry)
		}
	}
	if _, err := os.Stat(sessionFile); err != nil {
		t.Fatalf("session file disappeared after a successful run: %v", err)
	}

	// The offline stack owns the same shared worker and points it at the
	// isolated offline data directory, then stops it with the other children.
	if contentSeen.RepoURL != "local-repository" {
		t.Fatalf("content worker repository = %q, want local-repository", contentSeen.RepoURL)
	}
	if want := filepath.Join(dataDir, "content"); contentSeen.DataDir != want {
		t.Fatalf("content worker data dir = %q, want %q", contentSeen.DataDir, want)
	}
	if contentSeen.MainBranch != deploy.DefaultMainBranch {
		t.Fatalf("content worker main branch = %q, want %q", contentSeen.MainBranch, deploy.DefaultMainBranch)
	}
	if !contentClosed {
		t.Fatal("content worker was not stopped when the client exited")
	}
}

func TestRunReportsLoginRequiredBeforeStartingProcesses(t *testing.T) {
	cfg := Config{
		DataDir:      t.TempDir(),
		SessionFile:  filepath.Join(t.TempDir(), "missing.json"),
		AuthAddress:  freeLoopbackAddress(t),
		AuthBinary:   filepath.Join(t.TempDir(), "missing-auth"),
		ServerBinary: filepath.Join(t.TempDir(), "missing-server"),
		GodotBinary:  filepath.Join(t.TempDir(), "missing-godot"),
		authCommand: func(context.Context) (*exec.Cmd, error) {
			t.Fatal("auth process started without an offline session")
			return nil, nil
		},
		serverCommand: func(context.Context) (*exec.Cmd, error) {
			t.Fatal("game server started without an offline session")
			return nil, nil
		},
	}
	err := Run(context.Background(), cfg)
	var loginErr *LoginRequiredError
	if !errors.As(err, &loginErr) {
		t.Fatalf("Run error = %v, want LoginRequiredError", err)
	}
	if !strings.Contains(err.Error(), "player-launcher login") {
		t.Fatalf("error = %q, want a login hint", err)
	}
}

func TestRunRejectsAnExpiredSessionWithoutStartingProcesses(t *testing.T) {
	dataDir := t.TempDir()
	sessionFile := filepath.Join(dataDir, "session.json")
	if err := session.Save(sessionFile, session.Session{
		Version:   session.Version,
		AuthURL:   DefaultAuthURL(),
		Token:     "expired",
		ExpiresAt: time.Now().Add(-time.Minute).Unix(),
	}); err != nil {
		t.Fatalf("save session: %v", err)
	}
	cfg := Config{
		DataDir:      dataDir,
		SessionFile:  sessionFile,
		AuthBinary:   filepath.Join(t.TempDir(), "missing-auth"),
		ServerBinary: filepath.Join(t.TempDir(), "missing-server"),
		GodotBinary:  filepath.Join(t.TempDir(), "missing-godot"),
	}
	err := Run(context.Background(), cfg)
	var loginErr *LoginRequiredError
	if !errors.As(err, &loginErr) {
		t.Fatalf("Run error = %v, want LoginRequiredError", err)
	}
	if _, statErr := os.Stat(sessionFile); !os.IsNotExist(statErr) {
		t.Fatalf("expired session file still exists (err=%v)", statErr)
	}
}

func TestRunNeverReusesOrDeletesAnOnlineSession(t *testing.T) {
	dataDir := t.TempDir()
	sessionFile := filepath.Join(dataDir, "session.json")
	if err := session.Save(sessionFile, session.Session{
		Version:   session.Version,
		AuthURL:   "https://auth.example.com",
		Token:     "public-online-token",
		ExpiresAt: time.Now().Add(time.Hour).Unix(),
	}); err != nil {
		t.Fatalf("save session: %v", err)
	}
	cfg := Config{
		DataDir:      dataDir,
		SessionFile:  sessionFile,
		AuthBinary:   filepath.Join(t.TempDir(), "missing-auth"),
		ServerBinary: filepath.Join(t.TempDir(), "missing-server"),
		GodotBinary:  filepath.Join(t.TempDir(), "missing-godot"),
	}
	err := Run(context.Background(), cfg)
	var loginErr *LoginRequiredError
	if !errors.As(err, &loginErr) {
		t.Fatalf("Run error = %v, want LoginRequiredError", err)
	}
	if !strings.Contains(err.Error(), "online play") {
		t.Fatalf("error = %q, want an online-session separation message", err)
	}
	if _, statErr := os.Stat(sessionFile); statErr != nil {
		t.Fatalf("online session file was removed: %v", statErr)
	}
}

func freeLoopbackAddress(t *testing.T) string {
	t.Helper()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("reserve loopback port: %v", err)
	}
	address := listener.Addr().String()
	if err := listener.Close(); err != nil {
		t.Fatalf("release loopback port: %v", err)
	}
	return address
}
