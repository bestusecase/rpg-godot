package app

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/handoff"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
)

type loginRequiredError struct {
	reason string
}

func (e *loginRequiredError) Error() string {
	return "login required: " + e.reason
}

// onlineHandoffOptions loads the saved session, exchanges it for a fresh
// short-lived game token, and returns the private descriptor options. The token
// is never placed in argv or the child environment.
func onlineHandoffOptions(ctx context.Context, sessionFile string) (handoff.Options, error) {
	path, err := resolveSessionPath(sessionFile)
	if err != nil {
		return handoff.Options{}, err
	}

	saved, err := session.Load(path)
	if errors.Is(err, session.ErrNoSession) {
		return handoff.Options{}, &loginRequiredError{
			reason: `no saved session; run "player-launcher login --email <address>" first`,
		}
	}
	if errors.Is(err, session.ErrInvalidSessionFile) {
		// A malformed saved session can never become valid. Clear it so the
		// next login starts from a clean state instead of failing forever.
		_ = session.Remove(path)
		return handoff.Options{}, &loginRequiredError{
			reason: `the saved session file was invalid and has been cleared; run "player-launcher login --email <address>"`,
		}
	}
	if err != nil {
		return handoff.Options{}, fmt.Errorf("saved session is unreadable: %w", err)
	}
	if saved.Expired(time.Now()) {
		expiredAt := time.Unix(saved.ExpiresAt, 0).UTC().Format(time.RFC3339)
		_ = session.Remove(path)
		return handoff.Options{}, &loginRequiredError{
			reason: fmt.Sprintf("saved session expired at %s and has been cleared; run login again", expiredAt),
		}
	}

	client, err := auth.New(saved.AuthURL)
	if err != nil {
		return handoff.Options{}, fmt.Errorf("saved auth URL is invalid: %w", err)
	}
	gameToken, err := client.GameToken(ctx, saved.Token)
	if err != nil {
		var apiErr *auth.APIError
		if errors.As(err, &apiErr) &&
			(apiErr.StatusCode == http.StatusUnauthorized || apiErr.StatusCode == http.StatusForbidden) {
			// The server rejected the saved token: log the player out locally
			// and ask them to sign in again rather than retrying it forever.
			cleared := ""
			if removeErr := session.Remove(path); removeErr == nil {
				cleared = " and has been cleared"
			}
			return handoff.Options{}, &loginRequiredError{
				reason: "saved session is no longer valid" + cleared + `; run "player-launcher login --email <address>"`,
			}
		}
		return handoff.Options{}, fmt.Errorf("obtain game token: %w", err)
	}

	return handoff.Options{
		GameToken:          gameToken.Token,
		GameTokenExpiresAt: gameToken.ExpiresAt,
	}, nil
}
