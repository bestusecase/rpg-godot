package presenter

import (
	"context"
	"errors"
	"net/http"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
)

// SetRememberPassword records the sign-in choice. It is off by default and only
// takes effect at the next successful sign-in.
func (p *Presenter) SetRememberPassword(remember bool) {
	p.mu.Lock()
	p.snapshot.RememberPassword = remember
	p.mu.Unlock()
}

// ForgetPassword deletes the remembered password and turns the choice off
// without signing the player out.
func (p *Presenter) ForgetPassword(ctx context.Context) error {
	if p.ports.DeleteCredential != nil {
		if err := p.ports.DeleteCredential(ctx); err != nil {
			p.mu.Lock()
			p.snapshot.Warning = "The remembered password could not be removed from the credential store."
			p.mu.Unlock()
			return err
		}
	}
	p.markCredential(false)
	return nil
}

// finishLogin completes a sign-in the player just performed and applies the
// remember choice: opt-in stores the password through the credential port, and
// leaving it off revokes anything stored earlier.
func (p *Presenter) finishLogin(ctx context.Context, email, password, token string) error {
	if err := p.completeSignIn(email, token); err != nil {
		return err
	}
	p.mu.Lock()
	remember := p.snapshot.RememberPassword
	p.mu.Unlock()
	if !remember {
		p.forgetCredential(ctx)
		return nil
	}
	if p.ports.SaveCredential == nil {
		p.warnNotRemembered()
		return nil
	}
	if err := p.ports.SaveCredential(ctx, email, password); err != nil {
		p.warnNotRemembered()
		return nil
	}
	p.markCredential(true)
	return nil
}

// warnNotRemembered keeps the sign-in and explains the missed opt-in. The store
// error is not shown: it can describe the record.
func (p *Presenter) warnNotRemembered() {
	p.mu.Lock()
	p.snapshot.PasswordRemembered = false
	p.snapshot.Warning = "Signed in, but your password could not be remembered: the operating-system credential store is unavailable."
	p.mu.Unlock()
}

// forgetCredential deletes the remembered password on a best-effort basis and
// clears the snapshot flags either way, because the player no longer wants it.
func (p *Presenter) forgetCredential(ctx context.Context) {
	if p.ports.DeleteCredential != nil {
		_ = p.ports.DeleteCredential(ctx)
	}
	p.markCredential(false)
}

func (p *Presenter) markCredential(remembered bool) {
	p.mu.Lock()
	p.snapshot.PasswordRemembered = remembered
	p.snapshot.RememberPassword = remembered
	p.mu.Unlock()
}

// restoreAccount brings back the saved session at startup. A usable session is
// restored at once and then checked with the service; an expired or rejected
// one is cleared, and the remembered password (if any) signs in again silently.
// Whatever cannot be restored lands on the sign-in screen with a message.
func (p *Presenter) restoreAccount(ctx context.Context) {
	state, email, token := SessionNone, "", ""
	if p.ports.LoadSession != nil {
		email, token, state = p.ports.LoadSession()
	}
	switch state {
	case SessionSaved:
		p.mu.Lock()
		p.token = token
		p.snapshot.SignedIn = true
		p.snapshot.AccountEmail = email
		p.mu.Unlock()
		if p.ports.ValidateSession != nil && isSessionRejected(p.ports.ValidateSession(ctx, token)) {
			p.dropSession()
			p.signInRemembered(ctx, "Your saved session was rejected. Sign in again.")
		}
	case SessionExpired:
		p.dropSession()
		p.signInRemembered(ctx, "Your session expired. Sign in again.")
	default:
		p.signInRemembered(ctx, "")
	}
}

// recoverRejectedSession handles a 401/403 from the service after startup, such
// as the game-token exchange.
func (p *Presenter) recoverRejectedSession(ctx context.Context) {
	p.dropSession()
	p.signInRemembered(ctx, "The server rejected your session. Sign in again.")
}

// dropSession forgets a dead session locally and returns to the sign-in screen.
func (p *Presenter) dropSession() {
	if p.ports.ClearSession != nil {
		_ = p.ports.ClearSession()
	}
	p.mu.Lock()
	p.token = ""
	p.snapshot.SignedIn = false
	p.snapshot.AccountEmail = ""
	p.snapshot.Playing = false
	p.screen = ScreenSignIn
	p.mu.Unlock()
	p.refreshGate()
}

// signInRemembered signs in with the opt-in remembered password. reason is
// shown on the sign-in screen when that does not succeed.
func (p *Presenter) signInRemembered(ctx context.Context, reason string) {
	notice := func(text string) {
		p.mu.Lock()
		p.snapshot.Notice = text
		p.mu.Unlock()
	}
	if p.ports.LoadCredential == nil {
		notice(reason)
		return
	}
	email, password, err := p.ports.LoadCredential(ctx)
	if err != nil || email == "" || password == "" {
		notice(reason)
		return
	}
	p.mu.Lock()
	p.snapshot.PendingEmail = email
	p.snapshot.RememberPassword = true
	p.snapshot.PasswordRemembered = true
	p.mu.Unlock()
	if p.ports.Login == nil {
		notice(reason)
		return
	}
	token, err := p.ports.Login(ctx, email, password)
	if err == nil {
		_ = p.completeSignIn(email, token)
		return
	}
	var apiErr *auth.APIError
	if errors.As(err, &apiErr) && apiErr.Status == "invalid_credentials" {
		p.forgetCredential(ctx)
		notice("Your remembered password is no longer accepted and was removed. Sign in again.")
		return
	}
	message, field := describeAccountError(opSignIn, err)
	_ = p.failWith(err, field, message)
	notice(reason)
}

// isSessionRejected reports an explicit service refusal of the session token.
func isSessionRejected(err error) bool {
	var apiErr *auth.APIError
	return errors.As(err, &apiErr) &&
		(apiErr.StatusCode == http.StatusUnauthorized || apiErr.StatusCode == http.StatusForbidden)
}
