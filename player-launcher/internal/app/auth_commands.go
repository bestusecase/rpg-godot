package app

import (
	"bufio"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
)

// defaultAuthURL is the offline loopback service started by the launcher's
// local stack. Online play passes the public HTTPS auth URL explicitly.
const defaultAuthURL = "http://127.0.0.1:8091"

func registerCommand(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher register", flag.ContinueOnError)
	flags.SetOutput(stderr)
	authURL := flags.String("auth-url", defaultAuthURL, "auth/portal base URL")
	emailAddress := flags.String("email", "", "account email address")
	joinCode := flags.String("join-code", "", "private join code required by online registration")
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher register --email <address> [--join-code <code>] [--auth-url <url>]")
		fmt.Fprintln(stderr, "The password is read from standard input and is never placed in arguments or logs.")
	}
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 || strings.TrimSpace(*emailAddress) == "" {
		fmt.Fprintln(stderr, "player-launcher: register requires --email and accepts no positional arguments")
		flags.Usage()
		return ExitUsage
	}

	explicitAuth := flagWasSet(flags, "auth-url")
	_, resolvedURL, cleanup, err := startOfflineAuthIfNeeded(ctx, *authURL, explicitAuth, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}
	defer cleanup()

	client, err := auth.New(resolvedURL)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitUsage
	}

	plaintext, err := readPassword(stdin, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitUsage
	}

	result, err := client.Register(ctx, auth.RegisterRequest{
		Email:    *emailAddress,
		Password: plaintext,
		JoinCode: *joinCode,
	})
	if err != nil {
		return reportAccountFailure(stderr, "Registration", err)
	}

	fmt.Fprintln(stdout, "Registration accepted.")
	if result.Delayed() {
		fmt.Fprintln(stdout, "Email: delayed. The verification email could not be sent yet.")
		if explicitAuth {
			fmt.Fprintf(stdout, "Retry later with: player-launcher resend --auth-url %s --email %s\n",
				resolvedURL, *emailAddress)
		} else {
			fmt.Fprintf(stdout, "Retry later with: player-launcher resend --email %s\n", *emailAddress)
		}
		return ExitOK
	}
	fmt.Fprintf(stdout, "Email: sent. Check %s for the next step.\n", *emailAddress)
	return ExitOK
}

func verifyCommand(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher verify", flag.ContinueOnError)
	flags.SetOutput(stderr)
	authURL := flags.String("auth-url", defaultAuthURL, "auth/portal base URL")
	token := flags.String("token", "", "verification code from the email")
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher verify --token <verification-code> [--auth-url <url>]")
	}
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 || strings.TrimSpace(*token) == "" {
		fmt.Fprintln(stderr, "player-launcher: verify requires --token and accepts no positional arguments")
		flags.Usage()
		return ExitUsage
	}

	explicitAuth := flagWasSet(flags, "auth-url")
	_, resolvedURL, cleanup, err := startOfflineAuthIfNeeded(ctx, *authURL, explicitAuth, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}
	defer cleanup()

	client, err := auth.New(resolvedURL)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitUsage
	}

	if _, err := client.Verify(ctx, *token); err != nil {
		return reportAccountFailure(stderr, "Verification", err)
	}
	fmt.Fprintln(stdout, "Email verified. You can continue to character selection.")
	return ExitOK
}

func resendCommand(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher resend", flag.ContinueOnError)
	flags.SetOutput(stderr)
	authURL := flags.String("auth-url", defaultAuthURL, "auth/portal base URL")
	emailAddress := flags.String("email", "", "account email address")
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher resend --email <address> [--auth-url <url>]")
	}
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 || strings.TrimSpace(*emailAddress) == "" {
		fmt.Fprintln(stderr, "player-launcher: resend requires --email and accepts no positional arguments")
		flags.Usage()
		return ExitUsage
	}

	explicitAuth := flagWasSet(flags, "auth-url")
	_, resolvedURL, cleanup, err := startOfflineAuthIfNeeded(ctx, *authURL, explicitAuth, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}
	defer cleanup()

	client, err := auth.New(resolvedURL)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitUsage
	}

	result, err := client.Resend(ctx, *emailAddress)
	if err != nil {
		return reportAccountFailure(stderr, "Resend", err)
	}

	fmt.Fprintln(stdout, "Resend accepted.")
	if result.Delayed() {
		fmt.Fprintln(stdout, "Email: delayed. Try again later.")
		return ExitOK
	}
	fmt.Fprintln(stdout, "Email: sent. If that address belongs to an unverified account, a verification message is on its way.")
	return ExitOK
}

func forgotPasswordCommand(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher forgot-password", flag.ContinueOnError)
	flags.SetOutput(stderr)
	authURL := flags.String("auth-url", defaultAuthURL, "auth/portal base URL")
	emailAddress := flags.String("email", "", "account email address")
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher forgot-password --email <address> [--auth-url <url>]")
	}
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 || strings.TrimSpace(*emailAddress) == "" {
		fmt.Fprintln(stderr, "player-launcher: forgot-password requires --email and accepts no positional arguments")
		flags.Usage()
		return ExitUsage
	}

	explicitAuth := flagWasSet(flags, "auth-url")
	_, resolvedURL, cleanup, err := startOfflineAuthIfNeeded(ctx, *authURL, explicitAuth, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}
	defer cleanup()

	client, err := auth.New(resolvedURL)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitUsage
	}

	result, err := client.RequestPasswordReset(ctx, *emailAddress)
	if err != nil {
		return reportAccountFailure(stderr, "Password reset request", err)
	}

	fmt.Fprintln(stdout, "Password reset request accepted.")
	if strings.TrimSpace(result.Message) != "" {
		fmt.Fprintln(stdout, result.Message)
	} else {
		fmt.Fprintln(stdout, "If that address belongs to an account, a password-reset email is on its way.")
	}
	return ExitOK
}

func resetPasswordCommand(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher reset-password", flag.ContinueOnError)
	flags.SetOutput(stderr)
	authURL := flags.String("auth-url", defaultAuthURL, "auth/portal base URL")
	token := flags.String("token", "", "reset code from the email")
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher reset-password --token <reset-code> [--auth-url <url>]")
		fmt.Fprintln(stderr, "The new password is read from standard input and is never placed in arguments or logs.")
	}
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 || strings.TrimSpace(*token) == "" {
		fmt.Fprintln(stderr, "player-launcher: reset-password requires --token and accepts no positional arguments")
		flags.Usage()
		return ExitUsage
	}

	explicitAuth := flagWasSet(flags, "auth-url")
	_, resolvedURL, cleanup, err := startOfflineAuthIfNeeded(ctx, *authURL, explicitAuth, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}
	defer cleanup()

	client, err := auth.New(resolvedURL)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitUsage
	}

	plaintext, err := readSecret(stdin, stderr, "New password: ")
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitUsage
	}

	result, err := client.CompletePasswordReset(ctx, *token, plaintext)
	if err != nil {
		return reportAccountFailure(stderr, "Password reset", err)
	}

	fmt.Fprintln(stdout, "Password updated. Sign in with the new password.")
	if strings.TrimSpace(result.Message) != "" {
		fmt.Fprintln(stdout, result.Message)
	}
	return ExitOK
}

func loginCommand(ctx context.Context, args []string, options Options, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher login", flag.ContinueOnError)
	flags.SetOutput(stderr)
	authURL := flags.String("auth-url", defaultAuthURL, "auth/portal base URL")
	emailAddress := flags.String("email", "", "account email address")
	sessionFile := flags.String("session-file", "", "override the per-user session file")
	rememberPassword := flags.Bool("remember-password", false, "save the password in the operating-system credential store; off by default")
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher login --email <address> [--remember-password] [--auth-url <url>] [--session-file <path>]")
		fmt.Fprintln(stderr, "The password is read from standard input and is never placed in arguments, the session file, or logs.")
		fmt.Fprintln(stderr, "--remember-password is opt-in and stores the login only in the operating-system credential store.")
	}
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 || strings.TrimSpace(*emailAddress) == "" {
		fmt.Fprintln(stderr, "player-launcher: login requires --email and accepts no positional arguments")
		flags.Usage()
		return ExitUsage
	}

	explicitAuth := flagWasSet(flags, "auth-url")
	_, resolvedURL, cleanup, err := startOfflineAuthIfNeeded(ctx, *authURL, explicitAuth, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}
	defer cleanup()

	client, err := auth.New(resolvedURL)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitUsage
	}

	plaintext, err := readPassword(options.Stdin, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitUsage
	}

	result, err := client.Login(ctx, auth.LoginRequest{
		Email:    *emailAddress,
		Password: plaintext,
	})
	if err != nil {
		return reportLoginFailure(stderr, err)
	}

	path, err := resolveLoginSessionPath(*sessionFile, !explicitAuth)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}
	if err := session.Save(path, session.Session{
		Version:   session.Version,
		AuthURL:   resolvedURL,
		Token:     result.Token,
		ExpiresAt: result.ExpiresAt.Unix(),
		AccountID: result.AccountID,
		Email:     result.Email,
	}); err != nil {
		// Release the freshly created server session rather than leaving the
		// account online with no local token to log out with.
		_ = client.Logout(ctx, result.Token)
		fmt.Fprintf(stderr, "player-launcher: login succeeded but the session could not be saved: %v\n", err)
		return ExitError
	}

	fmt.Fprintln(stdout, "Login successful.")
	fmt.Fprintf(stdout, "Session expires at %s.\n", result.ExpiresAt.UTC().Format(time.RFC3339))

	if *rememberPassword && !explicitAuth {
		fmt.Fprintln(stdout, "Remembered passwords are only stored for online sign-in; offline login did not save one.")
		fmt.Fprintln(stdout, "The isolated offline session file is enough to start offline play.")
		return ExitOK
	}

	if *rememberPassword {
		email := result.Email
		if strings.TrimSpace(email) == "" {
			email = *emailAddress
		}
		if err := options.CredentialStore.Save(ctx, credential.Credential{
			Email:    email,
			AuthURL:  resolvedURL,
			Password: plaintext,
		}); err != nil {
			fmt.Fprintf(stderr, "player-launcher: login succeeded but the password was not remembered: %v\n", err)
			fmt.Fprintln(stderr, "Remembered passwords need the operating-system credential store. The saved session still works.")
		} else {
			fmt.Fprintln(stdout, "Remembered password saved in the operating-system credential store.")
		}
		return ExitOK
	}

	if !explicitAuth {
		fmt.Fprintln(stdout, "Offline login saved to the isolated offline session file.")
		return ExitOK
	}

	// Opting out is explicit: an online login without --remember-password
	// disables remembering, so remove any older saved credential.
	if err := forgetRememberedPassword(ctx, options.CredentialStore); err != nil {
		fmt.Fprintf(stderr, "player-launcher: login succeeded but the saved password could not be removed: %v\n", err)
	}
	fmt.Fprintln(stdout, "Remember password is off; the password was not stored.")
	return ExitOK
}

// forgetRememberedPassword removes a saved credential if one exists. A store
// that is unavailable or empty is a successful no-op: the caller did not ask to
// remember the password. Callers that expose the credential explicitly report
// store failures instead.
func forgetRememberedPassword(ctx context.Context, store credential.Store) error {
	_, err := store.Load(ctx)
	if errors.Is(err, credential.ErrNotFound) || errors.Is(err, credential.ErrUnavailable) {
		return nil
	}
	if err != nil && !errors.Is(err, credential.ErrInvalidRecord) {
		return err
	}
	// A malformed record is stale state: revoke it like any other entry.
	return store.Delete(ctx)
}

func credentialCommand(ctx context.Context, args []string, options Options, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher credential", flag.ContinueOnError)
	flags.SetOutput(stderr)
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher credential forget")
		fmt.Fprintln(stderr, "forget removes the remembered password from the operating-system credential store.")
	}
	if len(args) == 0 || args[0] != "forget" {
		fmt.Fprintln(stderr, "player-launcher: credential requires the forget action")
		flags.Usage()
		return ExitUsage
	}
	if err := flags.Parse(args[1:]); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 {
		fmt.Fprintln(stderr, "player-launcher: credential forget accepts no positional arguments")
		flags.Usage()
		return ExitUsage
	}
	if err := options.CredentialStore.Delete(ctx); err != nil {
		fmt.Fprintf(stderr, "player-launcher: could not forget the saved password: %v\n", err)
		return ExitError
	}
	fmt.Fprintln(stdout, "Saved password forgotten. Remember password remains off until the next --remember-password login.")
	return ExitOK
}

func logoutCommand(ctx context.Context, args []string, options Options, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher logout", flag.ContinueOnError)
	flags.SetOutput(stderr)
	sessionFile := flags.String("session-file", "", "override the per-user session file")
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher logout [--session-file <path>]")
		fmt.Fprintln(stderr, "Logout also forgets any remembered password.")
	}
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 {
		fmt.Fprintln(stderr, "player-launcher: logout accepts no positional arguments")
		flags.Usage()
		return ExitUsage
	}

	path, err := resolveLocalSessionPath(*sessionFile)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}
	saved, err := session.Load(path)
	if errors.Is(err, session.ErrNoSession) {
		if err := forgetRememberedPassword(ctx, options.CredentialStore); err != nil {
			fmt.Fprintf(stderr, "player-launcher: no session was saved, but the remembered password could not be removed: %v\n", err)
			return ExitError
		}
		fmt.Fprintln(stdout, "No saved session. Already logged out.")
		return ExitOK
	}
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}

	localAuth, err := ensureOfflineAuthForSession(ctx, saved.AuthURL, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}
	if localAuth != nil {
		defer localAuth.Close()
	}

	client, err := auth.New(saved.AuthURL)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: saved auth URL is invalid: %v\n", err)
		return ExitError
	}
	if err := client.Logout(ctx, saved.Token); err != nil {
		return reportAccountFailure(stderr, "Logout", err)
	}
	if err := session.Remove(path); err != nil {
		fmt.Fprintf(stderr, "player-launcher: session was revoked but the local file could not be removed: %v\n", err)
		return ExitError
	}
	if err := forgetRememberedPassword(ctx, options.CredentialStore); err != nil {
		fmt.Fprintf(stderr, "player-launcher: session was revoked, but the remembered password could not be removed: %v\n", err)
		return ExitError
	}

	fmt.Fprintln(stdout, "Logged out.")
	return ExitOK
}

func reportLoginFailure(w io.Writer, err error) int {
	var apiErr *auth.APIError
	if errors.As(err, &apiErr) {
		switch apiErr.Status {
		case "already_online":
			fmt.Fprintln(w, "Login failed: this account is already online. Log out from the other launcher or wait for that session to expire.")
			return ExitError
		case "invalid_credentials":
			fmt.Fprintln(w, "Login failed: email or password is incorrect.")
			return ExitError
		}
	}
	return reportAccountFailure(w, "Login", err)
}

func resolveSessionPath(override string) (string, error) {
	if path := strings.TrimSpace(override); path != "" {
		return path, nil
	}
	return session.DefaultPath()
}

func readPassword(stdin io.Reader, stderr io.Writer) (string, error) {
	return readSecret(stdin, stderr, "Password: ")
}

func readSecret(stdin io.Reader, stderr io.Writer, prompt string) (string, error) {
	if stdin == nil {
		stdin = os.Stdin
	}
	fmt.Fprint(stderr, prompt)

	line, err := bufio.NewReader(stdin).ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return "", fmt.Errorf("read password: %w", err)
	}
	line = strings.TrimSuffix(line, "\n")
	line = strings.TrimSuffix(line, "\r")
	if line == "" {
		return "", errors.New("password is required on standard input")
	}
	return line, nil
}

func reportAccountFailure(w io.Writer, operation string, err error) int {
	var apiErr *auth.APIError
	if errors.As(err, &apiErr) && apiErr.Status == "rate_limited" {
		if apiErr.RetryAfter > 0 {
			fmt.Fprintf(w, "%s rate limited: try again in %s.\n", operation, apiErr.RetryAfter)
		} else {
			fmt.Fprintf(w, "%s rate limited: %s\n", operation, apiErr.Message)
		}
		return ExitError
	}
	fmt.Fprintf(w, "%s failed: %v\n", operation, err)
	return ExitError
}
