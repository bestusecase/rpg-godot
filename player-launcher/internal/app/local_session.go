package app

import (
	"context"
	"errors"
	"flag"
	"io"
	"os"
	"strings"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/offline"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
)

// flagWasSet reports whether the caller supplied a flag explicitly. Account
// commands use the local offline stack only when --auth-url was omitted; an
// explicit URL always wins and never starts a process.
func flagWasSet(flags *flag.FlagSet, name string) bool {
	set := false
	flags.Visit(func(value *flag.Flag) {
		if value.Name == name {
			set = true
		}
	})
	return set
}

// startOfflineAuthIfNeeded starts the isolated local auth/portal service for a
// command that uses the default offline endpoint. It returns a no-op cleanup
// for an explicit online URL.
func startOfflineAuthIfNeeded(
	ctx context.Context,
	authURL string,
	explicit bool,
	log io.Writer,
) (*offline.AuthService, string, func(), error) {
	if explicit {
		return nil, authURL, func() {}, nil
	}
	service, err := offline.EnsureAuth(ctx, offline.Config{
		Stdout: io.Discard,
		Stderr: log,
		Log:    log,
	})
	if err != nil {
		return nil, "", func() {}, err
	}
	return service, service.URL(), func() { _ = service.Close() }, nil
}

// ensureOfflineAuthForSession starts the local service when a saved session
// points at the canonical offline endpoint. A public online URL is left alone.
func ensureOfflineAuthForSession(
	ctx context.Context,
	authURL string,
	log io.Writer,
) (*offline.AuthService, error) {
	if strings.TrimRight(strings.TrimSpace(authURL), "/") != offline.DefaultAuthURL() {
		return nil, nil
	}
	return offline.EnsureAuth(ctx, offline.Config{
		Stdout: io.Discard,
		Stderr: log,
		Log:    log,
	})
}

// resolveLocalSessionPath is used by read-side commands (logout and the
// character menu). An explicit path always wins. Otherwise the online session
// is preferred when it exists, and the isolated offline session is the
// fallback, so a local-only player can manage the roster without knowing the
// private directory.
func resolveLocalSessionPath(override string) (string, error) {
	if path := strings.TrimSpace(override); path != "" {
		return path, nil
	}
	onlinePath, err := session.DefaultPath()
	if err != nil {
		return "", err
	}
	if _, err := os.Stat(onlinePath); err == nil {
		return onlinePath, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return "", err
	}
	offlinePath, err := offline.DefaultSessionFile()
	if err != nil {
		return "", err
	}
	if _, err := os.Stat(offlinePath); err == nil {
		return offlinePath, nil
	}
	return onlinePath, nil
}

// resolveLoginSessionPath selects the private session file that matches the
// login target. Offline login never overwrites the public online session.
func resolveLoginSessionPath(override string, offlineLogin bool) (string, error) {
	if path := strings.TrimSpace(override); path != "" {
		return path, nil
	}
	if offlineLogin {
		return offline.DefaultSessionFile()
	}
	return session.DefaultPath()
}
