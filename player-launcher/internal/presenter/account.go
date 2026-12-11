package presenter

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
)

// Screen is the account screen the window renders while signed out.
type Screen string

const (
	ScreenSignIn Screen = "sign-in"
	ScreenSignUp Screen = "sign-up"
	// ScreenVerify waits for the emailed code or the verification link.
	ScreenVerify Screen = "verify"
	// ScreenForgot asks for the address to send a reset code to.
	ScreenForgot Screen = "forgot-password"
	// ScreenReset takes the emailed reset code and the new password.
	ScreenReset Screen = "reset-password"
	// ScreenMain is the signed-in screen (update state and Play).
	ScreenMain Screen = "main"
)

// minPasswordLength mirrors the auth service so an obviously short password is
// refused inline without a round trip. The service stays authoritative.
const minPasswordLength = 8

type accountOperation int

const (
	opSignIn accountOperation = iota
	opSignUp
	opVerify
	opResend
	opResetRequest
	opResetComplete
)

// ShowSignUp opens the sign-up form.
func (p *Presenter) ShowSignUp() { p.showScreen(ScreenSignUp, "") }

// ShowSignIn returns to the sign-in form.
func (p *Presenter) ShowSignIn() { p.showScreen(ScreenSignIn, "") }

// ShowVerify opens verification for an address that registered earlier, such
// as when sign-in reports an unverified account.
func (p *Presenter) ShowVerify(email string) {
	email = strings.TrimSpace(email)
	p.mu.Lock()
	known := p.snapshot.PendingEmail
	p.mu.Unlock()
	if email == "" && known == "" {
		_ = p.fail("email", "Enter your email address first, then choose Verify email.")
		return
	}
	p.showScreen(ScreenVerify, email)
}

func (p *Presenter) showScreen(screen Screen, verifyEmail string) {
	p.mu.Lock()
	p.screen = screen
	if verifyEmail != "" {
		p.snapshot.PendingEmail = verifyEmail
	}
	p.snapshot.AccountError, p.snapshot.AccountErrorField, p.snapshot.Notice = "", "", ""
	p.mu.Unlock()
}

// SignUp validates the form, registers the account with the invitation code, and
// moves to verification. The password and confirmation are never retained.
func (p *Presenter) SignUp(ctx context.Context, email, password, confirm, joinCode string) error {
	email = strings.TrimSpace(email)
	if !plausibleEmail(email) {
		return p.fail("email", "Enter a valid email address.")
	}
	if field, message := checkNewPassword(password, confirm); field != "" {
		return p.fail(field, message)
	}
	if strings.TrimSpace(joinCode) == "" {
		return p.fail("join_code", "Enter the invitation code you were given.")
	}
	if p.ports.Register == nil {
		return p.fail("", "Account creation is not available in this build.")
	}
	delayed, err := p.ports.Register(ctx, email, password, strings.TrimSpace(joinCode))
	if err != nil {
		message, field := describeAccountError(opSignUp, err)
		return p.failWith(err, field, message)
	}
	p.mu.Lock()
	p.screen = ScreenVerify
	p.snapshot.PendingEmail = email
	p.snapshot.AccountError, p.snapshot.AccountErrorField = "", ""
	p.snapshot.Notice = emailNotice(email, delayed, true)
	p.mu.Unlock()
	return nil
}

// VerifyCode consumes the emailed code and returns to sign-in with the address
// prefilled.
func (p *Presenter) VerifyCode(ctx context.Context, code string) error {
	code = strings.TrimSpace(code)
	if code == "" {
		return p.fail("code", "Enter the verification code from the email.")
	}
	if p.ports.VerifyEmail == nil {
		return p.fail("", "Email verification is not available in this build.")
	}
	if err := p.ports.VerifyEmail(ctx, code); err != nil {
		message, field := describeAccountError(opVerify, err)
		return p.failWith(err, field, message)
	}
	p.mu.Lock()
	p.screen = ScreenSignIn
	p.snapshot.AccountError, p.snapshot.AccountErrorField = "", ""
	p.snapshot.Notice = "Email verified. Sign in to continue."
	p.mu.Unlock()
	return nil
}

// ConfirmLinkVerified is the second half of verify-by-link: the player clicked
// the link in the email and now confirms in the launcher. Signing in with the
// address and password they just chose proves the account is verified.
func (p *Presenter) ConfirmLinkVerified(ctx context.Context, password string) error {
	p.mu.Lock()
	email := p.snapshot.PendingEmail
	p.mu.Unlock()
	if email == "" {
		return p.fail("", "There is no account waiting for verification.")
	}
	if p.ports.Login == nil {
		return p.fail("", "Sign-in is not available in this build.")
	}
	token, err := p.ports.Login(ctx, email, password)
	if err != nil {
		var apiErr *auth.APIError
		if errors.As(err, &apiErr) && apiErr.Status == "invalid_credentials" {
			return p.failWith(err, "password", "Your email is not verified yet, or the password is wrong. Open the link in the email, or enter the code, then try again.")
		}
		message, field := describeAccountError(opSignIn, err)
		return p.failWith(err, field, message)
	}
	return p.finishLogin(ctx, email, password, token)
}

// ResendVerification asks for a fresh verification email for the pending
// address.
func (p *Presenter) ResendVerification(ctx context.Context) error {
	p.mu.Lock()
	email := p.snapshot.PendingEmail
	p.mu.Unlock()
	if email == "" {
		return p.fail("", "There is no account waiting for verification.")
	}
	if p.ports.ResendVerification == nil {
		return p.fail("", "Resending is not available in this build.")
	}
	delayed, err := p.ports.ResendVerification(ctx, email)
	if err != nil {
		message, field := describeAccountError(opResend, err)
		return p.failWith(err, field, message)
	}
	p.mu.Lock()
	p.snapshot.AccountError, p.snapshot.AccountErrorField = "", ""
	p.snapshot.Notice = emailNotice(email, delayed, false)
	p.mu.Unlock()
	return nil
}

func emailNotice(email string, delayed, registered bool) string {
	switch {
	case delayed && registered:
		return "Your account is created, but the verification email is delayed. Wait a few minutes, then choose Resend; do not register again."
	case delayed:
		return "The verification email is delayed. Wait a few minutes and try Resend again."
	case registered:
		return fmt.Sprintf("We sent a verification email to %s. Enter the code, or click the link in the email and then choose Continue.", email)
	default:
		return fmt.Sprintf("A new verification email is on its way to %s. Only the newest code works.", email)
	}
}

// checkNewPassword validates a chosen password and its confirmation locally. It
// returns the offending field, or "" when both are acceptable.
func checkNewPassword(password, confirm string) (field, message string) {
	if utf8.RuneCountInString(password) < minPasswordLength {
		return "password", fmt.Sprintf("Choose a password of at least %d characters.", minPasswordLength)
	}
	if password != confirm {
		return "confirm", "The two passwords do not match."
	}
	return "", ""
}

func plausibleEmail(email string) bool {
	at := strings.Index(email, "@")
	return at > 0 && at < len(email)-1 && !strings.ContainsAny(email, " \t")
}

// describeAccountError turns a port error into plain language and the input it
// belongs to. It never includes request input, so a password cannot leak.
func describeAccountError(op accountOperation, err error) (message, field string) {
	if errors.Is(err, ErrNoEndpoints) {
		return "The launcher has not verified the server address yet. Wait for the update check to finish, or choose Retry.", ""
	}
	var apiErr *auth.APIError
	if !errors.As(err, &apiErr) {
		return "Cannot reach the server. Check your internet connection and try again.", ""
	}
	switch apiErr.Status {
	case "rate_limited":
		return "Too many attempts. Try again in " + waitText(apiErr.RetryAfter) + ".", ""
	case "already_online":
		return "This account is already signed in somewhere else. Log out there, or wait for that session to expire.", ""
	case "invalid_credentials":
		return "Email or password is incorrect. If you just created this account, verify your email first.", ""
	case "invalid_session":
		return "Your session has expired. Sign in again.", ""
	case "rejected":
		return describeRejection(op, apiErr.Message)
	}
	if apiErr.StatusCode >= 500 {
		return "The server had a problem. Try again in a moment.", ""
	}
	return "The request was refused. Try again, and contact the server operator if it keeps failing.", ""
}

func describeRejection(op accountOperation, serviceMessage string) (message, field string) {
	lower := strings.ToLower(serviceMessage)
	switch {
	case strings.Contains(lower, "reset code"):
		return "That reset code is invalid or has expired. Request a new one from Forgot password.", "code"
	case strings.Contains(lower, "join code"):
		return "That invitation code was not accepted. Check it and try again.", "join_code"
	case strings.Contains(lower, "email"):
		return "That email address is not valid.", "email"
	case strings.Contains(lower, "password"):
		return "That password is not acceptable: " + serviceMessage + ".", "password"
	case strings.Contains(lower, "verification code"):
		return "That verification code is invalid or has expired. Choose Resend for a new one.", "code"
	}
	if op == opResetComplete {
		return "That reset code is invalid or has expired. Request a new one from Forgot password.", "code"
	}
	if op == opVerify {
		return "That verification code is invalid or has expired. Choose Resend for a new one.", "code"
	}
	return "The server did not accept that. Check what you entered and try again.", ""
}

func waitText(wait time.Duration) string {
	if wait <= 0 {
		return "a little while"
	}
	seconds := int((wait + time.Second - 1) / time.Second)
	if seconds < 60 {
		return fmt.Sprintf("%d seconds", seconds)
	}
	minutes := (seconds + 59) / 60
	if minutes == 1 {
		return "1 minute"
	}
	return fmt.Sprintf("%d minutes", minutes)
}
