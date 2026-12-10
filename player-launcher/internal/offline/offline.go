// Package offline runs the local single-player stack.
//
// Offline play is deliberately the same architecture as online play: an
// auth/portal service owns the account, character, town, and archive database,
// and the authoritative Godot server validates a single-use game token before
// attaching a character. The only differences are that every listener binds to
// IPv4 loopback, the ports are chosen locally, and the database lives under a
// separate offline directory that online play never reads or writes.
package offline

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/handoff"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/launcher"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
	"github.com/bestusecase/rpg-godot/services/data-deploy/deploy"
)

const (
	// DefaultAuthAddress is the documented local-only auth endpoint used by the
	// offline account commands. The game server itself always uses an
	// ephemeral loopback port.
	DefaultAuthAddress = "127.0.0.1:8091"

	// EnvDataDir overrides the isolated offline data directory.
	EnvDataDir = "RPG_GODOT_OFFLINE_DATA_DIR"
	// EnvAuthBinary overrides the auth/portal executable.
	EnvAuthBinary = "RPG_GODOT_AUTH_BINARY"
	// EnvServerBinary overrides the authoritative Godot server executable. It
	// defaults to the same Godot binary as the client, started with --server.
	EnvServerBinary = "RPG_GODOT_SERVER_BINARY"
	// EnvAuthAddress overrides the loopback auth listen address.
	EnvAuthAddress = "RPG_GODOT_OFFLINE_AUTH_ADDR"
	// EnvContentRepo overrides the Git repository the offline content worker
	// polls. An empty value falls back to the game checkout's origin remote.
	EnvContentRepo = "RPG_GODOT_CONTENT_REPO"
	// EnvContentState overrides the state.json the local server follows.
	EnvContentState = "RPG_GODOT_CONTENT_STATE"
	// EnvContentPoll overrides the offline poll interval.
	EnvContentPoll = "RPG_GODOT_CONTENT_POLL"

	defaultStartupTimeout = 60 * time.Second
	defaultContentPollMS  = 1000
	shutdownGrace         = 5 * time.Second
	healthPollInterval    = 50 * time.Millisecond
)

// LoginRequiredError means offline play needs a verified account session in the
// isolated offline session file. It never carries a token or password.
type LoginRequiredError struct {
	Reason string
}

func (e *LoginRequiredError) Error() string {
	return "login required: " + e.Reason
}

// Config describes one local stack and its client launch.
type Config struct {
	// DataDir is the isolated offline directory. It defaults to
	// <user config>/rpg-godot/offline.
	DataDir string
	// DatabasePath defaults to <DataDir>/auth.db.
	DatabasePath string
	// SessionFile defaults to <DataDir>/session.json.
	SessionFile string
	// AuthAddress defaults to 127.0.0.1:8091. It must stay on loopback.
	AuthAddress string
	// AuthBinary is the auth/portal executable.
	AuthBinary string
	// ServerBinary is the authoritative Godot server executable. It defaults
	// to GodotBinary.
	ServerBinary string
	// GodotBinary starts the playable client.
	GodotBinary string
	// GameDir is passed to both Godot processes as --path.
	GameDir string

	// ContentRepo is the Git repository the offline content worker polls. It
	// defaults to the game checkout's origin remote, so offline mode follows
	// the same validated main stream as online play. An empty value after that
	// lookup disables polling; gameplay continues on checked-in content and
	// any previously activated pack.
	ContentRepo string
	// ContentMainBranch is the only branch that may activate. It defaults to
	// main, matching the online worker.
	ContentMainBranch string
	// ContentStagePrefixes are feature branches the worker stages but never
	// activates. It defaults to feat/.
	ContentStagePrefixes []string
	// ContentStatePath is the worker state.json the local server follows. It
	// defaults to <DataDir>/content/state.json, keeping offline packs separate
	// from every online deployment.
	ContentStatePath string
	// ContentPollInterval is the offline polling cadence. It defaults to 30s.
	ContentPollInterval time.Duration
	// ContentValidateTimeout bounds each Godot validation step. It defaults to
	// the data-deploy worker's two minutes.
	ContentValidateTimeout time.Duration
	// ContentPollMS is how often the local server rereads state.json. It
	// defaults to 1000 ms.
	ContentPollMS int

	// ServerExtraArgs are engine arguments placed before the -- separator.
	ServerExtraArgs []string
	// ClientExtraArgs are engine arguments placed before the -- separator.
	ClientExtraArgs []string
	// ClientUserArgs are Godot user arguments placed after --, alongside the
	// launcher handoff and the generated --connect URL.
	ClientUserArgs []string

	Stdout io.Writer
	Stderr io.Writer
	Log    io.Writer
	Env    []string

	// StartupTimeout bounds auth readiness and server readiness.
	StartupTimeout time.Duration

	// Test seams. Production callers leave these nil.
	authArgs         []string
	clientRunner     func(context.Context, launcher.Config) error
	serverCommand    func(context.Context) (*exec.Cmd, error)
	authCommand      func(context.Context) (*exec.Cmd, error)
	contentValidator deploy.Validator
	contentStarter   func(context.Context, deploy.Options, io.Writer) contentPoller
}

// DefaultDataDir resolves the per-user isolated offline data directory.
func DefaultDataDir() (string, error) {
	if override := strings.TrimSpace(os.Getenv(EnvDataDir)); override != "" {
		return override, nil
	}
	dir, err := os.UserConfigDir()
	if err != nil {
		return "", fmt.Errorf("locate user config directory: %w", err)
	}
	return filepath.Join(dir, "rpg-godot", "offline"), nil
}

// DefaultAuthURL is the canonical loopback URL for the offline auth service.
func DefaultAuthURL() string {
	return "http://" + DefaultAuthAddress
}

// DefaultDatabasePath is the isolated offline SQLite file.
func DefaultDatabasePath() (string, error) {
	dir, err := DefaultDataDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "auth.db"), nil
}

// DefaultSessionFile is the isolated offline launcher session.
func DefaultSessionFile() (string, error) {
	dir, err := DefaultDataDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "session.json"), nil
}

// DefaultAuthBinary finds the auth/portal executable. Deployment places it
// next to the launcher; development may point RPG_GODOT_AUTH_BINARY at a build.
func DefaultAuthBinary() (string, error) {
	if override := strings.TrimSpace(os.Getenv(EnvAuthBinary)); override != "" {
		return override, nil
	}
	exe, err := os.Executable()
	if err != nil {
		return "", fmt.Errorf("locate launcher executable: %w", err)
	}
	dir := filepath.Dir(exe)
	names := []string{"auth-portal"}
	if runtime.GOOS == "windows" {
		names = []string{"auth-portal.exe"}
	}
	for _, name := range names {
		candidate := filepath.Join(dir, name)
		if info, err := os.Stat(candidate); err == nil && info.Mode().IsRegular() {
			return candidate, nil
		}
	}
	return "", fmt.Errorf(
		"auth/portal executable not found next to the launcher; set %s or rebuild the offline stack",
		EnvAuthBinary,
	)
}

// Normalize fills defaults and validates the loopback-only contract.
func (c *Config) Normalize() error {
	if strings.TrimSpace(c.DataDir) == "" {
		dir, err := DefaultDataDir()
		if err != nil {
			return err
		}
		c.DataDir = dir
	}
	if strings.TrimSpace(c.DatabasePath) == "" {
		c.DatabasePath = filepath.Join(c.DataDir, "auth.db")
	}
	if strings.TrimSpace(c.SessionFile) == "" {
		c.SessionFile = filepath.Join(c.DataDir, "session.json")
	}
	if strings.TrimSpace(c.AuthAddress) == "" {
		c.AuthAddress = strings.TrimSpace(os.Getenv(EnvAuthAddress))
	}
	if c.AuthAddress == "" {
		c.AuthAddress = DefaultAuthAddress
	}
	if err := validateLoopbackAddress(c.AuthAddress); err != nil {
		return err
	}
	if strings.TrimSpace(c.ServerBinary) == "" {
		c.ServerBinary = c.GodotBinary
	}
	if strings.TrimSpace(c.ContentRepo) == "" {
		c.ContentRepo = strings.TrimSpace(os.Getenv(EnvContentRepo))
	}
	if strings.TrimSpace(c.ContentMainBranch) == "" {
		c.ContentMainBranch = deploy.DefaultMainBranch
	}
	if len(c.ContentStagePrefixes) == 0 {
		c.ContentStagePrefixes = []string{deploy.DefaultFeaturePrefixes}
	}
	if strings.TrimSpace(c.ContentStatePath) == "" {
		if override := strings.TrimSpace(os.Getenv(EnvContentState)); override != "" {
			c.ContentStatePath = override
		} else {
			c.ContentStatePath = filepath.Join(c.DataDir, "content", "state.json")
		}
	}
	if c.ContentPollInterval <= 0 {
		raw := strings.TrimSpace(os.Getenv(EnvContentPoll))
		if raw == "" {
			c.ContentPollInterval = deploy.DefaultPollInterval
		} else {
			parsed, err := time.ParseDuration(raw)
			if err != nil || parsed <= 0 {
				return fmt.Errorf("invalid %s %q: want a positive duration", EnvContentPoll, raw)
			}
			c.ContentPollInterval = parsed
		}
	}
	if c.ContentValidateTimeout <= 0 {
		c.ContentValidateTimeout = deploy.DefaultValidateTimeout
	}
	if c.ContentPollMS <= 0 {
		c.ContentPollMS = defaultContentPollMS
	}
	if c.StartupTimeout <= 0 {
		c.StartupTimeout = defaultStartupTimeout
	}
	if c.Stdout == nil {
		c.Stdout = io.Discard
	}
	if c.Stderr == nil {
		c.Stderr = io.Discard
	}
	if c.Log == nil {
		c.Log = io.Discard
	}
	if c.Env == nil {
		c.Env = os.Environ()
	}
	return nil
}

func validateLoopbackAddress(address string) error {
	host, port, err := net.SplitHostPort(strings.TrimSpace(address))
	if err != nil {
		return fmt.Errorf("invalid offline auth address %q: %w", address, err)
	}
	if strings.TrimSpace(port) == "" {
		return fmt.Errorf("invalid offline auth address %q: missing port", address)
	}
	if !isLoopbackHost(host) {
		return fmt.Errorf("offline auth address %q must be loopback-only", address)
	}
	return nil
}

func isLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

func isLoopbackAuthURL(raw string) bool {
	parsed, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || parsed.Host == "" {
		return false
	}
	return isLoopbackHost(parsed.Hostname())
}

// AuthService is a running or reused local auth/portal service.
type AuthService struct {
	url   string
	proc  *process
	owned bool
}

// URL is the loopback base URL for the local auth/portal service.
func (a *AuthService) URL() string {
	if a == nil {
		return ""
	}
	return a.url
}

// Close stops a service this launcher started. An already-running service the
// launcher merely attached to is left untouched.
func (a *AuthService) Close() error {
	if a == nil || !a.owned || a.proc == nil {
		return nil
	}
	return a.proc.stop()
}

// EnsureAuth starts the offline auth/portal service unless a healthy loopback
// service is already listening on the configured address. The offline database
// path is always explicit, so an ambient online AUTH_DB_PATH can never leak in.
func EnsureAuth(ctx context.Context, cfg Config) (*AuthService, error) {
	if err := cfg.Normalize(); err != nil {
		return nil, err
	}
	baseURL := "http://" + cfg.AuthAddress
	if healthy(ctx, baseURL) {
		return &AuthService{url: baseURL}, nil
	}

	if strings.TrimSpace(cfg.AuthBinary) == "" {
		binary, err := DefaultAuthBinary()
		if err != nil {
			return nil, err
		}
		cfg.AuthBinary = binary
	}

	if err := os.MkdirAll(cfg.DataDir, 0o700); err != nil {
		return nil, fmt.Errorf("create offline data directory: %w", err)
	}

	var command *exec.Cmd
	var err error
	if cfg.authCommand != nil {
		command, err = cfg.authCommand(ctx)
	} else {
		args := cfg.authArgs
		if args == nil {
			args = authArgs(cfg)
		}
		command = exec.Command(cfg.AuthBinary, args...)
	}
	if err != nil {
		return nil, err
	}
	if command.Env == nil {
		command.Env = sanitizedAuthEnvironment(cfg.Env)
	}
	command.Stdout = cfg.Stdout
	command.Stderr = cfg.Stderr

	proc, err := startProcess(command)
	if err != nil {
		return nil, fmt.Errorf("start offline auth service: %w", err)
	}
	if err := waitHealthy(ctx, baseURL, proc, cfg.StartupTimeout); err != nil {
		_ = proc.stop()
		return nil, fmt.Errorf("offline auth service did not become ready: %w", err)
	}
	return &AuthService{url: baseURL, proc: proc, owned: true}, nil
}

func authArgs(cfg Config) []string {
	return []string{
		"-mode", "offline",
		"-db", cfg.DatabasePath,
		"-addr", cfg.AuthAddress,
	}
}

func serverArgs(cfg Config, authURL string) []string {
	args := make([]string, 0, 10+len(cfg.ServerExtraArgs))
	args = append(args, "--headless")
	if strings.TrimSpace(cfg.GameDir) != "" {
		args = append(args, "--path", cfg.GameDir)
	}
	args = append(args, cfg.ServerExtraArgs...)
	args = append(args,
		"--",
		"--server",
		"--bind=127.0.0.1",
		"--port=0",
		"--auth-url="+authURL,
		"--server-id=offline",
	)
	if statePath := strings.TrimSpace(cfg.ContentStatePath); statePath != "" {
		// The server follows the same worker state document the online server
		// follows, but this path lives under the isolated offline data dir.
		args = append(args,
			"--content-state="+statePath,
			fmt.Sprintf("--content-poll-ms=%d", cfg.ContentPollMS),
		)
	}
	return args
}

// sanitizedAuthEnvironment removes online-only auth settings so an operator's
// shell can never point the local stack at the shared database or make offline
// registration demand the online join code.
func sanitizedAuthEnvironment(env []string) []string {
	forbidden := map[string]bool{
		"AUTH_MODE":             true,
		"AUTH_ADDR":             true,
		"AUTH_DB_PATH":          true,
		"AUTH_DATA_DIR":         true,
		"AUTH_JOIN_CODE":        true,
		"AUTH_TLS_CERT_FILE":    true,
		"AUTH_TLS_KEY_FILE":     true,
		"AUTH_SHUTDOWN_TIMEOUT": true,
	}
	out := make([]string, 0, len(env))
	for _, entry := range env {
		name, _, found := strings.Cut(entry, "=")
		if found && forbidden[strings.ToUpper(name)] {
			continue
		}
		out = append(out, entry)
	}
	return out
}

// GameServer is the authoritative local Godot server.
type GameServer struct {
	url   string
	port  int
	proc  *process
	owned bool
}

// URL is the ws:// loopback endpoint for the local authoritative server.
func (s *GameServer) URL() string {
	if s == nil {
		return ""
	}
	return s.url
}

// Port is the OS-assigned loopback port.
func (s *GameServer) Port() int {
	if s == nil {
		return 0
	}
	return s.port
}

// Close stops a server this launcher started.
func (s *GameServer) Close() error {
	if s == nil || !s.owned || s.proc == nil {
		return nil
	}
	return s.proc.stop()
}

// StartServer starts the real authoritative Godot server on an ephemeral
// IPv4-loopback port and waits for its SERVER READY line.
func StartServer(ctx context.Context, cfg Config, authURL string) (*GameServer, error) {
	if err := cfg.Normalize(); err != nil {
		return nil, err
	}
	if strings.TrimSpace(cfg.ServerBinary) == "" {
		return nil, errors.New("godot server executable is required")
	}
	if !strings.HasPrefix(authURL, "http://127.0.0.1:") && !strings.HasPrefix(authURL, "http://localhost:") {
		return nil, fmt.Errorf("offline server auth URL %q is not loopback", authURL)
	}

	ready := make(chan serverReady, 1)
	var command *exec.Cmd
	var err error
	if cfg.serverCommand != nil {
		command, err = cfg.serverCommand(ctx)
	} else {
		command = exec.Command(cfg.ServerBinary, serverArgs(cfg, authURL)...)
	}
	if err != nil {
		return nil, err
	}
	if command.Env == nil {
		command.Env = cfg.Env
	}
	command.Stderr = cfg.Stderr
	command.Stdout = &lineWriter{
		out: cfg.Stdout,
		onLine: func(line string) {
			payload, ok := strings.CutPrefix(line, "SERVER READY ")
			if !ok {
				return
			}
			var info serverReady
			if err := json.Unmarshal([]byte(payload), &info); err != nil {
				return
			}
			select {
			case ready <- info:
			default:
			}
		},
	}

	proc, err := startProcess(command)
	if err != nil {
		return nil, fmt.Errorf("start offline game server: %w", err)
	}

	timer := time.NewTimer(cfg.StartupTimeout)
	defer timer.Stop()
	select {
	case info := <-ready:
		if info.Port <= 0 || info.Port > 65535 {
			_ = proc.stop()
			return nil, fmt.Errorf("offline game server reported invalid port %d", info.Port)
		}
		if info.Bind != "" && !isLoopbackHost(info.Bind) {
			_ = proc.stop()
			return nil, fmt.Errorf("offline game server bound non-loopback address %q", info.Bind)
		}
		return &GameServer{
			url:   fmt.Sprintf("ws://127.0.0.1:%d", info.Port),
			port:  info.Port,
			proc:  proc,
			owned: true,
		}, nil
	case <-proc.done:
		return nil, fmt.Errorf("offline game server exited before ready: %w", proc.err())
	case <-timer.C:
		_ = proc.stop()
		return nil, fmt.Errorf("offline game server did not become ready within %s", cfg.StartupTimeout)
	case <-ctx.Done():
		_ = proc.stop()
		return nil, ctx.Err()
	}
}

type serverReady struct {
	Bind string `json:"bind"`
	Port int    `json:"port"`
}

// Run starts the isolated loopback stack, attaches the saved offline account
// session, and launches the playable client. Everything this function started
// is stopped when the client exits or the context is cancelled.
func Run(ctx context.Context, cfg Config) error {
	if err := cfg.Normalize(); err != nil {
		return err
	}
	if strings.TrimSpace(cfg.GodotBinary) == "" {
		return errors.New("godot executable is required")
	}

	saved, err := session.Load(cfg.SessionFile)
	if errors.Is(err, session.ErrNoSession) {
		return loginRequired(cfg, "no offline account session is saved")
	}
	if errors.Is(err, session.ErrInvalidSessionFile) {
		_ = session.Remove(cfg.SessionFile)
		return loginRequired(cfg, "the saved offline session file was invalid and has been cleared")
	}
	if err != nil {
		return fmt.Errorf("saved offline session is unreadable: %w", err)
	}
	if !isLoopbackAuthURL(saved.AuthURL) {
		// Never send a public online session token to the local service or
		// delete the player's online session because offline mode was chosen.
		return loginRequired(cfg, "the saved session belongs to online play and cannot be used offline")
	}
	if saved.Expired(time.Now()) {
		_ = session.Remove(cfg.SessionFile)
		return loginRequired(cfg, "the saved offline session expired and has been cleared")
	}

	// Offline content updates are best-effort and never gate local play. The
	// worker mirrors the same Git stream the online deploy worker uses, but
	// writes only the isolated offline data directory.
	cfg = cfg.withDiscoveredContentRepo()
	content := cfg.startContent(ctx)
	if content != nil {
		defer content.Close()
	}

	authService, err := EnsureAuth(ctx, cfg)
	if err != nil {
		return err
	}
	defer authService.Close()

	server, err := StartServer(ctx, cfg, authService.URL())
	if err != nil {
		return err
	}
	defer server.Close()

	// The token is issued only after the server is ready. Its 60-second
	// lifetime must outlive the client handshake, not Godot's cold start.
	client, err := auth.New(authService.URL())
	if err != nil {
		return fmt.Errorf("offline auth URL is invalid: %w", err)
	}
	gameToken, err := client.GameToken(ctx, saved.Token)
	if err != nil {
		var apiErr *auth.APIError
		if errors.As(err, &apiErr) && apiErr.StatusCode == http.StatusUnauthorized {
			_ = session.Remove(cfg.SessionFile)
			return loginRequired(cfg, "the saved offline session is no longer valid")
		}
		return fmt.Errorf("obtain offline game token: %w", err)
	}

	userArgs := make([]string, 0, 1+len(cfg.ClientUserArgs))
	userArgs = append(userArgs, cfg.ClientUserArgs...)
	userArgs = append(userArgs, "--connect="+server.URL())
	launch := launcher.Config{
		Executable: cfg.GodotBinary,
		GameDir:    cfg.GameDir,
		Mode:       "offline",
		ExtraArgs:  cfg.ClientExtraArgs,
		UserArgs:   userArgs,
		Stdout:     cfg.Stdout,
		Stderr:     cfg.Stderr,
		Log:        cfg.Log,
		Env:        cfg.Env,
		Handoff: handoff.Options{
			GameToken:          gameToken.Token,
			GameTokenExpiresAt: gameToken.ExpiresAt,
		},
	}
	if cfg.clientRunner != nil {
		return cfg.clientRunner(ctx, launch)
	}
	return launcher.Run(ctx, launch)
}

func loginRequired(cfg Config, reason string) error {
	return &LoginRequiredError{
		Reason: reason + `; run "player-launcher login --email <address>" to create the offline session`,
	}
}

// healthy reports whether a loopback auth health endpoint answers 200.
func healthy(ctx context.Context, baseURL string) bool {
	requestCtx, cancel := context.WithTimeout(ctx, 300*time.Millisecond)
	defer cancel()
	request, err := http.NewRequestWithContext(requestCtx, http.MethodGet, baseURL+"/health", nil)
	if err != nil {
		return false
	}
	response, err := (&http.Client{Timeout: 300 * time.Millisecond}).Do(request)
	if err != nil {
		return false
	}
	defer response.Body.Close()
	return response.StatusCode == http.StatusOK
}

func waitHealthy(ctx context.Context, baseURL string, proc *process, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for {
		if healthy(ctx, baseURL) {
			return nil
		}
		select {
		case <-proc.done:
			return fmt.Errorf("process exited: %w", proc.err())
		case <-ctx.Done():
			return ctx.Err()
		default:
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("health check timed out after %s", timeout)
		}
		select {
		case <-proc.done:
			return fmt.Errorf("process exited: %w", proc.err())
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(healthPollInterval):
		}
	}
}

type process struct {
	cmd      *exec.Cmd
	done     chan struct{}
	waitErr  error
	stopOnce sync.Once
	stopErr  error
}

func startProcess(cmd *exec.Cmd) (*process, error) {
	if cmd == nil {
		return nil, errors.New("process command is required")
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	p := &process{cmd: cmd, done: make(chan struct{})}
	go func() {
		p.waitErr = cmd.Wait()
		close(p.done)
	}()
	return p, nil
}

func (p *process) err() error {
	select {
	case <-p.done:
		if p.waitErr == nil {
			return errors.New("exit status 0")
		}
		return p.waitErr
	default:
		return errors.New("process still running")
	}
}

func (p *process) stop() error {
	p.stopOnce.Do(func() {
		if p.cmd.Process == nil {
			return
		}
		signaled := p.cmd.Process.Signal(os.Interrupt) == nil
		if !signaled {
			_ = p.cmd.Process.Kill()
		}
		select {
		case <-p.done:
		case <-time.After(shutdownGrace):
			_ = p.cmd.Process.Kill()
			<-p.done
		}
		if p.waitErr != nil {
			p.stopErr = p.waitErr
		}
	})
	return p.stopErr
}

// lineWriter forwards output unchanged and also reports complete lines.
type lineWriter struct {
	mu     sync.Mutex
	buf    []byte
	out    io.Writer
	onLine func(string)
}

func (w *lineWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.out != nil {
		_, _ = w.out.Write(p)
	}
	w.buf = append(w.buf, p...)
	for {
		index := bytes.IndexByte(w.buf, '\n')
		if index < 0 {
			break
		}
		line := string(w.buf[:index])
		w.buf = w.buf[index+1:]
		if w.onLine != nil {
			w.onLine(strings.TrimSuffix(line, "\r"))
		}
	}
	return len(p), nil
}
