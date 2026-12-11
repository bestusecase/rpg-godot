// Package presenter owns launcher screen state, update orchestration, account
// actions, and Play gating independently of any GUI toolkit.
//
// The Fyne window is a thin view: it renders Snapshot values and dispatches
// actions on the UI thread. Tests drive the same presenter with fake ports, so
// button labels, progress, errors, and Play gating are deterministic without a
// display.
package presenter

import (
	"context"
	"errors"
	"fmt"
	"sync"
)

// SessionState describes the saved session at startup.
type SessionState int

const (
	// SessionNone means no usable session file exists.
	SessionNone SessionState = iota
	// SessionSaved means a session whose local expiry has not passed.
	SessionSaved
	// SessionExpired means a session file whose local expiry has passed.
	SessionExpired
)

var (
	// ErrNoCredential is returned by Ports.LoadCredential when no password is
	// remembered.
	ErrNoCredential = errors.New("no remembered password")
	// ErrSessionRejected is returned by Play when the service rejected the
	// saved session; the snapshot has already moved to the sign-in screen.
	ErrSessionRejected = errors.New("the saved session was rejected")
)

// Snapshot is the complete externally observable launcher state.
type Snapshot struct {
	// Screen is the account screen to render. It is ScreenMain whenever the
	// player is signed in.
	Screen       Screen
	SignedIn     bool
	AccountEmail string
	// PrimaryLabel is the single primary action: "Sign in", "Checking",
	// "Updating 42%", "Ready", or "Playing".
	PrimaryLabel string
	// PlayEnabled is true only when signed in, a verified client is installed,
	// no update is running, and no game process is active.
	PlayEnabled bool
	Checking    bool
	Updating    bool
	Playing     bool
	Progress    float64
	Stage       string
	// Warning is non-blocking; it keeps Play enabled when a verified client is
	// installed but the update check failed.
	Warning string
	Error   string
	// AccountError is the inline sign-in, sign-up, or verification error in
	// plain language; AccountErrorField names the input it belongs to
	// ("email", "password", "confirm", "join_code", "code"), empty when it
	// applies to the whole form. Update and Play problems use Error instead.
	AccountError      string
	AccountErrorField string
	// RememberPassword is the sign-in choice; it is off by default.
	// PasswordRemembered is true once a password is actually stored in the
	// operating-system credential store.
	RememberPassword   bool
	PasswordRemembered bool
	// Notice is a non-error confirmation such as "Email verified".
	Notice string
	// PendingEmail is the address an in-progress verification or password reset
	// is about; the sign-in screen prefills it.
	PendingEmail string
	// ClientVersion and LauncherVersion are shown for support.
	ClientVersion   string
	LauncherVersion string
}

// UpdateResult is what an update check reports.
type UpdateResult struct {
	// ClientCurrent is true when the installed client matches the signed
	// release. It is independent of the launcher version.
	ClientCurrent bool
	// ClientInstalled is true when a verified client exists on disk.
	ClientInstalled bool
	ClientVersion   string
}

// Ports are the presenter's entire outside world. Every field is optional in
// tests; a missing port reports a stable error instead of panicking.
type Ports struct {
	LauncherVersion string

	// LoadSession reports the saved session and whether it is usable, expired,
	// or absent. ValidateSession asks the service whether a restored token is
	// still accepted; only an explicit 401/403 rejection drops the session, so
	// an offline moment never signs the player out.
	LoadSession     func() (email, sessionToken string, state SessionState)
	ValidateSession func(ctx context.Context, sessionToken string) error
	SaveSession     func(email, sessionToken string) error
	ClearSession    func() error
	Login           func(ctx context.Context, email, password string) (sessionToken string, err error)
	Logout          func(ctx context.Context, sessionToken string) error

	// Register creates an account and reports whether the verification email
	// was delayed. VerifyEmail consumes the emailed code. ResendVerification
	// asks for a fresh code and reports the same delayed state.
	Register           func(ctx context.Context, email, password, joinCode string) (delayed bool, err error)
	VerifyEmail        func(ctx context.Context, code string) error
	ResendVerification func(ctx context.Context, email string) (delayed bool, err error)

	// Remembered-password port. The implementation must use the operating-system
	// credential store and never a plaintext file. LoadCredential returns
	// ErrNoCredential when nothing is saved.
	LoadCredential   func(ctx context.Context) (email, password string, err error)
	SaveCredential   func(ctx context.Context, email, password string) error
	DeleteCredential func(ctx context.Context) error

	// RequestPasswordReset asks for a reset email; the answer is generic
	// whether or not the address is registered. CompletePasswordReset sets the
	// new password with the emailed code and revokes every server session.
	RequestPasswordReset  func(ctx context.Context, email string) error
	CompletePasswordReset func(ctx context.Context, code, password string) error

	CheckUpdate   func(ctx context.Context) (UpdateResult, error)
	InstallUpdate func(ctx context.Context, progress func(fraction float64, stage string)) error

	// Launch starts the installed game client with a short-lived handoff token
	// and the signed game endpoint. It returns when the child exits.
	Launch func(ctx context.Context, sessionToken, endpoint, clientPath string, onProgress func()) error
	// OnGameStarted and OnGameExited let a window hide and reappear around the
	// child process. They are optional.
	OnGameStarted func()
	OnGameExited  func()
	// GameEndpoint is the signed wss:// address.
	GameEndpoint string
	// ClientPath is the installed client binary.
	ClientPath func() (string, bool)
}

// Presenter holds the snapshot and serialises actions.
type Presenter struct {
	ports Ports

	mu       sync.Mutex
	snapshot Snapshot
	token    string
	clientOK bool
	screen   Screen
}

// New builds a presenter in the signed-out, checking state.
func New(ports Ports) *Presenter {
	return &Presenter{
		ports:  ports,
		screen: ScreenSignIn,
		snapshot: Snapshot{
			PrimaryLabel:    "Sign in",
			LauncherVersion: ports.LauncherVersion,
		},
	}
}

// Snapshot returns a copy of the current state.
func (p *Presenter) Snapshot() Snapshot {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.snapshotLocked()
}

func (p *Presenter) snapshotLocked() Snapshot {
	snapshot := p.snapshot
	snapshot.Screen = p.screen
	if snapshot.SignedIn {
		snapshot.Screen = ScreenMain
	}
	return snapshot
}

// SetGameEndpoint updates the signed game address after the release check. A
// compliant launcher never accepts a player-entered address.
func (p *Presenter) SetGameEndpoint(endpoint string) {
	if endpoint == "" {
		return
	}
	p.ports.GameEndpoint = endpoint
}

// Start loads the saved session and begins the signed-release check. The GUI
// opens immediately; callers may render the signed-in or signed-out screen
// while Startup runs in the background.
func (p *Presenter) Start(ctx context.Context) {
	p.mu.Lock()
	p.snapshot.Checking = true
	p.snapshot.PrimaryLabel = "Checking for updates"
	p.mu.Unlock()
	p.restoreAccount(ctx)
	p.refreshGate()
	p.checkAndInstall(ctx, true)
}

// SignIn authenticates, stores the opaque session, and runs the existing update
// state. The password is never retained after this call.
func (p *Presenter) SignIn(ctx context.Context, email, password string) error {
	if p.ports.Login == nil {
		return p.fail("", "Sign-in is not available in this build.")
	}
	token, err := p.ports.Login(ctx, email, password)
	if err != nil {
		message, field := describeAccountError(opSignIn, err)
		return p.failWith(err, field, message)
	}
	return p.finishLogin(ctx, email, password, token)
}

// completeSignIn stores the opaque session and moves to the signed-in screen.
func (p *Presenter) completeSignIn(email, token string) error {
	if token == "" {
		return p.fail("", "Sign-in failed: the server returned no session.")
	}
	if p.ports.SaveSession != nil {
		if err := p.ports.SaveSession(email, token); err != nil {
			return p.failWith(err, "", "Could not save the session: "+err.Error())
		}
	}
	p.mu.Lock()
	p.token = token
	p.snapshot.SignedIn = true
	p.snapshot.AccountEmail = email
	p.snapshot.AccountError, p.snapshot.AccountErrorField, p.snapshot.Notice = "", "", ""
	p.mu.Unlock()
	p.refreshGate()
	return nil
}

// Logout revokes the session, clears the saved one, and forgets any remembered
// password. A failed remote logout still clears everything local so a shared
// machine is safe.
func (p *Presenter) Logout(ctx context.Context) {
	p.mu.Lock()
	token := p.token
	p.token = ""
	p.snapshot.SignedIn = false
	p.snapshot.AccountEmail = ""
	p.snapshot.Playing = false
	p.snapshot.Warning = ""
	p.screen = ScreenSignIn
	p.mu.Unlock()
	if p.ports.Logout != nil && token != "" {
		_ = p.ports.Logout(ctx, token)
	}
	if p.ports.ClearSession != nil {
		_ = p.ports.ClearSession()
	}
	p.forgetCredential(ctx)
	p.refreshGate()
}

// RetryUpdate reruns the signed-release check after a failure.
func (p *Presenter) RetryUpdate(ctx context.Context) {
	p.mu.Lock()
	p.snapshot.Error = ""
	p.snapshot.Warning = ""
	p.snapshot.Checking = true
	p.mu.Unlock()
	p.refreshGate()
	p.checkAndInstall(ctx, true)
}

// Play launches the installed client with the handoff token and signed game
// endpoint. It is refused unless Play is currently enabled.
func (p *Presenter) Play(ctx context.Context) error {
	p.mu.Lock()
	if !p.snapshot.PlayEnabled {
		p.mu.Unlock()
		return errors.New("play is not available")
	}
	token := p.token
	p.snapshot.Playing = true
	p.snapshot.PrimaryLabel = "Playing"
	p.mu.Unlock()

	if p.ports.Launch == nil {
		p.finishGame()
		return errors.New("the game launcher is not configured")
	}
	clientPath := ""
	if p.ports.ClientPath != nil {
		clientPath, _ = p.ports.ClientPath()
	}
	if p.ports.OnGameStarted != nil {
		p.ports.OnGameStarted()
	}
	// Launch blocks for the life of the child process. The GUI dispatches this
	// call from its own goroutine so the window can hide.
	err := p.ports.Launch(ctx, token, p.ports.GameEndpoint, clientPath, func() {})
	if p.ports.OnGameExited != nil {
		p.ports.OnGameExited()
	}
	p.finishGame()
	if isSessionRejected(err) {
		p.recoverRejectedSession(ctx)
		return ErrSessionRejected
	}
	p.RetryUpdate(ctx)
	return err
}

// GameExited returns the launcher to Ready and re-checks the release feed, as
// the window does when it reappears after the game.
func (p *Presenter) GameExited(ctx context.Context) {
	p.finishGame()
	p.RetryUpdate(ctx)
}

func (p *Presenter) finishGame() {
	p.mu.Lock()
	p.snapshot.Playing = false
	p.mu.Unlock()
	p.refreshGate()
}

func (p *Presenter) checkAndInstall(ctx context.Context, install bool) {
	if p.ports.CheckUpdate == nil {
		p.mu.Lock()
		p.snapshot.Checking = false
		p.snapshot.Updating = false
		p.snapshot.Stage = "Ready"
		p.mu.Unlock()
		p.refreshGate()
		return
	}
	if p.ports.CheckUpdate != nil {
		result, err := p.ports.CheckUpdate(ctx)
		if err != nil {
			p.mu.Lock()
			p.snapshot.Checking = false
			p.snapshot.Updating = false
			p.snapshot.ClientVersion = result.ClientVersion
			p.clientOK = result.ClientInstalled
			if result.ClientInstalled {
				p.snapshot.Warning = "Update check failed; the installed client is still playable."
			} else {
				p.snapshot.Error = "Update check failed: " + userMessage(err)
			}
			p.mu.Unlock()
			p.refreshGate()
			return
		}
		p.mu.Lock()
		p.clientOK = result.ClientCurrent
		p.snapshot.ClientVersion = result.ClientVersion
		p.snapshot.Checking = false
		p.mu.Unlock()
		if result.ClientCurrent {
			p.mu.Lock()
			p.snapshot.Updating = false
			p.snapshot.Progress = 1.0
			p.snapshot.Stage = "Ready"
			p.mu.Unlock()
			p.refreshGate()
			return
		}
		if !install || p.ports.InstallUpdate == nil {
			p.mu.Lock()
			p.snapshot.Updating = false
			p.snapshot.Stage = "Update available"
			p.mu.Unlock()
			p.refreshGate()
			return
		}
		p.mu.Lock()
		p.snapshot.Updating = true
		p.snapshot.Stage = "Downloading"
		p.snapshot.Progress = 0.0
		p.mu.Unlock()
		p.refreshGate()
		err = p.ports.InstallUpdate(ctx, func(fraction float64, stage string) {
			p.mu.Lock()
			p.snapshot.Progress = clamp01(fraction)
			if stage != "" {
				p.snapshot.Stage = stage
			}
			p.snapshot.PrimaryLabel = fmt.Sprintf("Updating %d%%", int(p.snapshot.Progress*100))
			p.mu.Unlock()
		})
		p.mu.Lock()
		p.snapshot.Updating = false
		if err != nil {
			p.snapshot.Error = "Update failed: " + userMessage(err)
			p.clientOK = false
		} else {
			p.clientOK = true
			p.snapshot.Progress = 1.0
			p.snapshot.Stage = "Ready"
			p.snapshot.Error = ""
		}
		p.mu.Unlock()
		p.refreshGate()
	}
}

func (p *Presenter) refreshGate() {
	p.mu.Lock()
	defer p.mu.Unlock()
	canPlay := p.snapshot.SignedIn && p.clientOK && !p.snapshot.Checking &&
		!p.snapshot.Updating && !p.snapshot.Playing
	p.snapshot.PlayEnabled = canPlay
	switch {
	case p.snapshot.Playing:
		p.snapshot.PrimaryLabel = "Playing"
	case p.snapshot.Updating:
		p.snapshot.PrimaryLabel = fmt.Sprintf("Updating %d%%", int(p.snapshot.Progress*100))
	case p.snapshot.Checking:
		p.snapshot.PrimaryLabel = "Checking for updates"
	case canPlay:
		p.snapshot.PrimaryLabel = "Ready"
	case p.snapshot.SignedIn:
		p.snapshot.PrimaryLabel = "Update required"
	default:
		p.snapshot.PrimaryLabel = "Sign in"
	}
}

// fail records an inline error and returns it as an error.
func (p *Presenter) fail(field, message string) error {
	return p.failWith(errors.New(message), field, message)
}

func (p *Presenter) failWith(err error, field, message string) error {
	p.mu.Lock()
	p.snapshot.AccountError = message
	p.snapshot.AccountErrorField = field
	p.snapshot.Notice = ""
	p.mu.Unlock()
	return err
}

func clamp01(value float64) float64 {
	if value < 0 {
		return 0
	}
	if value > 1 {
		return 1
	}
	return value
}

func userMessage(err error) string {
	if err == nil {
		return ""
	}
	text := err.Error()
	if len(text) > 240 {
		text = text[:240]
	}
	return text
}
