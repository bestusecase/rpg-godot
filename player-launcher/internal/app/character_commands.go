package app

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"strings"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
)

// characterCommand dispatches the living-character menu. Every verb reuses the
// saved auth session and talks only to the auth/portal character endpoints.
func characterCommand(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		characterUsage(stderr)
		return ExitUsage
	}
	verb, rest := args[0], args[1:]
	switch verb {
	case "list":
		return characterListCommand(ctx, rest, stdout, stderr)
	case "create":
		return characterCreateCommand(ctx, rest, stdout, stderr)
	case "select":
		return characterSelectCommand(ctx, rest, stdout, stderr)
	case "delete":
		return characterDeleteCommand(ctx, rest, stdout, stderr)
	case "archive":
		return characterArchiveCommand(ctx, rest, stdout, stderr)
	default:
		fmt.Fprintf(stderr, "player-launcher: unknown character command %q\n", verb)
		characterUsage(stderr)
		return ExitUsage
	}
}

func characterUsage(w io.Writer) {
	fmt.Fprintln(w, `Usage:
  player-launcher character list [--session-file <path>]
  player-launcher character create --name <name> --body-color <colour> [--session-file <path>]
  player-launcher character select --id <character-id> [--session-file <path>]
  player-launcher character delete --id <character-id> --confirm-name <typed-name> [--session-file <path>]
  player-launcher character archive [--auth-url <url>] [--session-file <path>]

An account can own at most three living characters. Names are 3-16 characters
using letters, numbers, spaces, hyphens, and apostrophes. Deletion requires
typing the character name; the server checks it again.

The dead archive is public. Death permanently removes a character; the archive
shows only the character name and death time, newest first, capped at fifty.`)
}

func characterListCommand(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher character list", flag.ContinueOnError)
	flags.SetOutput(stderr)
	sessionFile := flags.String("session-file", "", "override the per-user session file")
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher character list [--session-file <path>]")
	}
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 {
		fmt.Fprintln(stderr, "player-launcher: character list accepts no positional arguments")
		flags.Usage()
		return ExitUsage
	}

	client, saved, cleanup, code := characterClient(ctx, *sessionFile, stderr)
	if code != ExitOK {
		return code
	}
	defer cleanup()
	list, err := client.ListCharacters(ctx, saved.Token)
	if err != nil {
		return reportCharacterFailure(stderr, "Character list", err)
	}

	if len(list.Characters) == 0 {
		fmt.Fprintln(stdout, "No living characters yet.")
		fmt.Fprintln(stdout, "Create one with: player-launcher character create --name <name> --body-color <#rrggbb>")
		return ExitOK
	}
	fmt.Fprintf(stdout, "Characters (%d/%d):\n", len(list.Characters), list.Limit)
	for _, value := range list.Characters {
		marker := " "
		if value.ID == list.SelectedID {
			marker = "*"
		}
		fmt.Fprintf(stdout, " %s %d  %s  %s\n", marker, value.ID, value.Name, value.BodyColor)
	}
	fmt.Fprintln(stdout, "(* marks the selected character)")
	return ExitOK
}

func characterCreateCommand(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher character create", flag.ContinueOnError)
	flags.SetOutput(stderr)
	sessionFile := flags.String("session-file", "", "override the per-user session file")
	name := flags.String("name", "", "character display name")
	bodyColor := flags.String("body-color", "", "body colour such as #8b7355 or blue")
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher character create --name <name> --body-color <colour> [--session-file <path>]")
	}
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 || !nonBlank(*name) || !nonBlank(*bodyColor) {
		fmt.Fprintln(stderr, "player-launcher: character create requires --name and --body-color and accepts no positional arguments")
		flags.Usage()
		return ExitUsage
	}

	client, saved, cleanup, code := characterClient(ctx, *sessionFile, stderr)
	if code != ExitOK {
		return code
	}
	defer cleanup()
	created, err := client.CreateCharacter(ctx, saved.Token, *name, *bodyColor)
	if err != nil {
		return reportCharacterFailure(stderr, "Character creation", err)
	}

	fmt.Fprintf(stdout, "Created character %s (%s).\n", created.Name, created.BodyColor)
	return ExitOK
}

func characterSelectCommand(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher character select", flag.ContinueOnError)
	flags.SetOutput(stderr)
	sessionFile := flags.String("session-file", "", "override the per-user session file")
	characterID := flags.Int64("id", 0, "character id from the roster list")
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher character select --id <character-id> [--session-file <path>]")
	}
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 || *characterID <= 0 {
		fmt.Fprintln(stderr, "player-launcher: character select requires --id and accepts no positional arguments")
		flags.Usage()
		return ExitUsage
	}

	client, saved, cleanup, code := characterClient(ctx, *sessionFile, stderr)
	if code != ExitOK {
		return code
	}
	defer cleanup()
	selected, err := client.SelectCharacter(ctx, saved.Token, *characterID)
	if err != nil {
		return reportCharacterFailure(stderr, "Character selection", err)
	}

	fmt.Fprintf(stdout, "Selected character %s.\n", selected.Name)
	return ExitOK
}

func characterDeleteCommand(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher character delete", flag.ContinueOnError)
	flags.SetOutput(stderr)
	sessionFile := flags.String("session-file", "", "override the per-user session file")
	characterID := flags.Int64("id", 0, "character id from the roster list")
	confirmName := flags.String("confirm-name", "", "type the character name to confirm deletion")
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher character delete --id <character-id> --confirm-name <typed-name> [--session-file <path>]")
		fmt.Fprintln(stderr, "The name is checked by the server. Deleting a character frees its slot but does not add it to the dead archive.")
	}
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 || *characterID <= 0 || !nonBlank(*confirmName) {
		fmt.Fprintln(stderr, "player-launcher: character delete requires --id and --confirm-name and accepts no positional arguments")
		flags.Usage()
		return ExitUsage
	}

	client, saved, cleanup, code := characterClient(ctx, *sessionFile, stderr)
	if code != ExitOK {
		return code
	}
	defer cleanup()
	result, err := client.DeleteCharacter(ctx, saved.Token, *characterID, *confirmName)
	if err != nil {
		return reportCharacterFailure(stderr, "Character deletion", err)
	}

	fmt.Fprintf(stdout, "Deleted character %s. The slot is free for a new character.\n", result.Name)
	return ExitOK
}

// characterArchiveCommand renders the public dead archive. It works without a
// saved session because the archive is public; a saved session only supplies
// the auth URL the player already uses.
func characterArchiveCommand(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher character archive", flag.ContinueOnError)
	flags.SetOutput(stderr)
	sessionFile := flags.String("session-file", "", "override the per-user session file")
	authURL := flags.String("auth-url", "", "auth/portal base URL")
	flags.Usage = func() {
		fmt.Fprintln(stderr, "Usage: player-launcher character archive [--auth-url <url>] [--session-file <path>]")
		fmt.Fprintln(stderr, "The public archive shows only character names and death times.")
	}
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 {
		fmt.Fprintln(stderr, "player-launcher: character archive accepts no positional arguments")
		flags.Usage()
		return ExitUsage
	}

	baseURL := strings.TrimSpace(*authURL)
	if baseURL == "" {
		path, err := resolveLocalSessionPath(*sessionFile)
		if err != nil {
			fmt.Fprintf(stderr, "player-launcher: %v\n", err)
			return ExitError
		}
		saved, err := session.Load(path)
		switch {
		case err == nil:
			baseURL = saved.AuthURL
		case errors.Is(err, session.ErrNoSession):
			baseURL = defaultAuthURL
		default:
			fmt.Fprintf(stderr, "player-launcher: %v\n", err)
			return ExitError
		}
	}

	localAuth, err := ensureOfflineAuthForSession(ctx, baseURL, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}
	if localAuth != nil {
		defer localAuth.Close()
	}

	client, err := auth.New(baseURL)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: auth URL is invalid: %v\n", err)
		return ExitError
	}
	archive, err := client.Archive(ctx)
	if err != nil {
		return reportAccountFailure(stderr, "Dead archive", err)
	}
	if len(archive) == 0 {
		fmt.Fprintln(stdout, "The dead archive is empty.")
		return ExitOK
	}
	fmt.Fprintf(stdout, "Dead archive (%d):\n", len(archive))
	for _, value := range archive {
		fmt.Fprintf(
			stdout,
			"  %s  %s\n",
			value.Name,
			value.DiedAt.UTC().Format("2006-01-02 15:04:05 UTC"),
		)
	}
	fmt.Fprintln(stdout, "Only names and death times are public. The archive keeps the newest fifty records.")
	return ExitOK
}

func characterClient(ctx context.Context, sessionFile string, stderr io.Writer) (*auth.Client, session.Session, func(), int) {
	path, err := resolveLocalSessionPath(sessionFile)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return nil, session.Session{}, func() {}, ExitError
	}
	saved, err := session.Load(path)
	if errors.Is(err, session.ErrNoSession) {
		fmt.Fprintln(stderr, "player-launcher: no saved session; log in first with: player-launcher login --email <address>")
		return nil, session.Session{}, func() {}, ExitError
	}
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return nil, session.Session{}, func() {}, ExitError
	}
	localAuth, err := ensureOfflineAuthForSession(ctx, saved.AuthURL, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return nil, session.Session{}, func() {}, ExitError
	}
	cleanup := func() {
		if localAuth != nil {
			_ = localAuth.Close()
		}
	}
	client, err := auth.New(saved.AuthURL)
	if err != nil {
		cleanup()
		fmt.Fprintf(stderr, "player-launcher: saved auth URL is invalid: %v\n", err)
		return nil, session.Session{}, func() {}, ExitError
	}
	return client, saved, cleanup, ExitOK
}

// reportCharacterFailure maps the service's stable character statuses to plain
// launcher messages, then falls back to the shared account failure reporter for
// rate limits and transport errors.
func reportCharacterFailure(w io.Writer, operation string, err error) int {
	var apiErr *auth.APIError
	if errors.As(err, &apiErr) {
		switch apiErr.Status {
		case "invalid_character_name":
			fmt.Fprintln(w, "Character name is invalid: use 3-16 letters, numbers, spaces, hyphens, or apostrophes.")
			return ExitError
		case "invalid_body_color":
			fmt.Fprintln(w, "Body colour is invalid: use a hex colour such as #8b7355 or a colour name such as blue.")
			return ExitError
		case "duplicate_character_name":
			fmt.Fprintln(w, "A character with that name already exists. Names are unique, ignoring case.")
			return ExitError
		case "character_limit":
			fmt.Fprintln(w, "This account already has three living characters. Delete one before creating another.")
			return ExitError
		case "name_mismatch":
			fmt.Fprintln(w, "Deletion failed: the typed name does not match the character. Type the full name to confirm.")
			return ExitError
		case "character_not_found":
			fmt.Fprintln(w, "Character not found. Run: player-launcher character list")
			return ExitError
		case "invalid_session":
			fmt.Fprintln(w, "Session is invalid or expired. Log in again with: player-launcher login --email <address>")
			return ExitError
		}
	}
	return reportAccountFailure(w, operation, err)
}

func nonBlank(value string) bool {
	return strings.TrimSpace(value) != ""
}
