package deploy

import (
	"context"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/services/ops/internal/config"
	"github.com/bestusecase/rpg-godot/services/ops/internal/status"
)

// Role names the two supervised services a code deploy restarts.
type Role string

const (
	RoleAuth Role = "auth"
	RoleGame Role = "server"
)

// Supervisor stops and starts supervised services. Production uses systemd;
// tests inject a fake that records the same calls without touching PID files
// or unit state.
type Supervisor interface {
	Stop(ctx context.Context, role Role) error
	Start(ctx context.Context, role Role) error
}

// CommandRunner executes one external command and returns its combined
// output. It is the seam for fake systemd, health, and migration commands.
type CommandRunner interface {
	Run(ctx context.Context, name string, args ...string) ([]byte, error)
}

// ExecRunner is the real command runner.
type ExecRunner struct{}

// Run executes the command and includes its output in any error.
func (ExecRunner) Run(ctx context.Context, name string, args ...string) ([]byte, error) {
	command := exec.CommandContext(ctx, name, args...)
	output, err := command.CombinedOutput()
	if err != nil {
		detail := strings.TrimSpace(string(output))
		if detail == "" {
			detail = err.Error()
		}
		return output, fmt.Errorf("%s %s: %s", name, strings.Join(args, " "), detail)
	}
	return output, nil
}

// SystemdSupervisor maps roles to systemd units and runs `systemctl stop` and
// `systemctl start`. It never uses a public API; an operator needs local
// service-control privileges.
type SystemdSupervisor struct {
	Runner CommandRunner
	Units  map[Role]string
}

// NewSystemdSupervisor builds the production supervisor.
func NewSystemdSupervisor(runner CommandRunner, authUnit, gameUnit string) SystemdSupervisor {
	return SystemdSupervisor{
		Runner: runner,
		Units: map[Role]string{
			RoleAuth: strings.TrimSpace(authUnit),
			RoleGame: strings.TrimSpace(gameUnit),
		},
	}
}

func (s SystemdSupervisor) Stop(ctx context.Context, role Role) error {
	return s.run(ctx, "stop", role)
}

func (s SystemdSupervisor) Start(ctx context.Context, role Role) error {
	return s.run(ctx, "start", role)
}

func (s SystemdSupervisor) run(ctx context.Context, action string, role Role) error {
	unit := strings.TrimSpace(s.Units[role])
	if unit == "" {
		return fmt.Errorf("systemd unit for %s is not configured", role)
	}
	runner := s.Runner
	if runner == nil {
		runner = ExecRunner{}
	}
	_, err := runner.Run(ctx, "systemctl", action, unit)
	return err
}

// Migrator applies migrations to the stopped database.
type Migrator interface {
	Migrate(ctx context.Context) error
}

// CommandMigrator runs the new auth binary with `-migrate-only`. The auth
// service remains the only migration authority; the orchestrator never
// re-implements migration SQL.
type CommandMigrator struct {
	Runner       CommandRunner
	AuthBinary   string
	DatabasePath string
	Timeout      time.Duration
}

// Migrate applies pending migrations and fails if the binary exits non-zero.
func (m CommandMigrator) Migrate(ctx context.Context) error {
	if strings.TrimSpace(m.AuthBinary) == "" {
		return errors.New("auth binary for migrations is not configured")
	}
	if strings.TrimSpace(m.DatabasePath) == "" {
		return errors.New("auth database path is not configured")
	}
	runner := m.Runner
	if runner == nil {
		runner = ExecRunner{}
	}
	timeout := m.Timeout
	if timeout <= 0 {
		timeout = time.Minute
	}
	runCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	_, err := runner.Run(runCtx, m.AuthBinary, "-migrate-only", "-db", m.DatabasePath)
	if err != nil {
		return fmt.Errorf("apply migrations with %s: %w", m.AuthBinary, err)
	}
	return nil
}

// HealthChecker verifies a running deployment and its expected identity.
type HealthChecker interface {
	Check(ctx context.Context, expect Expectation) error
}

// HealthFunc adapts a function to HealthChecker for tests.
type HealthFunc func(ctx context.Context, expect Expectation) error

// Check calls the function.
func (f HealthFunc) Check(ctx context.Context, expect Expectation) error {
	return f(ctx, expect)
}

// StatusHealth uses the same auth health endpoint and game admin document as
// the ops status command. It is the default post-deploy health command.
type StatusHealth struct {
	Status config.Status
	Now    func() time.Time
}

// Check probes auth and the game admin socket, then asserts the expected
// build, protocol, and content version.
func (h StatusHealth) Check(ctx context.Context, expect Expectation) error {
	auth := status.ProbeAuth(ctx, h.Status.AuthURL, h.Status.AuthProbeTimeout())
	if auth.Status != "ok" {
		return fmt.Errorf("auth health is %s: %s", auth.Status, auth.Error)
	}
	if auth.Schema.Status != "ok" {
		return fmt.Errorf("auth schema is %s", auth.Schema.Status)
	}
	if auth.Schema.CurrentVersion != nil && auth.Schema.LatestVersion != nil &&
		*auth.Schema.CurrentVersion != *auth.Schema.LatestVersion {
		return fmt.Errorf(
			"auth schema is %d but this build expects %d",
			*auth.Schema.CurrentVersion, *auth.Schema.LatestVersion,
		)
	}

	now := time.Now
	if h.Now != nil {
		now = h.Now
	}
	game := status.ProbeGame(ctx, h.Status.GameAdmin, h.Status.GameProbeTimeout(), now().UTC())
	if game.Status != "ok" {
		return fmt.Errorf("game server health is %s: %s", game.Status, game.Error)
	}
	if !game.ConnectedPlayersKnown || game.ConnectedPlayers == nil {
		return errors.New("game admin did not report a player count")
	}
	return expect.Verify(game)
}

// Verify compares a live game report with the release identity.
func (e Expectation) Verify(game status.GameReport) error {
	if build := strings.TrimSpace(e.Build); build != "" && game.Build != build {
		return fmt.Errorf("game build is %q, want %q", game.Build, build)
	}
	if e.Protocol > 0 {
		if game.Protocol == nil {
			return fmt.Errorf("game did not report a protocol version, want %d", e.Protocol)
		}
		if *game.Protocol != e.Protocol {
			return fmt.Errorf("game protocol is %d, want %d", *game.Protocol, e.Protocol)
		}
	}
	if content := strings.TrimSpace(e.ContentVersion); content != "" {
		if game.Content.Status != "ok" {
			return fmt.Errorf("game content is %s", game.Content.Status)
		}
		if game.Content.Version != content {
			return fmt.Errorf("game content version is %q, want %q", game.Content.Version, content)
		}
	}
	return nil
}
