package app

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential"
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
// short-lived game token, and returns the private descriptor options. When the
// saved session is missing or unusable it falls back to an opt-in remembered
// password. The token and password are never placed in argv or the child
// environment.
func onlineHandoffOptions(ctx context.Context, sessionFile string, store credential.Store) (handoff.Options, error) {
	path, err := resolveSessionPath(sessionFile)
	if err != nil {
		return handoff.Options{}, err
	}

	saved, err := session.Load(path)
	if errors.Is(err, session.ErrNoSession) {
		return loginFromCredential(ctx, path, store, "no saved session")
	}
	if errors.Is(err, session.ErrInvalidSessionFile) {
		// A malformed saved session can never become valid. Clear it so the
		// next login starts from a clean state instead of failing forever.
		_ = session.Remove(path)
		return loginFromCredential(ctx, path, store, "the saved session file was invalid and has been cleared")
	}
	if err != nil {
		return handoff.Options{}, fmt.Errorf("saved session is unreadable: %w", err)
	}
	if saved.Expired(time.Now()) {
		expiredAt := time.Unix(saved.ExpiresAt, 0).UTC().Format(time.RFC3339)
		_ = session.Remove(path)
		return loginFromCredential(ctx, path, store,
			fmt.Sprintf("saved session expired at %s and has been cleared", expiredAt))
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
			return loginFromCredential(ctx, path, store, "saved session is no longer valid"+cleared)
		}
		return handoff.Options{}, fmt.Errorf("obtain game token: %w", err)
	}

	return handoff.Options{
		GameToken:          gameToken.Token,
		GameTokenExpiresAt: gameToken.ExpiresAt,
	}, nil
}

// loginFromCredential signs in with the opt-in remembered password when the
// saved session cannot be used. An invalid saved password is removed and
// answered with a clear login prompt, so a launch never hangs on stale
// credentials.
func loginFromCredential(ctx context.Context, path string, store credential.Store, reason string) (handoff.Options, error) {
	prompt := reason + `; run "player-launcher login --email <address> --remember-password" to sign in again`

	stored, err := store.Load(ctx)
	if errors.Is(err, credential.ErrNotFound) {
		return handoff.Options{}, &loginRequiredError{reason: prompt}
	}
	if errors.Is(err, credential.ErrUnavailable) {
		return handoff.Options{}, &loginRequiredError{
			reason: reason + "; remembered passwords are unavailable on this machine; run login again (" + err.Error() + ")",
		}
	}
	if errors.Is(err, credential.ErrInvalidRecord) {
		cleared := removeCredential(ctx, store)
		return handoff.Options{}, &loginRequiredError{
			reason: reason + "; the remembered password record was invalid" + cleared + `; run "player-launcher login --email <address>" again`,
		}
	}
	if err != nil {
		return handoff.Options{}, &loginRequiredError{
			reason: reason + "; the remembered password could not be read; run login again",
		}
	}

	client, err := auth.New(stored.AuthURL)
	if err != nil {
		cleared := removeCredential(ctx, store)
		return handoff.Options{}, &loginRequiredError{
			reason: reason + "; the remembered password record was invalid" + cleared + `; run "player-launcher login --email <address>" again`,
		}
	}

	result, err := client.Login(ctx, auth.LoginRequest{Email: stored.Email, Password: stored.Password})
	if err != nil {
		var apiErr *auth.APIError
		if errors.As(err, &apiErr) && apiErr.Status == "invalid_credentials" {
			cleared := removeCredential(ctx, store)
			return handoff.Options{}, &loginRequiredError{
				reason: reason + "; the remembered password is no longer valid" + cleared + `; run "player-launcher login --email <address>" again`,
			}
		}
		return handoff.Options{}, fmt.Errorf("sign in with the remembered password: %w", err)
	}

	if err := session.Save(path, session.Session{
		Version:   session.Version,
		AuthURL:   stored.AuthURL,
		Token:     result.Token,
		ExpiresAt: result.ExpiresAt.Unix(),
		AccountID: result.AccountID,
		Email:     result.Email,
	}); err != nil {
		// Release the freshly created server session rather than leaving the
		// account online with no local token to log out with.
		_ = client.Logout(ctx, result.Token)
		return handoff.Options{}, fmt.Errorf("remembered password sign-in succeeded but the session could not be saved: %w", err)
	}

	gameToken, err := client.GameToken(ctx, result.Token)
	if err != nil {
		return handoff.Options{}, fmt.Errorf("obtain game token: %w", err)
	}
	return handoff.Options{
		GameToken:          gameToken.Token,
		GameTokenExpiresAt: gameToken.ExpiresAt,
	}, nil
}

// removeCredential clears a stale saved password and returns text describing
// the outcome for a login prompt. The error itself is never included because it
// could contain store details; the caller only needs to know whether the entry
// is gone.
func removeCredential(ctx context.Context, store credential.Store) string {
	if err := store.Delete(ctx); err != nil {
		return " but could not be removed from the credential store"
	}
	return " and has been removed"
}
