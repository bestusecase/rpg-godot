package app

import (
	"context"
	"errors"
	"io"
	"net/http"
	"os"
	"os/exec"
	"runtime"
	"sync"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/compat"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/handoff"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/launcher"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/presenter"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/shell"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/update"
)

// windowConfig is everything the launcher window's ports need from the outside.
// It lives outside the fyne build tag so the wiring is tested without a display.
type windowConfig struct {
	SessionPath string
	// ReleaseURL is the development release-feed override; empty uses the
	// production feed. Whatever the feed, the portal and game addresses come
	// only from its verified signed manifest.
	ReleaseURL string
	// Client is an explicit installed-client path; the release check replaces it
	// with the verified install.
	Client string
	// Credentials is the operating-system credential store: the only place a
	// remembered password may be written.
	Credentials credential.Store
	Stdout      io.Writer
	Stderr      io.Writer
	// Executable is the launcher file the window runs from and updates. It is
	// captured at startup because after an update replaces the file the
	// operating system may report the running path with a "(deleted)" suffix.
	// Defaults to os.Executable.
	Executable string
	// TrustedKeys and HTTPClient are test seams; production leaves them nil and
	// uses the embedded trust store and the default client.
	TrustedKeys []release.TrustedKey
	HTTPClient  *http.Client
	// Now defaults to time.Now.
	Now func() time.Time
}

// windowRuntime holds the values the release check refreshes while the window
// is open.
type windowRuntime struct {
	cfg windowConfig

	mu sync.Mutex
	// authURL is the verified portal address; empty until a release check (or
	// the verified cache) supplies it.
	authURL     string
	client      string
	loginExpiry time.Time
	// swapPending is true when a Windows helper restarts the launcher itself
	// after this process exits.
	swapPending bool
}

func (w *windowRuntime) auth() (*auth.Client, error) {
	w.mu.Lock()
	url := w.authURL
	w.mu.Unlock()
	if url == "" {
		return nil, presenter.ErrNoEndpoints
	}
	return auth.New(url)
}

func (w *windowRuntime) now() time.Time {
	if w.cfg.Now != nil {
		return w.cfg.Now()
	}
	return time.Now()
}

// newWindowPorts wires the presenter's ports to the auth client, the private
// session file, the credential store, the signed updater, and the launcher.
func newWindowPorts(cfg windowConfig) presenter.Ports {
	return newWindowRuntime(cfg).ports()
}

func newWindowRuntime(cfg windowConfig) *windowRuntime {
	if cfg.Executable == "" {
		cfg.Executable, _ = os.Executable()
	}
	return &windowRuntime{cfg: cfg, client: cfg.Client}
}

func (w *windowRuntime) ports() presenter.Ports {
	cfg := w.cfg
	return presenter.Ports{
		LauncherVersion: Version,
		LoadSession:     w.loadSession,
		SaveSession:     w.saveSession,
		ClearSession:    func() error { return session.Remove(cfg.SessionPath) },
		ValidateSession: func(ctx context.Context, token string) error {
			client, err := w.auth()
			if err != nil {
				return err
			}
			_, err = client.Session(ctx, token)
			return err
		},
		Login: func(ctx context.Context, email, password string) (string, error) {
			client, err := w.auth()
			if err != nil {
				return "", err
			}
			result, err := client.Login(ctx, auth.LoginRequest{Email: email, Password: password})
			if err != nil {
				return "", err
			}
			// The presenter saves the session next; it needs the service's
			// real expiry, not a guess.
			w.mu.Lock()
			w.loginExpiry = result.ExpiresAt
			w.mu.Unlock()
			return result.Token, nil
		},
		Logout: func(ctx context.Context, token string) error {
			client, err := w.auth()
			if err != nil {
				return err
			}
			return client.Logout(ctx, token)
		},
		Register: func(ctx context.Context, email, password, joinCode string) (bool, error) {
			client, err := w.auth()
			if err != nil {
				return false, err
			}
			result, err := client.Register(ctx, auth.RegisterRequest{Email: email, Password: password, JoinCode: joinCode})
			return result.Delayed(), err
		},
		VerifyEmail: func(ctx context.Context, code string) error {
			client, err := w.auth()
			if err != nil {
				return err
			}
			_, err = client.Verify(ctx, code)
			return err
		},
		ResendVerification: func(ctx context.Context, email string) (bool, error) {
			client, err := w.auth()
			if err != nil {
				return false, err
			}
			result, err := client.Resend(ctx, email)
			return result.Delayed(), err
		},
		RequestPasswordReset: func(ctx context.Context, email string) error {
			client, err := w.auth()
			if err != nil {
				return err
			}
			_, err = client.RequestPasswordReset(ctx, email)
			return err
		},
		CompletePasswordReset: func(ctx context.Context, code, password string) error {
			client, err := w.auth()
			if err != nil {
				return err
			}
			_, err = client.CompletePasswordReset(ctx, code, password)
			return err
		},
		LoadCredential:       w.loadCredential,
		SaveCredential:       w.saveCredential,
		DeleteCredential:     func(ctx context.Context) error { return cfg.Credentials.Delete(ctx) },
		CheckUpdate:          w.checkUpdate,
		InstallUpdate:        w.installUpdate,
		ResolveCompatibility: w.resolveCompatibility,
		Restart:              w.restart,
		ClientPath: func() (string, bool) {
			w.mu.Lock()
			path := w.client
			w.mu.Unlock()
			if path == "" {
				return "", false
			}
			_, err := os.Stat(path)
			return path, err == nil
		},
		Launch: w.launch,
	}
}

func (w *windowRuntime) loadSession() (string, string, presenter.SessionState) {
	saved, err := session.Load(w.cfg.SessionPath)
	if errors.Is(err, session.ErrNoSession) {
		return "", "", presenter.SessionNone
	}
	if err != nil {
		// A malformed file can never become valid; the presenter clears it.
		return "", "", presenter.SessionExpired
	}
	if saved.Expired(w.now()) {
		return saved.Email, "", presenter.SessionExpired
	}
	return saved.Email, saved.Token, presenter.SessionSaved
}

func (w *windowRuntime) saveSession(email, token string) error {
	w.mu.Lock()
	authURL, expiry := w.authURL, w.loginExpiry
	w.mu.Unlock()
	if expiry.IsZero() {
		expiry = w.now().Add(24 * time.Hour)
	}
	return session.Save(w.cfg.SessionPath, session.Session{
		Version:   session.Version,
		AuthURL:   authURL,
		Token:     token,
		ExpiresAt: expiry.Unix(),
		Email:     email,
	})
}

func (w *windowRuntime) loadCredential(ctx context.Context) (string, string, error) {
	stored, err := w.cfg.Credentials.Load(ctx)
	if errors.Is(err, credential.ErrNotFound) || errors.Is(err, credential.ErrUnavailable) {
		return "", "", presenter.ErrNoCredential
	}
	if err != nil {
		return "", "", err
	}
	return stored.Email, stored.Password, nil
}

func (w *windowRuntime) saveCredential(ctx context.Context, email, password string) error {
	w.mu.Lock()
	authURL := w.authURL
	w.mu.Unlock()
	return w.cfg.Credentials.Save(ctx, credential.Credential{Email: email, AuthURL: authURL, Password: password})
}

func (w *windowRuntime) updateConfig() update.Config {
	return update.Config{
		ReleaseBaseURL:    w.cfg.ReleaseURL,
		Executable:        w.cfg.Executable,
		CurrentVersion:    Version,
		Protocol:          SupportedProtocol,
		ContentSchema:     SupportedContentSchema,
		WithClient:        true,
		RememberEndpoints: true,
		TrustedKeys:       w.cfg.TrustedKeys,
		Client:            w.cfg.HTTPClient,
	}
}

// record keeps what a release result teaches the window and maps it for the
// presenter. The endpoints are validated as absolute https and wss before the
// window will use them.
func (w *windowRuntime) record(result update.Result) (presenter.UpdateResult, error) {
	if err := release.ValidateEndpoints(result.Endpoints); err != nil {
		return presenter.UpdateResult{}, err
	}
	w.adopt(result.Endpoints, result.ClientPath, result.Pending)
	return presenter.UpdateResult{
		ClientCurrent:    result.ClientCurrent,
		ClientInstalled:  result.ClientInstalled,
		ClientVersion:    result.Version,
		LauncherNewer:    result.LauncherNewer,
		LauncherStaged:   result.LauncherStaged,
		LauncherRequired: result.LauncherRequired,
		LauncherVersion:  result.Version,
		Installed:        result.Installed,
		Endpoints:        presenter.Endpoints{Portal: result.Endpoints.Portal, Game: result.Endpoints.Game},
	}, nil
}

func (w *windowRuntime) adopt(endpoints release.Endpoints, clientPath string, pending bool) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.authURL = endpoints.Portal
	if clientPath != "" {
		w.client = clientPath
	}
	if pending {
		w.swapPending = true
	}
}

// checkUpdate runs the signed release check. When it fails, the last verified
// manifest in the install root supplies the endpoints and the recorded client,
// so Play can go on with a warning; with no verified cache nothing is returned
// and Play stays disabled.
func (w *windowRuntime) checkUpdate(ctx context.Context) (presenter.UpdateResult, error) {
	config := w.updateConfig()
	result, err := update.Check(ctx, config)
	if err == nil {
		mapped, mapErr := w.record(result)
		if mapErr == nil {
			return mapped, nil
		}
		err = mapErr
	}
	cached, cacheErr := update.LoadCached(config)
	if cacheErr != nil {
		return presenter.UpdateResult{}, err
	}
	clientPath := ""
	if cached.ClientVerified {
		clientPath = cached.ClientPath
	}
	w.adopt(cached.Endpoints, clientPath, false)
	return presenter.UpdateResult{
		ClientInstalled: cached.ClientVerified,
		ClientVersion:   cached.Version,
		Endpoints:       presenter.Endpoints{Portal: cached.Endpoints.Portal, Game: cached.Endpoints.Game},
		EndpointsCached: true,
	}, err
}

// installUpdate stages the signed release: it installs a missing or stale
// client and puts a newer launcher on disk. It never restarts the launcher.
func (w *windowRuntime) installUpdate(ctx context.Context, report func(float64, string)) (presenter.UpdateResult, error) {
	report(0.0, "Downloading")
	result, err := update.Update(ctx, w.updateConfig())
	if err != nil {
		return presenter.UpdateResult{}, err
	}
	report(1.0, "Ready")
	return w.record(result)
}

// resolveCompatibility installs the signed release for the contract a rejecting
// server requires, which may be a protocol bump this launcher predates.
func (w *windowRuntime) resolveCompatibility(ctx context.Context, rejection presenter.CompatibilityRejection, report func(float64, string)) (presenter.UpdateResult, error) {
	config := w.updateConfig()
	config.RequiredProtocol = rejection.RequiredProtocol
	config.RequiredContentSchema = rejection.RequiredContentSchema
	report(0.0, "Downloading")
	result, err := update.Update(ctx, config)
	if err != nil {
		if errors.Is(err, update.ErrIncompatible) || errors.Is(err, update.ErrNotNewer) {
			// The feed is valid but has no release for this server.
			return presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true}, nil
		}
		return presenter.UpdateResult{}, err
	}
	report(1.0, "Ready")
	return w.record(result)
}

// restart starts the replacement launcher. On Windows a staged swap is finished
// by a helper that restarts the launcher once this process exits, so nothing is
// started here; otherwise the replaced file is started directly.
func (w *windowRuntime) restart(context.Context) error {
	w.mu.Lock()
	pending := w.swapPending
	w.mu.Unlock()
	if pending && runtime.GOOS == "windows" {
		return nil
	}
	command := exec.Command(w.cfg.Executable, os.Args[1:]...)
	command.Stdout, command.Stderr = w.cfg.Stdout, w.cfg.Stderr
	return command.Start()
}

func (w *windowRuntime) launch(ctx context.Context, sessionToken, endpoint, client string, onStarted func()) error {
	clientAuth, err := w.auth()
	if err != nil {
		return err
	}
	gameToken, err := clientAuth.GameToken(ctx, sessionToken)
	if err != nil {
		return err
	}
	// The client prints one structured rejection line when the server refuses
	// its version; only that whitelisted metadata is read.
	monitor := compat.NewMonitor(w.cfg.Stdout, w.cfg.Stderr)
	err = runClient(ctx, launcher.Config{
		Executable: client,
		Mode:       string(shell.ModeOnline),
		UserArgs:   []string{"--connect=" + endpoint},
		Stdout:     monitor.Stdout(),
		Stderr:     monitor.Stderr(),
		Log:        w.cfg.Stderr,
		OnStarted:  onStarted,
		Handoff: handoff.Options{
			GameToken:          gameToken.Token,
			GameTokenExpiresAt: gameToken.ExpiresAt,
		},
	})
	monitor.Flush()
	if mismatch, ok := monitor.Rejection(); ok && mismatch.UpdateRequired {
		return &presenter.CompatibilityRejection{
			RequiredProtocol:      mismatch.RequiredProtocol,
			RequiredContentSchema: mismatch.RequiredContentSchema,
		}
	}
	return err
}
