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

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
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

	client, err := auth.New(*authURL)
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
		fmt.Fprintf(stdout, "Retry later with: player-launcher resend --auth-url %s --email %s\n",
			*authURL, *emailAddress)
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

	client, err := auth.New(*authURL)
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

	client, err := auth.New(*authURL)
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

func readPassword(stdin io.Reader, stderr io.Writer) (string, error) {
	if stdin == nil {
		stdin = os.Stdin
	}
	fmt.Fprint(stderr, "Password: ")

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
