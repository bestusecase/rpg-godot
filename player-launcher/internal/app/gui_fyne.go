//go:build fyne

package app

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"time"

	"fyne.io/fyne/v2"
	"fyne.io/fyne/v2/app"
	"fyne.io/fyne/v2/container"
	"fyne.io/fyne/v2/dialog"
	"fyne.io/fyne/v2/widget"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/presenter"
	linuxpkg "github.com/bestusecase/rpg-godot/player-launcher/packaging/linux"
)

// guiCommand opens the native launcher window. It is a thin Fyne view over the
// GUI-independent presenter; every state transition and gate lives in the
// presenter and its fake-port tests.
func guiCommand(ctx context.Context, args []string, options Options, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher gui", flag.ContinueOnError)
	flags.SetOutput(stderr)
	sessionFile := flags.String("session-file", "", "override the per-user session file")
	releaseURL := flags.String("release-url", os.Getenv(releaseURLEnv),
		"development release feed (env "+releaseURLEnv+"); its manifest is still signature-verified")
	clientPath := flags.String("client", "", "installed game client executable")
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	path, err := resolveSessionPath(*sessionFile)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: %v\n", err)
		return ExitError
	}
	installedClient := *clientPath
	if installedClient == "" {
		if exe, err := os.Executable(); err == nil {
			candidate := exe + "-client"
			if _, err := os.Stat(candidate); err == nil {
				installedClient = candidate
			}
		}
	}

	var view *guiView
	ports := newWindowPorts(windowConfig{
		SessionPath: path,
		ReleaseURL:  *releaseURL,
		Client:      installedClient,
		Credentials: options.CredentialStore,
		Stdout:      stdout,
		Stderr:      stderr,
	})
	view = &guiView{}
	ports.OnGameStarted = func() { view.hide() }
	ports.OnGameExited = func() { view.show() }
	view.presenter = presenter.New(ports)
	view.run(ctx)
	return ExitOK
}

type guiView struct {
	presenter *presenter.Presenter

	app    fyne.App
	window fyne.Window

	signIn, signUp, verify, forgot, reset, main fyne.CanvasObject

	signInEmail, signInPassword                            *widget.Entry
	remember                                               *widget.Check
	signInStatus                                           *widget.Label
	signInRetry                                            *widget.Button
	signInNotice, signInError                              *widget.Label
	signUpEmail, signUpPassword, signUpConfirm, signUpJoin *widget.Entry
	signUpError                                            *widget.Label
	verifyCode, verifyPassword                             *widget.Entry
	verifyNotice, verifyError                              *widget.Label
	forgotEmail                                            *widget.Entry
	forgotError                                            *widget.Label
	resetCode, resetPassword, resetConfirm                 *widget.Entry
	resetNotice, resetError                                *widget.Label

	account  *widget.Label
	primary  *widget.Label
	status   *widget.Label
	progress *widget.ProgressBar
	play     *widget.Button
	forget   *widget.Button
	restart  *widget.Button
}

func (v *guiView) run(ctx context.Context) {
	// GLFW derives the X11 WM_CLASS instance from RESOURCE_NAME, and the
	// installed desktop entry's StartupWMClass is the same app ID, so the menu
	// entry, task-bar pin and window group together.
	if os.Getenv("RESOURCE_NAME") == "" {
		_ = os.Setenv("RESOURCE_NAME", linuxpkg.AppID)
	}
	v.app = app.NewWithID(linuxpkg.AppID)
	v.app.SetIcon(fyne.NewStaticResource(linuxpkg.AppID+".svg", linuxpkg.IconSVG))
	v.window = v.app.NewWindow("RPG")
	v.window.Resize(fyne.NewSize(560, 520))
	v.window.SetCloseIntercept(func() {
		v.app.Quit()
	})
	v.build()
	v.window.SetContent(container.NewStack(v.signIn, v.signUp, v.verify, v.forgot, v.reset, v.main))
	v.render()
	v.window.Show()
	go v.presenter.Start(ctx)
	ticker := time.NewTicker(120 * time.Millisecond)
	go func() {
		for range ticker.C {
			fyne.Do(v.render)
		}
	}()
	v.window.ShowAndRun()
	ticker.Stop()
}

func errorLabel() *widget.Label {
	label := widget.NewLabel("")
	label.Importance = widget.DangerImportance
	label.Wrapping = fyne.TextWrapWord
	return label
}

func noticeLabel() *widget.Label {
	label := widget.NewLabel("")
	label.Wrapping = fyne.TextWrapWord
	return label
}

func heading(text string) *widget.Label {
	return widget.NewLabelWithStyle(text, fyne.TextAlignLeading, fyne.TextStyle{Bold: true})
}

// action runs a presenter call off the UI thread and re-renders. Errors are
// shown inline from the snapshot, never in a dialog.
func (v *guiView) action(call func(ctx context.Context) error, after func(err error)) func() {
	return func() {
		go func() {
			err := call(context.Background())
			fyne.Do(func() {
				if after != nil {
					after(err)
				}
				v.render()
			})
		}()
	}
}

func (v *guiView) build() {
	v.signInEmail = widget.NewEntry()
	v.signInEmail.SetPlaceHolder("you@example.com")
	v.signInPassword = widget.NewPasswordEntry()
	v.signInNotice, v.signInError = noticeLabel(), errorLabel()
	signIn := widget.NewButton("SIGN IN", v.action(func(ctx context.Context) error {
		return v.presenter.SignIn(ctx, v.signInEmail.Text, v.signInPassword.Text)
	}, func(err error) {
		if err == nil {
			v.signInPassword.SetText("")
		}
	}))
	v.remember = widget.NewCheck("Remember my password on this computer", func(checked bool) {
		v.presenter.SetRememberPassword(checked)
	})
	// The portal address is verified by the release check; until it is, the
	// reason and a Retry action are shown here.
	v.signInStatus = widget.NewLabel("")
	v.signInStatus.Wrapping = fyne.TextWrapWord
	v.signInRetry = widget.NewButton("RETRY", func() {
		go func() {
			v.presenter.RetryUpdate(context.Background())
			fyne.Do(v.render)
		}()
	})
	toSignUp := widget.NewButton("CREATE ACCOUNT", func() {
		v.presenter.ShowSignUp()
		v.render()
	})
	toVerify := widget.NewButton("VERIFY EMAIL", func() {
		v.presenter.ShowVerify(v.signInEmail.Text)
		v.render()
	})
	toForgot := widget.NewButton("FORGOT PASSWORD", func() {
		v.presenter.ShowForgotPassword(v.signInEmail.Text)
		v.forgotEmail.SetText(v.signInEmail.Text)
		v.render()
	})
	v.signIn = container.NewVBox(
		heading("SIGN IN"),
		v.signInNotice,
		widget.NewForm(
			widget.NewFormItem("Email", v.signInEmail),
			widget.NewFormItem("Password", v.signInPassword),
		),
		v.remember,
		v.signInStatus,
		v.signInError,
		container.NewHBox(signIn, toSignUp, toVerify),
		toForgot,
		v.signInRetry,
	)

	v.signUpEmail = widget.NewEntry()
	v.signUpEmail.SetPlaceHolder("you@example.com")
	v.signUpPassword = widget.NewPasswordEntry()
	v.signUpConfirm = widget.NewPasswordEntry()
	v.signUpJoin = widget.NewPasswordEntry()
	v.signUpError = errorLabel()
	create := widget.NewButton("CREATE ACCOUNT", v.action(func(ctx context.Context) error {
		return v.presenter.SignUp(ctx, v.signUpEmail.Text, v.signUpPassword.Text, v.signUpConfirm.Text, v.signUpJoin.Text)
	}, func(err error) {
		if err == nil {
			v.verifyPassword.SetText(v.signUpPassword.Text)
			v.signUpPassword.SetText("")
			v.signUpConfirm.SetText("")
		}
	}))
	backFromSignUp := widget.NewButton("BACK", func() {
		v.presenter.ShowSignIn()
		v.render()
	})
	v.signUp = container.NewVBox(
		heading("CREATE ACCOUNT"),
		widget.NewForm(
			widget.NewFormItem("Email", v.signUpEmail),
			widget.NewFormItem("Password", v.signUpPassword),
			widget.NewFormItem("Confirm password", v.signUpConfirm),
			widget.NewFormItem("Invitation code", v.signUpJoin),
		),
		v.signUpError,
		container.NewHBox(create, backFromSignUp),
	)

	v.verifyCode = widget.NewEntry()
	v.verifyCode.SetPlaceHolder("code from the email")
	v.verifyPassword = widget.NewPasswordEntry()
	v.verifyNotice, v.verifyError = noticeLabel(), errorLabel()
	verifyCode := widget.NewButton("VERIFY", v.action(func(ctx context.Context) error {
		return v.presenter.VerifyCode(ctx, v.verifyCode.Text)
	}, func(err error) {
		if err == nil {
			v.signInEmail.SetText(v.presenter.Snapshot().PendingEmail)
			v.verifyCode.SetText("")
			v.verifyPassword.SetText("")
		}
	}))
	confirm := widget.NewButton("I CLICKED THE LINK: CONTINUE", v.action(func(ctx context.Context) error {
		return v.presenter.ConfirmLinkVerified(ctx, v.verifyPassword.Text)
	}, func(err error) {
		if err == nil {
			v.verifyPassword.SetText("")
		}
	}))
	resend := widget.NewButton("RESEND EMAIL", v.action(func(ctx context.Context) error {
		return v.presenter.ResendVerification(ctx)
	}, nil))
	backFromVerify := widget.NewButton("BACK", func() {
		v.presenter.ShowSignIn()
		v.render()
	})
	v.verify = container.NewVBox(
		heading("VERIFY YOUR EMAIL"),
		v.verifyNotice,
		widget.NewForm(
			widget.NewFormItem("Code", v.verifyCode),
			widget.NewFormItem("Password", v.verifyPassword),
		),
		v.verifyError,
		container.NewHBox(verifyCode, confirm),
		container.NewHBox(resend, backFromVerify),
	)

	v.forgotEmail = widget.NewEntry()
	v.forgotEmail.SetPlaceHolder("you@example.com")
	v.forgotError = errorLabel()
	sendReset := widget.NewButton("SEND RESET CODE", v.action(func(ctx context.Context) error {
		return v.presenter.RequestPasswordReset(ctx, v.forgotEmail.Text)
	}, nil))
	haveCode := widget.NewButton("I HAVE A CODE", func() {
		v.presenter.ShowReset()
		v.render()
	})
	backFromForgot := widget.NewButton("BACK", func() {
		v.presenter.ShowSignIn()
		v.render()
	})
	v.forgot = container.NewVBox(
		heading("FORGOT PASSWORD"),
		widget.NewLabel("We will email a one-time reset code."),
		widget.NewForm(widget.NewFormItem("Email", v.forgotEmail)),
		v.forgotError,
		container.NewHBox(sendReset, haveCode, backFromForgot),
	)

	v.resetCode = widget.NewEntry()
	v.resetCode.SetPlaceHolder("code from the email")
	v.resetPassword = widget.NewPasswordEntry()
	v.resetConfirm = widget.NewPasswordEntry()
	v.resetNotice, v.resetError = noticeLabel(), errorLabel()
	completeReset := widget.NewButton("SET NEW PASSWORD", v.action(func(ctx context.Context) error {
		return v.presenter.CompletePasswordReset(ctx, v.resetCode.Text, v.resetPassword.Text, v.resetConfirm.Text)
	}, func(err error) {
		if err == nil {
			v.resetCode.SetText("")
			v.resetPassword.SetText("")
			v.resetConfirm.SetText("")
			v.signInEmail.SetText(v.presenter.Snapshot().PendingEmail)
		}
	}))
	backFromReset := widget.NewButton("BACK", func() {
		v.presenter.ShowSignIn()
		v.render()
	})
	v.reset = container.NewVBox(
		heading("RESET PASSWORD"),
		v.resetNotice,
		widget.NewForm(
			widget.NewFormItem("Reset code", v.resetCode),
			widget.NewFormItem("New password", v.resetPassword),
			widget.NewFormItem("Confirm password", v.resetConfirm),
		),
		v.resetError,
		container.NewHBox(completeReset, backFromReset),
	)

	v.account = widget.NewLabel("Signed out")
	v.primary = heading("Sign in")
	v.status = widget.NewLabel("")
	v.status.Wrapping = fyne.TextWrapWord
	v.progress = widget.NewProgressBar()
	v.play = widget.NewButton("PLAY", func() {
		go func() {
			// A rejected session is shown by the sign-in screen, not a dialog.
			if err := v.presenter.Play(context.Background()); err != nil && !errors.Is(err, presenter.ErrSessionRejected) {
				fyne.Do(func() { dialog.ShowError(err, v.window) })
			}
			fyne.Do(v.render)
		}()
	})
	retry := widget.NewButton("RETRY UPDATE", func() {
		go func() {
			v.presenter.RetryUpdate(context.Background())
			fyne.Do(v.render)
		}()
	})
	v.restart = widget.NewButton("RESTART", func() {
		go func() {
			// A failed restart is shown from the snapshot, not a dialog.
			_ = v.presenter.Restart(context.Background())
			fyne.Do(v.render)
		}()
	})
	v.forget = widget.NewButton("FORGET PASSWORD", func() {
		go func() {
			_ = v.presenter.ForgetPassword(context.Background())
			fyne.Do(v.render)
		}()
	})
	logout := widget.NewButton("LOG OUT", func() {
		v.presenter.Logout(context.Background())
		fyne.Do(v.render)
	})
	v.main = container.NewVBox(
		v.account,
		v.primary,
		v.progress,
		v.status,
		container.NewHBox(v.play, v.restart, retry, v.forget, logout),
		widget.NewLabel(fmt.Sprintf("Launcher %s", Version)),
	)
}

// setInline shows text only on the screen that owns it.
func setInline(label *widget.Label, snapshot presenter.Snapshot, screen presenter.Screen, text string) {
	if snapshot.Screen == screen {
		label.SetText(text)
		return
	}
	label.SetText("")
}

func (v *guiView) render() {
	snapshot := v.presenter.Snapshot()
	for screen, object := range map[presenter.Screen]fyne.CanvasObject{
		presenter.ScreenSignIn: v.signIn,
		presenter.ScreenSignUp: v.signUp,
		presenter.ScreenVerify: v.verify,
		presenter.ScreenForgot: v.forgot,
		presenter.ScreenReset:  v.reset,
		presenter.ScreenMain:   v.main,
	} {
		if snapshot.Screen == screen {
			object.Show()
		} else {
			object.Hide()
		}
	}
	for _, inline := range []struct {
		label  *widget.Label
		screen presenter.Screen
		text   string
	}{
		{v.signInError, presenter.ScreenSignIn, snapshot.AccountError},
		{v.signUpError, presenter.ScreenSignUp, snapshot.AccountError},
		{v.verifyError, presenter.ScreenVerify, snapshot.AccountError},
		{v.forgotError, presenter.ScreenForgot, snapshot.AccountError},
		{v.resetError, presenter.ScreenReset, snapshot.AccountError},
		{v.signInNotice, presenter.ScreenSignIn, snapshot.Notice},
		{v.verifyNotice, presenter.ScreenVerify, snapshot.Notice},
		{v.resetNotice, presenter.ScreenReset, snapshot.Notice},
	} {
		setInline(inline.label, snapshot, inline.screen, inline.text)
	}
	if snapshot.SignedIn {
		v.account.SetText(snapshot.AccountEmail)
	}
	if snapshot.QuitRequested {
		v.app.Quit()
		return
	}
	if snapshot.RestartAvailable {
		v.restart.Show()
	} else {
		v.restart.Hide()
	}
	status := snapshot.Stage
	if snapshot.Warning != "" {
		status = snapshot.Warning
	}
	if snapshot.Error != "" {
		status = snapshot.Error
	}
	if snapshot.EndpointsReady && snapshot.Error == "" && snapshot.Warning == "" {
		v.signInStatus.SetText("")
	} else {
		v.signInStatus.SetText(status)
	}
	if snapshot.RetryAvailable && !snapshot.SignedIn {
		v.signInRetry.Show()
	} else {
		v.signInRetry.Hide()
	}
	v.remember.SetChecked(snapshot.RememberPassword)
	if snapshot.PasswordRemembered {
		v.forget.Show()
	} else {
		v.forget.Hide()
	}
	v.primary.SetText(snapshot.PrimaryLabel)
	v.play.Enable()
	if !snapshot.PlayEnabled {
		v.play.Disable()
	}
	if snapshot.Updating || snapshot.Checking {
		v.progress.Show()
		v.progress.SetValue(snapshot.Progress)
	} else {
		v.progress.Hide()
	}
	v.status.SetText(status)
}

func (v *guiView) hide() { fyne.Do(func() { v.window.Hide() }) }
func (v *guiView) show() { fyne.Do(func() { v.window.Show() }) }
