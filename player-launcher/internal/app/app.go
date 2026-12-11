// Package app implements the player-launcher command line: the screen
// scaffold, the headless self-test, and the `run` command that starts Godot.
package app

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/compat"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/handoff"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/launcher"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/offline"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/shell"
)

// Version is the launcher version. A signed release tag must match it; the
// updater also uses it to decide whether a release is newer.
const Version = "0.1.3"

// SupportedProtocol and SupportedContentSchema are the release compatibility
// versions this launcher build understands.
const (
	SupportedProtocol      = 1
	SupportedContentSchema = 1
)

// Exit codes used by the CLI and the CI smoke test.
const (
	ExitOK    = 0
	ExitError = 1
	ExitUsage = 2
)

// Test seams. Production uses the package defaults; tests replace these to
// exercise the compatibility UX without a network or a real Godot process.
var (
	runClient              = launcher.Run
	checkCompatibleRelease = compat.CheckRelease
)

// Main runs the CLI with a background context. It is the seam used by tests.
func Main(args []string, stdout, stderr io.Writer) int {
	return MainContext(context.Background(), args, stdout, stderr)
}

// MainContext runs the CLI with a caller-provided context. The context
// cancels a running `run` command and terminates its child process.
func MainContext(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	return MainWithIO(ctx, args, nil, stdout, stderr)
}

// Options provides the CLI's standard input and its credential-store seam.
type Options struct {
	// Stdin carries passwords. It defaults to os.Stdin.
	Stdin io.Reader
	// CredentialStore defaults to the operating system's credential store.
	CredentialStore credential.Store
}

// MainWithIO runs the CLI with explicit standard input. Account commands read
// the password from stdin so it never appears in process arguments.
func MainWithIO(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	return MainWithOptions(ctx, args, Options{Stdin: stdin}, stdout, stderr)
}

// MainWithOptions runs the CLI with caller-provided inputs and seams. Tests use
// it to supply an in-memory credential store instead of the operating system's.
func MainWithOptions(ctx context.Context, args []string, options Options, stdout, stderr io.Writer) int {
	if ctx == nil {
		ctx = context.Background()
	}
	if options.Stdin == nil {
		options.Stdin = os.Stdin
	}
	if options.CredentialStore == nil {
		options.CredentialStore = credential.New()
	}
	if len(args) > 0 {
		switch args[0] {
		case "run":
			return runCommand(ctx, args[1:], options, stdout, stderr)
		case "register":
			return registerCommand(ctx, args[1:], options.Stdin, stdout, stderr)
		case "verify":
			return verifyCommand(ctx, args[1:], stdout, stderr)
		case "resend":
			return resendCommand(ctx, args[1:], stdout, stderr)
		case "forgot-password":
			return forgotPasswordCommand(ctx, args[1:], stdout, stderr)
		case "reset-password":
			return resetPasswordCommand(ctx, args[1:], options.Stdin, stdout, stderr)
		case "login":
			return loginCommand(ctx, args[1:], options, stdout, stderr)
		case "logout":
			return logoutCommand(ctx, args[1:], options, stdout, stderr)
		case "credential":
			return credentialCommand(ctx, args[1:], options, stdout, stderr)
		case "character":
			return characterCommand(ctx, args[1:], stdout, stderr)
		case "release":
			return releaseCommand(ctx, args[1:], stdout, stderr)
		case "update":
			return updateCommand(ctx, args[1:], stdout, stderr)
		case "rollback":
			return rollbackCommand(ctx, args[1:], stdout, stderr)
		case "gui":
			return guiCommand(ctx, args[1:], options, stdout, stderr)
		}
	}

	flags := flag.NewFlagSet("player-launcher", flag.ContinueOnError)
	flags.SetOutput(stderr)
	flags.Usage = func() { printUsage(stderr) }

	screenName := flags.String("screen", string(shell.ScreenAccount), "account, character, online, offline, or diagnostics")
	selfTest := flags.Bool("self-test", false, "run the headless launcher and handoff self-test")
	showVersion := flags.Bool("version", false, "print the launcher version")
	var actions actionList
	flags.Var(&actions, "action", "navigation action; repeatable or comma-separated")

	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 {
		fmt.Fprintf(stderr, "player-launcher: unexpected arguments: %s\n", strings.Join(flags.Args(), " "))
		printUsage(stderr)
		return ExitUsage
	}
	if *showVersion {
		fmt.Fprintf(stdout, "player-launcher %s (%s/%s)\n", Version, runtime.GOOS, runtime.GOARCH)
		return ExitOK
	}
	if *selfTest {
		return runSelfTest(stdout, stderr)
	}

	screen, err := shell.ParseScreen(*screenName)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitUsage
	}
	state, err := shell.NewAt(screen)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitUsage
	}
	for _, rawAction := range actions {
		action := shell.Action(rawAction)
		if err := state.Apply(action); err != nil {
			fmt.Fprintf(stderr, "player-launcher: %v\n", err)
			return ExitUsage
		}
		fmt.Fprintf(stdout, "Action: %s -> screen %s\n", action, state.Screen())
	}

	renderScreen(stdout, state)
	return ExitOK
}

func runCommand(ctx context.Context, args []string, options Options, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher run", flag.ContinueOnError)
	flags.SetOutput(stderr)
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher run --godot <path> --mode online|offline [--connect <wss-url>] [--game <dir>] [--session-file <path>] [--offline-data-dir <dir>] [--offline-auth-binary <path>] [--offline-content-repo <url>] [-- <extra engine args>]")
	}
	godot := flags.String("godot", "godot", "path to the Godot executable")
	gameDir := flags.String("game", ".", "path to the Godot project")
	mode := flags.String("mode", string(shell.ModeOffline), "online or offline")
	connectURL := flags.String("connect", "", "online game WebSocket URL, for example wss://game.example.test (required with --mode online)")
	sessionFile := flags.String("session-file", "", "override the per-user session file")
	offlineDataDir := flags.String("offline-data-dir", "", "isolated offline data directory (env RPG_GODOT_OFFLINE_DATA_DIR)")
	offlineAuthAddr := flags.String("offline-auth-addr", "", "loopback auth listen address (env RPG_GODOT_OFFLINE_AUTH_ADDR)")
	offlineAuthBinary := flags.String("offline-auth-binary", "", "auth/portal executable (env RPG_GODOT_AUTH_BINARY)")
	offlineServerBinary := flags.String("offline-server-binary", "", "authoritative server executable (env RPG_GODOT_SERVER_BINARY)")
	offlineContentRepo := flags.String("offline-content-repo", "", "Git repository the offline content worker polls (env RPG_GODOT_CONTENT_REPO; default: game checkout origin)")
	offlineContentState := flags.String("offline-content-state", "", "worker state.json the local server follows (env RPG_GODOT_CONTENT_STATE)")
	offlineContentPoll := flags.Duration("offline-content-poll", 0, "offline content poll interval (env RPG_GODOT_CONTENT_POLL)")
	offlineStartupTimeout := flags.Duration("offline-startup-timeout", 0, "how long to wait for the offline auth and game servers")
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if _, err := shell.ParseMode(*mode); err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitUsage
	}
	*connectURL = strings.TrimSpace(*connectURL)
	if *mode == string(shell.ModeOnline) {
		if *connectURL == "" {
			fmt.Fprintln(stderr, "player-launcher: --mode online requires --connect=wss://host (the public game URL)")
			return ExitUsage
		}
		if !strings.HasPrefix(*connectURL, "ws://") && !strings.HasPrefix(*connectURL, "wss://") {
			fmt.Fprintln(stderr, "player-launcher: --connect must start with ws:// or wss://")
			return ExitUsage
		}
	} else if *connectURL != "" {
		fmt.Fprintln(stderr, "player-launcher: --connect is only valid with --mode online; offline uses its own loopback URL")
		return ExitUsage
	}

	if *mode == string(shell.ModeOffline) {
		err := offline.Run(ctx, offline.Config{
			DataDir:             *offlineDataDir,
			SessionFile:         *sessionFile,
			AuthAddress:         *offlineAuthAddr,
			AuthBinary:          *offlineAuthBinary,
			ServerBinary:        *offlineServerBinary,
			ContentRepo:         *offlineContentRepo,
			ContentStatePath:    *offlineContentState,
			ContentPollInterval: *offlineContentPoll,
			GodotBinary:         *godot,
			GameDir:             *gameDir,
			ClientExtraArgs:     flags.Args(),
			Stdout:              stdout,
			Stderr:              stderr,
			Log:                 stderr,
			StartupTimeout:      *offlineStartupTimeout,
		})
		if err != nil {
			var loginErr *offline.LoginRequiredError
			if errors.As(err, &loginErr) {
				fmt.Fprintf(stderr, "player-launcher: %v\n", err)
				return ExitError
			}
			if errors.Is(err, context.Canceled) {
				return ExitOK
			}
			fmt.Fprintf(stderr, "player-launcher: %v\n", err)
			return ExitError
		}
		return ExitOK
	}

	handoffOptions := handoff.Options{}
	var err error
	handoffOptions, err = onlineHandoffOptions(ctx, *sessionFile, options.CredentialStore)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}

	// The client prints one structured rejection line when the server's
	// pre-entry compatibility gate refuses it. Forwarding through the monitor
	// keeps the launcher output unchanged while capturing only the whitelisted
	// version matrix.
	monitor := compat.NewMonitor(stdout, stderr)
	err = runClient(ctx, launcher.Config{
		Executable: *godot,
		GameDir:    *gameDir,
		Mode:       *mode,
		ExtraArgs:  flags.Args(),
		UserArgs:   []string{"--connect=" + *connectURL},
		Stdout:     monitor.Stdout(),
		Stderr:     monitor.Stderr(),
		Log:        stderr,
		Handoff:    handoffOptions,
	})
	monitor.Flush()
	if mismatch, ok := monitor.Rejection(); ok && mismatch.UpdateRequired {
		reportCompatibilityMismatch(ctx, mismatch, stderr)
		return ExitError
	}
	if err != nil {
		if errors.Is(err, context.Canceled) {
			return ExitOK
		}
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}
	return ExitOK
}

// reportCompatibilityMismatch explains a pre-entry server rejection and offers
// the signed self-update. It reports whether a compatible release exists, or
// says so plainly when the release feed has none. Only version metadata from
// the whitelisted rejection is printed: never a password, session token, game
// token, or reconnect capability.
func reportCompatibilityMismatch(ctx context.Context, mismatch compat.Mismatch, stderr io.Writer) {
	command := compat.UpdateCommandFor(mismatch.RequiredProtocol, mismatch.RequiredContentSchema)
	fmt.Fprintln(stderr, "player-launcher: update required")
	for _, line := range strings.Split(strings.TrimRight(mismatch.Explain(), "\n"), "\n") {
		fmt.Fprintf(stderr, "player-launcher: %s\n", line)
	}
	if mismatch.RequiredProtocol <= 0 && mismatch.RequiredContentSchema <= 0 {
		fmt.Fprintf(stderr, "player-launcher: run %q for a compatible launcher and game client\n", command)
		return
	}
	status := checkCompatibleRelease(ctx, compat.CheckConfig{
		ReleaseBaseURL: os.Getenv(releaseURLEnv),
		InstallDir:     os.Getenv(launcherDirEnv),
		CurrentVersion: Version,
		Protocol:       mismatch.RequiredProtocol,
		ContentSchema:  mismatch.RequiredContentSchema,
	})
	switch status.Status {
	case compat.StatusAvailable:
		fmt.Fprintf(
			stderr,
			"player-launcher: compatible release %s is available; run %q to install it\n",
			status.Version,
			command,
		)
	case compat.StatusNoCompatible:
		fmt.Fprintf(
			stderr,
			"player-launcher: no compatible release is available yet; the server requires protocol %d and content schema %d, so contact the server operator\n",
			mismatch.RequiredProtocol,
			mismatch.RequiredContentSchema,
		)
	case compat.StatusCheckFailed:
		fmt.Fprintf(
			stderr,
			"player-launcher: could not check the signed release feed; when it is reachable run %q\n",
			command,
		)
	default:
		fmt.Fprintf(stderr, "player-launcher: run %q for a compatible launcher and game client\n", command)
	}
}

func renderScreen(w io.Writer, state *shell.State) {
	fmt.Fprintf(w, "Screen: %s\n", state.Screen())
	switch state.Screen() {
	case shell.ScreenAccount:
		fmt.Fprintln(w, "Login or manage the account with: player-launcher login|logout|register|verify|resend|forgot-password|reset-password --help")
		fmt.Fprintln(w, "Forgotten password: request a reset code, then set a new password.")
		fmt.Fprintln(w, "Remember password is off by default: add --remember-password to login. Forget it with: player-launcher credential forget")
		fmt.Fprintln(w, "Updates: check with 'player-launcher update --check', install with 'player-launcher update', restore the previous build with 'player-launcher rollback'")
	case shell.ScreenCharacter:
		fmt.Fprintln(w, "List, create, select, or delete living characters with: player-launcher character list|create|select|delete")
		fmt.Fprintln(w, "An account owns at most three living characters. Deletion requires typing the character name.")
	case shell.ScreenOnline:
		fmt.Fprintln(w, "Online play uses the saved auth session and a short-lived game token in the local handoff.")
	case shell.ScreenOffline:
		fmt.Fprintln(w, "Offline play runs the same local services against an isolated database.")
	case shell.ScreenDiagnostics:
		fmt.Fprintf(w, "Launcher: %s (%s/%s)\n", Version, runtime.GOOS, runtime.GOARCH)
		fmt.Fprintln(w, "Handoff: loopback-only, single-use, 60-second token lifetime and handshake deadline")
		fmt.Fprintln(w, "Credentials: passwords are read from stdin and sent only in auth request bodies; remembered passwords live only in the operating-system credential store")
		fmt.Fprintln(w, "Updates: signed manifests, SHA-256-verified artifacts, atomic install, and a retained previous build (player-launcher update|rollback)")
	}
	if state.Started() {
		fmt.Fprintf(w, "Selected mode: %s\n", state.Mode())
		fmt.Fprintf(w, "Launch with: player-launcher run --mode %s\n", state.Mode())
	}
	fmt.Fprintf(w, "Available actions: %s\n", shell.ActionsText(state.Actions()))
}

func printUsage(w io.Writer) {
	fmt.Fprintf(w, `Usage:
  player-launcher [--screen <%s>] [--action <action> ...]
  player-launcher --self-test
  player-launcher --version
  player-launcher gui [--auth-url <url>] [--game-url <wss-url>] [--session-file <path>] [--release-url <url>] [--client <path>]
  player-launcher run --godot <path> --mode online|offline [--connect <wss-url>] [--game <dir>] [--session-file <path>] [--offline-data-dir <dir>] [--offline-auth-binary <path>] [--offline-content-repo <url>] [--offline-content-poll <duration>] [-- <extra engine args>]
  player-launcher login --email <address> [--remember-password] [--auth-url <url>] [--session-file <path>]
  player-launcher logout [--session-file <path>]
  player-launcher credential forget
  player-launcher register --email <address> [--join-code <code>] [--auth-url <url>]
  player-launcher verify --token <verification-code> [--auth-url <url>]
  player-launcher resend --email <address> [--auth-url <url>]
  player-launcher forgot-password --email <address> [--auth-url <url>]
  player-launcher reset-password --token <reset-code> [--auth-url <url>]
  player-launcher character list|create|select|delete --help
  player-launcher update [--check] [--with-client] [--release-url <url>] [--install-dir <dir>]
  player-launcher rollback [--install-dir <dir>]
  player-launcher release verify --manifest <file> [--signature <file>] [--artifact-dir <dir>]

register, login, and reset-password read the password from standard input. The default auth URL
is the offline loopback service; online play expects the public HTTPS URL.
login saves an opaque session under the per-user config directory with 0600
permissions. RPG_GODOT_SESSION_FILE overrides that path.
--remember-password is opt-in and stores the login only in the operating-system
credential store (Windows Credential Manager or Linux Secret Service); no
plaintext credential file is written. "credential forget" revokes it.
`, strings.Join(screenNames(), "|"))
}

// clientFilePresent reports whether path names an existing regular file. It is
// the fallback the launcher window uses when the signed release check fails:
// an explicitly installed client stays playable, with a warning, instead of
// disabling Play because the feed is unreachable or ahead of this build.
func clientFilePresent(path string) bool {
	if strings.TrimSpace(path) == "" {
		return false
	}
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}

func screenNames() []string {
	screens := shell.Screens()
	names := make([]string, len(screens))
	for i, screen := range screens {
		names[i] = string(screen)
	}
	return names
}

type actionList []string

func (a *actionList) String() string { return strings.Join(*a, ",") }

func (a *actionList) Set(value string) error {
	for _, part := range strings.Split(value, ",") {
		part = strings.TrimSpace(part)
		if part == "" {
			return errors.New("empty navigation action")
		}
		*a = append(*a, part)
	}
	return nil
}
