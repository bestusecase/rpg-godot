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
	return signal(pid, syscall.SIGTERM)
}

// Kill forcibly terminates the process.
func Kill(pid int) error {
	return signal(pid, syscall.SIGKILL)
}

// signal targets the whole process group when this PID is its leader. Services
// are started with Setsid, so this also stops helper children instead of
// leaving them orphaned after a forced stop. A PID that is not a group leader
// is signalled directly.
func signal(pid int, value syscall.Signal) error {
	if pid <= 0 {
		return errors.New("invalid pid")
	}
	if group, err := syscall.Getpgid(pid); err == nil && group == pid {
		return syscall.Kill(-pid, value)
	}
	return syscall.Kill(pid, value)
}

// ConfigureDetach starts the child in its own session so the operator's
// terminal and the CLI's lifecycle cannot take it down.
func ConfigureDetach(command *exec.Cmd) {
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
}
