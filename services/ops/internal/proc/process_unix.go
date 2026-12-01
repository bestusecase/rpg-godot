//go:build !windows

package proc

import (
	"errors"
	"os/exec"
	"syscall"
)

// Alive reports whether a process with this PID exists. Signal 0 performs the
// permission and existence check without delivering anything.
func Alive(pid int) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(pid, 0)
	return err == nil || errors.Is(err, syscall.EPERM)
}

// Terminate asks the process to shut down gracefully.
func Terminate(pid int) error {
	if pid <= 0 {
		return errors.New("invalid pid")
	}
	return syscall.Kill(pid, syscall.SIGTERM)
}

// Kill forcibly terminates the process.
func Kill(pid int) error {
	if pid <= 0 {
		return errors.New("invalid pid")
	}
	return syscall.Kill(pid, syscall.SIGKILL)
}

// ConfigureDetach starts the child in its own session so the operator's
// terminal and the CLI's lifecycle cannot take it down.
func ConfigureDetach(command *exec.Cmd) {
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
}
