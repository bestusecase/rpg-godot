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

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/handoff"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/launcher"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/presenter"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/shell"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/update"
)

// guiCommand opens the native launcher window. It is a thin Fyne view over the
// GUI-independent presenter; every state transition and gate lives in the
// presenter and its fake-port tests.
func guiCommand(ctx context.Context, args []string, options Options, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher gui", flag.ContinueOnError)
	flags.SetOutput(stderr)
	authURL := flags.String("auth-url", "https://portal.ravine.fun", "portal endpoint")
	gameURL := flags.String("game-url", "wss://game.ravine.fun", "game endpoint")
	sessionFile := flags.String("session-file", "", "override the per-user session file")
	releaseURL := flags.String("release-url", "", "override the signed release feed")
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
	ports := presenter.Ports{
		LauncherVersion: Version,
		GameEndpoint:    *gameURL,
		LoadSession: func() (string, string, bool) {
			saved, err := session.Load(path)
			if err != nil || saved.Expired(time.Now()) {
				return "", "", false
			}
			return saved.Email, saved.Token, true
		},
		SaveSession: func(email, token string) error {
			return session.Save(path, session.Session{
				Version:   session.Version,
				AuthURL:   *authURL,
				Token:     token,
				ExpiresAt: time.Now().Add(24 * time.Hour).Unix(),
				Email:     email,
			})
		},
		ClearSession: func() error { return session.Remove(path) },
		Login: func(ctx context.Context, email, password string) (string, error) {
			client, err := auth.New(*authURL)
			if err != nil {
				return "", err
			}
			result, err := client.Login(ctx, auth.LoginRequest{Email: email, Password: password})
			if err != nil {
				return "", err
			}
			return result.Token, nil
		},
		Logout: func(ctx context.Context, token string) error {
			client, err := auth.New(*authURL)
			if err != nil {
				return err
			}
			return client.Logout(ctx, token)
		},
		CheckUpdate: func(ctx context.Context) (presenter.UpdateResult, error) {
			// An explicit --client is an operator override: use that build as
			// is and never replace it with the release feed. The normal
			// installed layout (<launcher>-client) still checks and updates.
			withClient := !(*clientPath != "" && clientFilePresent(installedClient))
			result, err := update.Check(ctx, update.Config{
				ReleaseBaseURL: *releaseURL,
				CurrentVersion: Version,
				WithClient:     withClient,
			})
			if result.ClientPath != "" {
				installedClient = result.ClientPath
			}
			if result.Endpoints.Portal != "" {
				*authURL = result.Endpoints.Portal
			}
			if result.Endpoints.Game != "" {
				*gameURL = result.Endpoints.Game
				if view != nil {
					view.presenter.SetGameEndpoint(result.Endpoints.Game)
				}
			}
			// A failed update check must not strand a client the operator
			// installed explicitly (--client or <launcher>-client). The
			// presenter keeps Play enabled with a warning when this reports
			// true, so the launcher still starts a known-good local build.
			installed := result.ClientInstalled || clientFilePresent(installedClient)
			return presenter.UpdateResult{
				ClientCurrent:   result.ClientCurrent,
				ClientInstalled: installed,
				ClientVersion:   result.Version,
			}, err
		},
		InstallUpdate: func(ctx context.Context, report func(float64, string)) error {
			report(0.0, "Downloading")
			result, err := update.Update(ctx, update.Config{
				ReleaseBaseURL: *releaseURL,
				CurrentVersion: Version,
				WithClient:     true,
			})
			if err != nil {
				return err
			}
			if result.ClientPath != "" {
				installedClient = result.ClientPath
			}
			report(1.0, "Ready")
			return nil
		},
		ClientPath: func() (string, bool) {
			_, err := os.Stat(installedClient)
			return installedClient, installedClient != "" && err == nil
		},
		Launch: func(ctx context.Context, sessionToken, endpoint, client string, _ func()) error {
			clientAuth, err := auth.New(*authURL)
			if err != nil {
				return err
			}
			gameToken, err := clientAuth.GameToken(ctx, sessionToken)
			if err != nil {
				return err
			}
			return launcher.Run(ctx, launcher.Config{
				Executable: client,
				Mode:       string(shell.ModeOnline),
				UserArgs:   []string{"--connect=" + endpoint},
				Stdout:     stdout,
				Stderr:     stderr,
				Log:        stderr,
				Handoff: handoff.Options{
					GameToken:          gameToken.Token,
					GameTokenExpiresAt: gameToken.ExpiresAt,
				},
			})
		},
	}

	view = &guiView{authURL: *authURL}
	ports.OnGameStarted = func() { view.hide() }
	ports.OnGameExited = func() { view.show() }
	view.presenter = presenter.New(ports)
	view.run(ctx)
	return ExitOK
}

type guiView struct {
	presenter *presenter.Presenter
	authURL   string

	app      fyne.App
	window   fyne.Window
	account  *widget.Label
	primary  *widget.Label
	status   *widget.Label
	progress *widget.ProgressBar
	play     *widget.Button
	login    fyne.CanvasObject
	main     fyne.CanvasObject
	email    *widget.Entry
	password *widget.Entry
}

func (v *guiView) run(ctx context.Context) {
	v.app = app.NewWithID("fun.ravine.rpg")
	v.window = v.app.NewWindow("RPG")
	v.window.Resize(fyne.NewSize(560, 460))
	v.window.SetCloseIntercept(func() {
		v.app.Quit()
	})
	v.build()
	v.window.SetContent(v.content())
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

func (v *guiView) build() {
	v.email = widget.NewEntry()
	v.email.SetPlaceHolder("you@example.com")
	v.password = widget.NewPasswordEntry()
	signIn := widget.NewButton("SIGN IN", func() {
		go func() {
			if err := v.presenter.SignIn(context.Background(), v.email.Text, v.password.Text); err != nil {
				fyne.Do(func() {
					dialog.ShowError(err, v.window)
				})
			}
			fyne.Do(v.render)
		}()
	})
	form := container.NewVBox(
		widget.NewLabelWithStyle("SIGN IN", fyne.TextAlignLeading, fyne.TextStyle{Bold: true}),
		widget.NewForm(
			widget.NewFormItem("Email", v.email),
			widget.NewFormItem("Password", v.password),
		),
		signIn,
	)
	v.login = container.NewVBox(
		widget.NewLabel("RPG Launcher"),
		form,
	)

	v.account = widget.NewLabel("Signed out")
	v.primary = widget.NewLabelWithStyle("Sign in", fyne.TextAlignLeading, fyne.TextStyle{Bold: true})
	v.status = widget.NewLabel("")
	v.status.Wrapping = fyne.TextWrapWord
	v.progress = widget.NewProgressBar()
	v.play = widget.NewButton("PLAY", func() {
		go func() {
			if err := v.presenter.Play(context.Background()); err != nil {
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
	logout := widget.NewButton("LOG OUT", func() {
		v.presenter.Logout(context.Background())
		fyne.Do(v.render)
	})
	v.main = container.NewVBox(
		v.account,
		v.primary,
		v.progress,
		v.status,
		container.NewHBox(v.play, retry, logout),
		widget.NewLabel(fmt.Sprintf("Launcher %s", Version)),
	)
}

func (v *guiView) content() fyne.CanvasObject {
	return container.NewStack(v.login, v.main)
}

func (v *guiView) render() {
	snapshot := v.presenter.Snapshot()
	if snapshot.SignedIn {
		v.login.Hide()
		v.main.Show()
		v.account.SetText(snapshot.AccountEmail)
	} else {
		v.login.Show()
		v.main.Hide()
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
	status := snapshot.Stage
	if snapshot.Warning != "" {
		status = snapshot.Warning
	}
	if snapshot.Error != "" {
		status = snapshot.Error
	}
	v.status.SetText(status)
}

func (v *guiView) hide() { fyne.Do(func() { v.window.Hide() }) }
func (v *guiView) show() { fyne.Do(func() { v.window.Show() }) }
