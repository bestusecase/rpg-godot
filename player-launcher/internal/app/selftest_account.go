package app

import (
	"context"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/presenter"
)

// selfTestAccountFlow drives the window's presenter through the account states
// with in-memory ports, so a headless host proves the flow without a display,
// a network, or a real account service.
func selfTestAccountFlow(check func(name string, passed bool)) {
	ctx := context.Background()
	var loginErr, registerErr, resetErr error
	delayed := false
	newPresenter := func() *presenter.Presenter {
		return presenter.New(presenter.Ports{
			Register:              func(context.Context, string, string, string) (bool, error) { return delayed, registerErr },
			VerifyEmail:           func(context.Context, string) error { return nil },
			ResendVerification:    func(context.Context, string) (bool, error) { return false, nil },
			RequestPasswordReset:  func(context.Context, string) error { return nil },
			CompletePasswordReset: func(context.Context, string, string) error { return resetErr },
			Login: func(context.Context, string, string) (string, error) {
				if loginErr != nil {
					return "", loginErr
				}
				return "self-test-session", nil
			},
		})
	}

	p := newPresenter()
	p.ShowSignUp()
	signUpErr := p.SignUp(ctx, "player@example.test", "correct horse", "correct horse", "INVITE")
	check("account sign-up moves to email verification",
		signUpErr == nil && p.Snapshot().Screen == presenter.ScreenVerify)
	check("account verification by code returns to sign-in",
		p.VerifyCode(ctx, "123456") == nil && p.Snapshot().Screen == presenter.ScreenSignIn)

	p = newPresenter()
	p.ShowSignUp()
	_ = p.SignUp(ctx, "player@example.test", "correct horse", "different", "INVITE")
	check("account sign-up shows a mismatched password inline",
		p.Snapshot().AccountErrorField == "confirm" && p.Snapshot().Screen == presenter.ScreenSignUp)

	delayed = true
	p = newPresenter()
	p.ShowSignUp()
	_ = p.SignUp(ctx, "player@example.test", "correct horse", "correct horse", "INVITE")
	check("account delayed email tells the player to resend",
		strings.Contains(p.Snapshot().Notice, "Resend"))
	delayed = false

	p = newPresenter()
	p.ShowSignUp()
	registerErr = &auth.APIError{StatusCode: 403, Status: "rejected", Message: "invalid join code"}
	_ = p.SignUp(ctx, "player@example.test", "correct horse", "correct horse", "WRONG")
	check("account join-code rejection appears inline",
		p.Snapshot().AccountErrorField == "join_code")

	loginErr = &auth.APIError{StatusCode: 409, Status: "already_online"}
	p = newPresenter()
	_ = p.SignIn(ctx, "player@example.test", "correct horse")
	check("account already-online appears inline",
		strings.Contains(p.Snapshot().AccountError, "already signed in"))

	loginErr = &auth.APIError{StatusCode: 429, Status: "rate_limited", RetryAfter: 30 * time.Second}
	p = newPresenter()
	_ = p.SignIn(ctx, "player@example.test", "correct horse")
	check("account rate limit appears inline",
		strings.Contains(p.Snapshot().AccountError, "30 seconds"))

	loginErr = nil
	p = newPresenter()
	check("account sign-in reaches the signed-in screen",
		p.SignIn(ctx, "player@example.test", "correct horse") == nil &&
			p.Snapshot().Screen == presenter.ScreenMain)

	p = newPresenter()
	p.ShowForgotPassword("")
	requestErr := p.RequestPasswordReset(ctx, "player@example.test")
	check("account forgot password moves to reset-code entry",
		requestErr == nil && p.Snapshot().Screen == presenter.ScreenReset)
	check("account reset with the code signs the player in",
		p.CompletePasswordReset(ctx, "654321", "brand new pass", "brand new pass") == nil &&
			p.Snapshot().Screen == presenter.ScreenMain)

	resetErr = &auth.APIError{StatusCode: 400, Status: "rejected", Message: "password reset code is invalid or expired"}
	p = newPresenter()
	p.ShowReset()
	_ = p.CompletePasswordReset(ctx, "000000", "brand new pass", "brand new pass")
	check("account invalid reset code appears inline",
		p.Snapshot().AccountErrorField == "code" && p.Snapshot().Screen == presenter.ScreenReset)
}
