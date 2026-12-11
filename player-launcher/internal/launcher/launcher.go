// Package launcher starts the Godot client with a one-shot local handoff.
// It never receives the account password. When the caller supplies a
// short-lived game token, launcher places it only in the private handoff
// descriptor for the child to read.
package launcher

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/handoff"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/shell"
)

const processExitHandshakeGrace = time.Second

// Config describes one client launch.
type Config struct {
	// Executable is the Godot binary (or a test double).
	Executable string
	// GameDir is passed to Godot as --path. Empty omits the flag.
	GameDir string
	// Mode is "online" or "offline".
	Mode string
	// ExtraArgs are engine arguments placed before the user-argument separator.
	ExtraArgs []string
	// UserArgs are game arguments placed after the separator, before the
	// launcher handoff arguments. They are read by OS.get_cmdline_user_args().
	UserArgs []string

	// Stdout and Stderr receive the child's output.
	Stdout io.Writer
	Stderr io.Writer
	// Log receives launcher status lines. It defaults to os.Stderr.
	Log io.Writer
	// Env replaces the child environment when non-nil. Nil inherits os.Environ.
	Env []string

	// OnStarted runs once, after the child has completed the local handshake.
	// It lets a window hide only when the game really started. Optional.
	OnStarted func()

	// Handoff overrides handoff timing. Zero values use secure defaults.
	Handoff handoff.Options
}

// Run starts the handoff server and the child process, waits for exactly one
// valid loopback HELLO, and keeps the child running until it exits or the
// context is cancelled. On any failure the descriptor is removed and the child
// is terminated.
func Run(ctx context.Context, cfg Config) error {
	if cfg.Executable == "" {
		return errors.New("godot executable is required")
	}
	if _, err := shell.ParseMode(cfg.Mode); err != nil {
		return err
	}
	if cfg.Stdout == nil {
		cfg.Stdout = os.Stdout
	}
	if cfg.Stderr == nil {
		cfg.Stderr = os.Stderr
	}
	if cfg.Log == nil {
		cfg.Log = os.Stderr
	}

	server, err := handoff.New(cfg.Handoff)
	if err != nil {
		return err
	}
	defer server.Close()

	logger := log.New(redactingWriter{out: cfg.Log, redact: server.Redact}, "player-launcher: ", 0)

	args := make([]string, 0, 3+len(cfg.ExtraArgs)+len(cfg.UserArgs)+3)
	if cfg.GameDir != "" {
		args = append(args, "--path", cfg.GameDir)
	}
	// Engine flags stay before the separator. Game arguments such as
	// --connect= are user arguments after it, alongside the launcher bootstrap.
	args = append(args, cfg.ExtraArgs...)
	args = append(args, "--")
	args = append(args, cfg.UserArgs...)
	args = append(args,
		"--handoff-file="+server.DescriptorPath(),
		"--launcher-mode="+cfg.Mode,
	)

	env := cfg.Env
	if env == nil {
		env = os.Environ()
	}

	command := exec.Command(cfg.Executable, args...)
	command.Env = env
	command.Stdout = cfg.Stdout
	command.Stderr = cfg.Stderr

	logger.Printf("starting godot in %s mode", cfg.Mode)
	if err := command.Start(); err != nil {
		return fmt.Errorf("start godot: %w", err)
	}
	logger.Printf("waiting for the local handoff")

	handoffResult := make(chan error, 1)
	go func() {
		handoffResult <- server.Wait(ctx)
	}()
	processResult := make(chan error, 1)
	go func() {
		processResult <- command.Wait()
	}()

	stopChild := func() {
		if command.Process != nil {
			_ = command.Process.Kill()
		}
		select {
		case <-processResult:
		case <-time.After(5 * time.Second):
		}
	}

	select {
	case err := <-handoffResult:
		if err != nil {
			logger.Printf("handoff failed")
			stopChild()
			return fmt.Errorf("local handoff failed: %w", err)
		}
		logger.Printf("handoff accepted")
		if cfg.OnStarted != nil {
			cfg.OnStarted()
		}
		select {
		case err := <-processResult:
			return reportExit(logger, err)
		case <-ctx.Done():
			stopChild()
			return ctx.Err()
		}
	case err := <-processResult:
		// The child may exit immediately after a successful handshake, before
		// this goroutine observes the handshake result. Give that result a
		// brief chance to arrive so a successful one-shot launch is not
		// misreported as a failure.
		select {
		case handoffErr := <-handoffResult:
			if handoffErr != nil {
				logger.Printf("handoff failed")
				return fmt.Errorf("local handoff failed: %w", handoffErr)
			}
			if cfg.OnStarted != nil {
				cfg.OnStarted()
			}
			return reportExit(logger, err)
		case <-time.After(processExitHandshakeGrace):
			logger.Printf("godot exited before the handoff completed")
			return errors.New("godot exited before the local handoff completed")
		case <-ctx.Done():
			return ctx.Err()
		}
	case <-ctx.Done():
		stopChild()
		return ctx.Err()
	}
}

func reportExit(logger *log.Logger, err error) error {
	if err == nil {
		logger.Printf("godot exited")
		return nil
	}
	logger.Printf("godot exited with an error")
	return fmt.Errorf("godot exited: %w", err)
}

type redactingWriter struct {
	out    io.Writer
	redact func(string) string
}

func (w redactingWriter) Write(p []byte) (int, error) {
	text := w.redact(string(p))
	if _, err := io.WriteString(w.out, text); err != nil {
		return 0, err
	}
	return len(p), nil
}
