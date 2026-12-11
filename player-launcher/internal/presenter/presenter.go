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

// Endpoints are the signed portal (https) and game (wss) addresses. They only
// ever come from a verified release manifest, fresh or cached.
type Endpoints struct {
	Portal string
	Game   string
}

var (
	// ErrNoEndpoints is returned by account ports while no verified portal
	// address is known yet.
	ErrNoEndpoints = errors.New("no verified server address")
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
	// EndpointsReady is true when verified portal and game addresses are known;
	// EndpointsCached when they are the last verified pair after a failed check.
	// Play needs them. RetryAvailable is true when Retry can help: the check
	// failed or no verified address is known.
	EndpointsReady  bool
	EndpointsCached bool
	RetryAvailable  bool
	// RestartAvailable is true when a newer launcher is staged and an optional
	// Restart action should be offered; Play stays available. Restarting is true
	// while a restart is under way, and QuitRequested tells the window to close
	// because the replacement launcher has been started.
	RestartAvailable bool
	Restarting       bool
	QuitRequested    bool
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
	// LauncherNewer is true when the signed launcher is newer than the running
	// one. LauncherStaged is true when it is already on disk and only needs a
	// restart. LauncherRequired is true when the running launcher is below the
	// release's minimum, so the restart cannot be postponed. Installed is true
	// when an install changed files.
	LauncherNewer    bool
	LauncherStaged   bool
	LauncherRequired bool
	LauncherVersion  string
	Installed        bool
	// Endpoints are the verified addresses; EndpointsCached is true when they
	// are the last verified pair because the fresh check failed.
	Endpoints       Endpoints
	EndpointsCached bool
}

// CompatibilityRejection is returned by Ports.Launch when the game exited
// because the server refused this client's version. It carries only the
// protocol and content schema the server requires.
type CompatibilityRejection struct {
	RequiredProtocol      int
	RequiredContentSchema int
}

// Error implements error.
func (e *CompatibilityRejection) Error() string {
	return "the server requires a newer game version"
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

	CheckUpdate func(ctx context.Context) (UpdateResult, error)
	// InstallUpdate installs the missing or stale client and stages a newer
	// launcher; it never restarts. ResolveCompatibility does the same for the
	// release a rejecting server requires.
	InstallUpdate        func(ctx context.Context, progress func(fraction float64, stage string)) (UpdateResult, error)
	ResolveCompatibility func(ctx context.Context, rejection CompatibilityRejection, progress func(fraction float64, stage string)) (UpdateResult, error)
	// Restart starts the replacement launcher. It returns nil once the window
	// should close; the window never closes itself on a failed restart.
	Restart func(ctx context.Context) error

	// Launch starts the installed game client with a short-lived handoff token
	// and the signed game endpoint, calls onStarted once the client has
	// completed its handshake, and returns when the child exits. A server
	// version rejection is returned as *CompatibilityRejection.
	Launch func(ctx context.Context, sessionToken, endpoint, clientPath string, onStarted func()) error
	// OnGameStarted runs when the game has really started and OnGameExited
	// after it ended, so a window can hide and reappear. They are optional.
	OnGameStarted func()
	OnGameExited  func()
	// ClientPath is the installed client binary.
	ClientPath func() (string, bool)
}

// Presenter holds the snapshot and serialises actions.
type Presenter struct {
	ports Ports

	mu        sync.Mutex
	snapshot  Snapshot
	token     string
	clientOK  bool
	screen    Screen
	endpoints Endpoints
	// lastInstalled records whether the most recent install changed anything.
	lastInstalled bool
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

// Start loads the saved session and begins the signed-release check. The GUI
// opens immediately; callers may render the signed-in or signed-out screen
// while Startup runs in the background.
func (p *Presenter) Start(ctx context.Context) {
	p.mu.Lock()
	p.snapshot.Checking = true
	p.snapshot.PrimaryLabel = "Checking for updates"
	p.mu.Unlock()
	// The signed manifest is the only source of the portal address, so it is
	// checked before any account call such as validating a saved session.
	result, err := p.fetchUpdate(ctx)
	p.restoreAccount(ctx)
	p.refreshGate()
	p.applyUpdate(ctx, result, err, true)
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
	endpoint := p.endpoints.Game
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
	// The window hides only once the game has really started, so a failed
	// launch leaves it where the player can read the error.
	started := false
	onStarted := func() {
		started = true
		if p.ports.OnGameStarted != nil {
			p.ports.OnGameStarted()
		}
	}
	// Launch blocks for the life of the child process. The GUI dispatches this
	// call from its own goroutine so the window can hide.
	err := p.ports.Launch(ctx, token, endpoint, clientPath, onStarted)
	// Back to Ready first, so the window reappears in its final state.
	p.finishGame()
	if started && p.ports.OnGameExited != nil {
		p.ports.OnGameExited()
	}
	var rejection *CompatibilityRejection
	switch {
	case isSessionRejected(err):
		p.recoverRejectedSession(ctx)
		return ErrSessionRejected
	case errors.As(err, &rejection):
		p.resolveCompatibility(ctx, *rejection)
		return nil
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
	result, err := p.fetchUpdate(ctx)
	p.applyUpdate(ctx, result, err, install)
}

// fetchUpdate runs the release check and records the verified endpoints it
// returned, fresh or cached.
func (p *Presenter) fetchUpdate(ctx context.Context) (UpdateResult, error) {
	if p.ports.CheckUpdate == nil {
		return UpdateResult{}, nil
	}
	result, err := p.ports.CheckUpdate(ctx)
	p.adoptEndpoints(result)
	return result, err
}

func (p *Presenter) adoptEndpoints(result UpdateResult) {
	if result.Endpoints.Portal == "" || result.Endpoints.Game == "" {
		return
	}
	p.mu.Lock()
	p.endpoints = result.Endpoints
	p.snapshot.EndpointsReady = true
	p.snapshot.EndpointsCached = result.EndpointsCached
	p.mu.Unlock()
}

func (p *Presenter) applyUpdate(ctx context.Context, result UpdateResult, err error, install bool) {
	if p.ports.CheckUpdate == nil {
		p.mu.Lock()
		p.snapshot.Checking = false
		p.snapshot.Updating = false
		p.snapshot.Stage = "Ready"
		p.mu.Unlock()
		p.refreshGate()
		return
	}
	if err != nil {
		p.mu.Lock()
		p.snapshot.Checking = false
		p.snapshot.Updating = false
		p.snapshot.ClientVersion = result.ClientVersion
		// Play survives a failed check only on a verified client and the last
		// verified endpoints; without both there is nothing safe to connect to.
		p.clientOK = result.ClientInstalled && p.endpoints.Game != ""
		switch {
		case p.clientOK:
			p.snapshot.Warning = "Update check failed; playing with the last verified client and servers."
		case p.endpoints.Game == "":
			p.snapshot.Error = "Update check failed and no verified server address is saved: " + userMessage(err) + ". Retry when you are online."
		default:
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

	// A missing or stale client is repaired even when the launcher is current,
	// and a newer launcher is staged unless it already is.
	needsInstall := !result.ClientCurrent || (result.LauncherNewer && !result.LauncherStaged)
	switch {
	case !needsInstall:
		p.mu.Lock()
		p.snapshot.Updating = false
		p.snapshot.Progress = 1.0
		p.snapshot.Stage = "Ready"
		p.mu.Unlock()
		p.refreshGate()
		p.settleLauncher(ctx, result)
	case !install || p.ports.InstallUpdate == nil:
		p.mu.Lock()
		p.snapshot.Updating = false
		p.snapshot.Stage = "Update available"
		p.mu.Unlock()
		p.refreshGate()
	default:
		p.runInstall(ctx, result.ClientCurrent, p.ports.InstallUpdate)
	}
}

// runInstall runs one install and then applies the staged-launcher rules.
// clientWasCurrent decides whether a failure may still leave Play available.
func (p *Presenter) runInstall(ctx context.Context, clientWasCurrent bool, run func(context.Context, func(float64, string)) (UpdateResult, error)) {
	p.mu.Lock()
	p.lastInstalled = false
	p.snapshot.Updating = true
	p.snapshot.Stage = "Downloading"
	p.snapshot.Progress = 0.0
	p.mu.Unlock()
	p.refreshGate()
	result, err := run(ctx, func(fraction float64, stage string) {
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
	switch {
	case err != nil && clientWasCurrent:
		// Only the launcher stage failed; the verified client still works.
		p.snapshot.Warning = "Launcher update failed: " + userMessage(err) + ". Play still works."
		p.snapshot.Stage = "Ready"
	case err != nil:
		p.snapshot.Error = "Update failed: " + userMessage(err)
		p.clientOK = false
	default:
		p.clientOK = true
		p.lastInstalled = result.Installed || result.LauncherStaged
		p.snapshot.Progress = 1.0
		p.snapshot.Stage = "Ready"
		p.snapshot.Error = ""
	}
	p.mu.Unlock()
	if err == nil {
		p.adoptEndpoints(result)
	}
	p.refreshGate()
	if err == nil {
		p.settleLauncher(ctx, result)
	}
}

// settleLauncher applies the restart rules to a staged launcher: a required
// update restarts at once, an optional one offers a Restart action and leaves
// Play available.
func (p *Presenter) settleLauncher(ctx context.Context, result UpdateResult) {
	if !result.LauncherStaged {
		return
	}
	if result.LauncherRequired {
		_ = p.Restart(ctx)
		return
	}
	p.mu.Lock()
	p.snapshot.RestartAvailable = true
	p.snapshot.Stage = restartStage(result.LauncherVersion)
	p.mu.Unlock()
}

func restartStage(version string) string {
	if version == "" {
		return "A launcher update is ready. Restart to use it."
	}
	return "Launcher " + version + " is ready. Restart to use it."
}

// Restart starts the replacement launcher so the staged update takes effect.
// On success the snapshot asks the window to close.
func (p *Presenter) Restart(ctx context.Context) error {
	p.mu.Lock()
	if p.snapshot.Restarting || p.snapshot.QuitRequested || p.snapshot.Playing {
		p.mu.Unlock()
		return errors.New("restart is not available right now")
	}
	p.snapshot.Restarting = true
	p.snapshot.RestartAvailable = false
	p.snapshot.Stage = "Restarting to finish the update"
	p.mu.Unlock()
	p.refreshGate()

	var err error
	if p.ports.Restart == nil {
		err = errors.New("restart is not configured")
	} else {
		err = p.ports.Restart(ctx)
	}
	p.mu.Lock()
	p.snapshot.Restarting = false
	if err != nil {
		p.snapshot.RestartAvailable = true
		p.snapshot.Error = "Could not restart the launcher. Close it and open it again to finish the update."
	} else {
		p.snapshot.QuitRequested = true
	}
	p.mu.Unlock()
	p.refreshGate()
	return err
}

// resolveCompatibility runs the update path after the server refused this
// client, instead of leaving the player at a dialog.
func (p *Presenter) resolveCompatibility(ctx context.Context, rejection CompatibilityRejection) {
	if p.ports.ResolveCompatibility == nil {
		p.mu.Lock()
		p.snapshot.Error = "The server no longer accepts this version. Update the launcher and the game client."
		p.mu.Unlock()
		return
	}
	p.mu.Lock()
	p.snapshot.Error = ""
	p.snapshot.Warning = ""
	p.snapshot.Stage = "The server needs a newer version; updating"
	p.mu.Unlock()
	p.runInstall(ctx, false, func(ctx context.Context, report func(float64, string)) (UpdateResult, error) {
		return p.ports.ResolveCompatibility(ctx, rejection, report)
	})
	p.mu.Lock()
	noRelease := p.snapshot.Error == "" && !p.lastInstalled
	if noRelease {
		p.clientOK = false
		p.snapshot.Error = "No signed release matches this server yet. Contact the server operator."
	}
	p.mu.Unlock()
	if noRelease {
		p.refreshGate()
	}
}

func (p *Presenter) refreshGate() {
	p.mu.Lock()
	defer p.mu.Unlock()
	canPlay := p.snapshot.SignedIn && p.clientOK && p.endpoints.Game != "" && !p.snapshot.Checking &&
		!p.snapshot.Updating && !p.snapshot.Playing &&
		!p.snapshot.Restarting && !p.snapshot.QuitRequested
	p.snapshot.PlayEnabled = canPlay
	p.snapshot.RetryAvailable = !p.snapshot.Checking && !p.snapshot.Updating && !p.snapshot.Playing &&
		!p.snapshot.Restarting && (p.snapshot.Error != "" || p.endpoints.Game == "")
	switch {
	case p.snapshot.Restarting || p.snapshot.QuitRequested:
		p.snapshot.PrimaryLabel = "Restarting"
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
