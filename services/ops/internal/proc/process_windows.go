//go:build windows

package proc

import (
	"errors"
	"os/exec"
	"syscall"
)

const (
	processQueryLimitedInformation = 0x1000
	processTerminate               = 0x0001
	stillActive                    = 259
)

// Alive reports whether a process with this PID exists. OpenProcess with
// limited query rights succeeds for live processes and returns
// ERROR_INVALID_PARAMETER for a missing one.
func Alive(pid int) bool {
	if pid <= 0 {
		return false
	}
	handle, err := syscall.OpenProcess(processQueryLimitedInformation, false, uint32(pid))
	if err != nil {
		return false
	}
	defer syscall.CloseHandle(handle)

	var code uint32
	if err := syscall.GetExitCodeProcess(handle, &code); err != nil {
		return false
	}
	return code == stillActive
}

// Terminate ends the process. Windows has no portable SIGTERM equivalent, so
// stop is immediate on this platform; the documented operator contract says
// so.
func Terminate(pid int) error {
	return Kill(pid)
}

// Kill forcibly terminates the process.
func Kill(pid int) error {
	if pid <= 0 {
		return errors.New("invalid pid")
	}
	handle, err := syscall.OpenProcess(processTerminate, false, uint32(pid))
	if err != nil {
		return err
	}
	defer syscall.CloseHandle(handle)
	return syscall.TerminateProcess(handle, 1)
}

// ConfigureDetach keeps the child alive after the CLI exits and hides its
// console window. Windows has no setsid; a new process group is the closest
// portable equivalent.
func ConfigureDetach(command *exec.Cmd) {
	command.SysProcAttr = &syscall.SysProcAttr{
		CreationFlags: syscall.CREATE_NEW_PROCESS_GROUP,
		HideWindow:    true,
	}
}
