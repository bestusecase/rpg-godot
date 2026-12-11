package app

import (
	"context"
	"errors"
	"io"
	"os"
	"sync"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/handoff"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/launcher"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/presenter"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/shell"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/update"
)

// windowConfig is everything the launcher window's ports need from the outside.
// It lives outside the fyne build tag so the wiring is tested without a display.
type windowConfig struct {
	SessionPath string
	AuthURL     string
	GameURL     string
	ReleaseURL  string
	Client      string
	// Credentials is the operating-system credential store: the only place a
	// remembered password may be written.
	Credentials credential.Store
	Stdout      io.Writer
	Stderr      io.Writer
	// OnGameEndpoint is told about the signed game address after a release check.
	OnGameEndpoint func(string)
	// Now defaults to time.Now.
	Now func() time.Time
}

// windowRuntime holds the values the release check refreshes while the window
// is open.
type windowRuntime struct {
	cfg windowConfig

	mu          sync.Mutex
	authURL     string
	gameURL     string
	client      string
	loginExpiry time.Time
}

func (w *windowRuntime) auth() (*auth.Client, error) {
	w.mu.Lock()
	url := w.authURL
	w.mu.Unlock()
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
	w := &windowRuntime{cfg: cfg, authURL: cfg.AuthURL, gameURL: cfg.GameURL, client: cfg.Client}
	return presenter.Ports{
		LauncherVersion: Version,
		GameEndpoint:    cfg.GameURL,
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
		LoadCredential:   w.loadCredential,
		SaveCredential:   w.saveCredential,
		DeleteCredential: func(ctx context.Context) error { return cfg.Credentials.Delete(ctx) },
		CheckUpdate:      w.checkUpdate,
		InstallUpdate:    w.installUpdate,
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

func (w *windowRuntime) checkUpdate(ctx context.Context) (presenter.UpdateResult, error) {
	result, err := update.Check(ctx, update.Config{
		ReleaseBaseURL: w.cfg.ReleaseURL,
		CurrentVersion: Version,
		WithClient:     true,
	})
	w.mu.Lock()
	if result.ClientPath != "" {
		w.client = result.ClientPath
	}
	if result.Endpoints.Portal != "" {
		w.authURL = result.Endpoints.Portal
	}
	if result.Endpoints.Game != "" {
		w.gameURL = result.Endpoints.Game
	}
	game := result.Endpoints.Game
	w.mu.Unlock()
	if game != "" && w.cfg.OnGameEndpoint != nil {
		w.cfg.OnGameEndpoint(game)
	}
	return presenter.UpdateResult{
		ClientCurrent:   result.ClientCurrent,
		ClientInstalled: result.ClientInstalled,
		ClientVersion:   result.Version,
	}, err
}

func (w *windowRuntime) installUpdate(ctx context.Context, report func(float64, string)) error {
	report(0.0, "Downloading")
	result, err := update.Update(ctx, update.Config{
		ReleaseBaseURL: w.cfg.ReleaseURL,
		CurrentVersion: Version,
		WithClient:     true,
	})
	if err != nil {
		return err
	}
	if result.ClientPath != "" {
		w.mu.Lock()
		w.client = result.ClientPath
		w.mu.Unlock()
	}
	report(1.0, "Ready")
	return nil
}

func (w *windowRuntime) launch(ctx context.Context, sessionToken, endpoint, client string, _ func()) error {
	clientAuth, err := w.auth()
	if err != nil {
		return err
	}
	gameToken, err := clientAuth.GameToken(ctx, sessionToken)
	if err != nil {
		return err
	}
	return launcher.Run(ctx, launcher.Config{
		Executable: client,
		Mode:       string(shell.ModeOnline),
		UserArgs:   []string{"--connect=" + endpoint},
		Stdout:     w.cfg.Stdout,
		Stderr:     w.cfg.Stderr,
		Log:        w.cfg.Stderr,
		Handoff: handoff.Options{
			GameToken:          gameToken.Token,
			GameTokenExpiresAt: gameToken.ExpiresAt,
		},
	})
}
