package presenter

import (
	"context"
	"strings"
)

// ShowForgotPassword opens the reset request form, prefilled by the window from
// whatever the player already typed.
func (p *Presenter) ShowForgotPassword(email string) {
	p.showScreen(ScreenForgot, strings.TrimSpace(email))
}

// ShowReset opens code entry for a player who already has a reset code.
func (p *Presenter) ShowReset() { p.showScreen(ScreenReset, "") }

// RequestPasswordReset asks the service to email a single-use reset code. The
// notice is deliberately the same for known and unknown addresses.
func (p *Presenter) RequestPasswordReset(ctx context.Context, email string) error {
	email = strings.TrimSpace(email)
	if !plausibleEmail(email) {
		return p.fail("email", "Enter the email address of your account.")
	}
	if p.ports.RequestPasswordReset == nil {
		return p.fail("", "Password reset is not available in this build.")
	}
	if err := p.ports.RequestPasswordReset(ctx, email); err != nil {
		message, field := describeAccountError(opResetRequest, err)
		return p.failWith(err, field, message)
	}
	p.mu.Lock()
	p.screen = ScreenReset
	p.snapshot.PendingEmail = email
	p.snapshot.AccountError, p.snapshot.AccountErrorField = "", ""
	p.snapshot.Notice = "If that address belongs to an account, a reset code is on its way. The code works once and expires in one hour."
	p.mu.Unlock()
	return nil
}

// CompletePasswordReset sets a new password with the emailed code. The server
// revokes every session for the account, so the launcher drops its own saved
// session and, when it knows the address, signs in with the new password. When
// it cannot, it returns to sign-in with the address filled in.
func (p *Presenter) CompletePasswordReset(ctx context.Context, code, newPassword, confirm string) error {
	code = strings.TrimSpace(code)
	if code == "" {
		return p.fail("code", "Enter the reset code from the email.")
	}
	if field, message := checkNewPassword(newPassword, confirm); field != "" {
		return p.fail(field, message)
	}
	if p.ports.CompletePasswordReset == nil {
		return p.fail("", "Password reset is not available in this build.")
	}
	if err := p.ports.CompletePasswordReset(ctx, code, newPassword); err != nil {
		message, field := describeAccountError(opResetComplete, err)
		return p.failWith(err, field, message)
	}
	if p.ports.ClearSession != nil {
		_ = p.ports.ClearSession()
	}
	// The remembered password is the old one; drop it before any new sign-in
	// decides whether to remember the new one.
	p.forgetCredential(ctx)

	p.mu.Lock()
	email := p.snapshot.PendingEmail
	p.mu.Unlock()
	if email != "" && p.ports.Login != nil {
		if token, err := p.ports.Login(ctx, email, newPassword); err == nil && p.finishLogin(ctx, email, newPassword, token) == nil {
			return nil
		}
	}
	p.mu.Lock()
	p.screen = ScreenSignIn
	p.snapshot.AccountError, p.snapshot.AccountErrorField = "", ""
	p.snapshot.Notice = "Password updated. Sign in with the new password."
	p.mu.Unlock()
	return nil
}
