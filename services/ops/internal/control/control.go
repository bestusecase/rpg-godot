// Package control implements the local service-control commands.
//
// Start/stop/restart are local operations: the CLI forks a configured command,
// records its PID, and signals that PID on request. They are not game RPCs and
// are not reachable over any network listener. Content rollback delegates to
// the data-deploy worker, which owns the state document and its file lock, so
// there is exactly one writer for deploy state.
package control

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/services/ops/internal/config"
	"github.com/bestusecase/rpg-godot/services/ops/internal/proc"
)

// Result describes one completed control action.
type Result struct {
	Service        string `json:"service"`
	Action         string `json:"action"`
	PID            *int   `json:"pid"`
	Running        bool   `json:"running"`
	AlreadyRunning bool   `json:"already_running,omitempty"`
	AlreadyStopped bool   `json:"already_stopped,omitempty"`
	Forced         bool   `json:"forced,omitempty"`
}

// Manager owns the configured services.
type Manager struct {
	services map[string]config.Service
	wait     func(context.Context, time.Duration, func() bool) bool
}

// New builds a manager from the resolved config.
func New(services map[string]config.Service) *Manager {
	return &Manager{services: services, wait: waitUntil}
}

func (m *Manager) service(name string) (config.Service, error) {
	service, ok := m.services[name]
	if !ok {
		names := make([]string, 0, len(m.services))
		for configured := range m.services {
			names = append(names, configured)
		}
		return config.Service{}, fmt.Errorf(
			"unknown service %q (configured: %s)", name, strings.Join(names, ", "),
		)
	}
	return service, nil
}

// Start launches a service if it is not already running.
func (m *Manager) Start(_ context.Context, name string) (Result, error) {
	service, err := m.service(name)
	if err != nil {
		return Result{}, err
	}

	record, readErr := proc.ReadRecord(service.PIDFile)
	if readErr == nil && proc.Alive(record.PID) {
		pid := record.PID
		return Result{
			Service: name, Action: "start", PID: &pid,
			Running: true, AlreadyRunning: true,
		}, nil
	}
	if readErr != nil && !errors.Is(readErr, os.ErrNotExist) {
		return Result{}, fmt.Errorf("read pid file for %s: %w", name, readErr)
	}
	if readErr == nil {
		// A stale record from a crashed process. Remove it before starting the
		// replacement so a later stop cannot signal a recycled PID.
		if err := proc.Remove(service.PIDFile); err != nil {
			return Result{}, fmt.Errorf("remove stale pid file for %s: %w", name, err)
		}
	}

	command, err := m.buildCommand(service)
	if err != nil {
		return Result{}, err
	}
	if err := command.Start(); err != nil {
		closeLog(command)
		return Result{}, fmt.Errorf("start %s: %w", name, err)
	}
	record = proc.Record{
		PID:       command.Process.Pid,
		StartedAt: time.Now().UTC(),
		Command:   service.Command,
	}
	if err := proc.WriteRecord(service.PIDFile, record); err != nil {
		_ = command.Process.Kill()
		closeLog(command)
		return Result{}, fmt.Errorf("record pid for %s: %w", name, err)
	}
	closeLog(command)
	// Reap the child if this CLI process stays alive (tests, or a restart in
	// one invocation). A normal `start` exits immediately, at which point the
	// detached child is reparented and the operating system reaps it.
	go func() { _ = command.Wait() }()

	pid := record.PID
	return Result{Service: name, Action: "start", PID: &pid, Running: true}, nil
}

// Stop terminates a running service. It is idempotent: an already stopped
// service is a successful no-op. A process that ignores the graceful signal
// is only killed when force is set.
func (m *Manager) Stop(ctx context.Context, name string, force bool) (Result, error) {
	service, err := m.service(name)
	if err != nil {
		return Result{}, err
	}

	record, readErr := proc.ReadRecord(service.PIDFile)
	if errors.Is(readErr, os.ErrNotExist) {
		return Result{Service: name, Action: "stop", Running: false, AlreadyStopped: true}, nil
	}
	if readErr != nil {
		return Result{}, fmt.Errorf("read pid file for %s: %w", name, readErr)
	}
	pid := record.PID
	if !proc.Alive(pid) {
		if err := proc.Remove(service.PIDFile); err != nil {
			return Result{}, fmt.Errorf("remove stale pid file for %s: %w", name, err)
		}
		return Result{
			Service: name, Action: "stop", PID: &pid,
			Running: false, AlreadyStopped: true,
		}, nil
	}

	if err := proc.Terminate(pid); err != nil {
		return Result{}, fmt.Errorf("terminate %s (pid %d): %w", name, pid, err)
	}
	grace := service.ShutdownGrace()
	if m.wait(ctx, grace, func() bool { return !proc.Alive(pid) }) {
		if err := proc.Remove(service.PIDFile); err != nil {
			return Result{}, fmt.Errorf("remove pid file for %s: %w", name, err)
		}
		return Result{Service: name, Action: "stop", PID: &pid, Running: false}, nil
	}
	if !force {
		return Result{}, fmt.Errorf(
			"%s (pid %d) did not stop within %s; pass --force to kill it",
			name, pid, grace,
		)
	}

	if err := proc.Kill(pid); err != nil {
		return Result{}, fmt.Errorf("kill %s (pid %d): %w", name, pid, err)
	}
	if !m.wait(ctx, 5*time.Second, func() bool { return !proc.Alive(pid) }) {
		return Result{}, fmt.Errorf("%s (pid %d) is still running after kill", name, pid)
	}
	if err := proc.Remove(service.PIDFile); err != nil {
		return Result{}, fmt.Errorf("remove pid file for %s: %w", name, err)
	}
	return Result{
		Service: name, Action: "stop", PID: &pid,
		Running: false, Forced: true,
	}, nil
}

// Restart stops (if needed) and starts a service.
func (m *Manager) Restart(ctx context.Context, name string, force bool) (Result, error) {
	stopped, err := m.Stop(ctx, name, force)
	if err != nil {
		return Result{}, err
	}
	started, err := m.Start(ctx, name)
	if err != nil {
		return Result{}, err
	}
	started.Action = "restart"
	started.AlreadyRunning = false
	started.AlreadyStopped = false
	started.Forced = stopped.Forced
	return started, nil
}

func (m *Manager) buildCommand(service config.Service) (*exec.Cmd, error) {
	if len(service.Command) == 0 || strings.TrimSpace(service.Command[0]) == "" {
		return nil, errors.New("service has no command")
	}
	command := exec.Command(service.Command[0], service.Command[1:]...)
	command.Dir = service.Workdir
	command.Env = os.Environ()
	for key, value := range service.Env {
		command.Env = append(command.Env, key+"="+value)
	}
	logPath := service.LogFile
	if logPath == "" {
		logPath = filepath.Join(os.TempDir(), "rpg-godot-ops-"+filepath.Base(service.Command[0])+".log")
	}
	if err := os.MkdirAll(filepath.Dir(logPath), 0o755); err != nil {
		return nil, fmt.Errorf("create log directory: %w", err)
	}
	logFile, err := os.OpenFile(logPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open service log: %w", err)
	}
	command.Stdout = logFile
	command.Stderr = logFile
	command.Stdin = nil
	proc.ConfigureDetach(command)
	return command, nil
}

func closeLog(command *exec.Cmd) {
	if file, ok := command.Stdout.(*os.File); ok {
		_ = file.Close()
	}
}

func waitUntil(ctx context.Context, timeout time.Duration, done func() bool) bool {
	deadline := time.Now().Add(timeout)
	for {
		if done() {
			return true
		}
		if time.Now().After(deadline) {
			return false
		}
		select {
		case <-ctx.Done():
			return done()
		case <-time.After(100 * time.Millisecond):
		}
	}
}
