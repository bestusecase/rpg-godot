//go:build windows

package credential

import (
	"context"
	"fmt"
	"runtime"
	"syscall"
	"unsafe"
)

// Credential Manager stores one generic credential under this target name for
// the current Windows user. The password is the credential blob; the target
// name, comment, and user name contain no secret.
const (
	targetName      = "rpg-godot/player-password"
	recordUserName  = "player-launcher"
	recordComment   = "RPG Godot remembered password"
	credTypeGeneric = 1
	// credPersistLocalMachine survives logoff and is visible only to the user.
	credPersistLocalMachine = 2
	// errnoNotFound is ERROR_NOT_FOUND, returned when no matching credential
	// exists.
	errnoNotFound syscall.Errno = 1168
)

var (
	advapi32        = syscall.NewLazyDLL("advapi32.dll")
	procCredWriteW  = advapi32.NewProc("CredWriteW")
	procCredReadW   = advapi32.NewProc("CredReadW")
	procCredDeleteW = advapi32.NewProc("CredDeleteW")
	procCredFree    = advapi32.NewProc("CredFree")
)

// credentialW mirrors CREDENTIALW from wincred.h. Fields and padding match the
// Windows ABI on both 386 and amd64.
type credentialW struct {
	Flags              uint32
	Type               uint32
	TargetName         *uint16
	Comment            *uint16
	LastWritten        syscall.Filetime
	CredentialBlobSize uint32
	CredentialBlob     *byte
	Persist            uint32
	AttributeCount     uint32
	Attributes         uintptr
	TargetAlias        *uint16
	UserName           *uint16
}

type windowsStore struct{}

func newStore() Store { return windowsStore{} }

func (windowsStore) Save(ctx context.Context, value Credential) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	payload, err := encode(value)
	if err != nil {
		return err
	}
	target, err := syscall.UTF16PtrFromString(targetName)
	if err != nil {
		return fmt.Errorf("%w: encode credential target: %v", ErrUnavailable, err)
	}
	comment, err := syscall.UTF16PtrFromString(recordComment)
	if err != nil {
		return fmt.Errorf("%w: encode credential comment: %v", ErrUnavailable, err)
	}
	userName, err := syscall.UTF16PtrFromString(recordUserName)
	if err != nil {
		return fmt.Errorf("%w: encode credential user name: %v", ErrUnavailable, err)
	}

	stored := credentialW{
		Type:               credTypeGeneric,
		TargetName:         target,
		Comment:            comment,
		CredentialBlobSize: uint32(len(payload)),
		CredentialBlob:     &payload[0],
		Persist:            credPersistLocalMachine,
		UserName:           userName,
	}
	result, _, callErr := procCredWriteW.Call(uintptr(unsafe.Pointer(&stored)), 0)
	runtime.KeepAlive(payload)
	if result == 0 {
		return windowsUnavailable("save the remembered password", callErr)
	}
	return nil
}

func (windowsStore) Load(ctx context.Context) (Credential, error) {
	if err := ctx.Err(); err != nil {
		return Credential{}, err
	}
	target, err := syscall.UTF16PtrFromString(targetName)
	if err != nil {
		return Credential{}, fmt.Errorf("%w: encode credential target: %v", ErrUnavailable, err)
	}

	var stored *credentialW
	result, _, callErr := procCredReadW.Call(
		uintptr(unsafe.Pointer(target)),
		credTypeGeneric,
		0,
		uintptr(unsafe.Pointer(&stored)),
	)
	if result == 0 {
		if isNotFound(callErr) {
			return Credential{}, ErrNotFound
		}
		return Credential{}, windowsUnavailable("read the remembered password", callErr)
	}
	defer procCredFree.Call(uintptr(unsafe.Pointer(stored)))

	if stored == nil || stored.CredentialBlobSize == 0 {
		return Credential{}, ErrInvalidRecord
	}
	blob := unsafe.Slice(stored.CredentialBlob, int(stored.CredentialBlobSize))
	return decode(blob)
}

func (windowsStore) Delete(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	target, err := syscall.UTF16PtrFromString(targetName)
	if err != nil {
		return fmt.Errorf("%w: encode credential target: %v", ErrUnavailable, err)
	}
	result, _, callErr := procCredDeleteW.Call(uintptr(unsafe.Pointer(target)), credTypeGeneric, 0)
	if result == 0 {
		if isNotFound(callErr) {
			// Already forgotten: revoking is idempotent.
			return nil
		}
		return windowsUnavailable("remove the remembered password", callErr)
	}
	return nil
}

func isNotFound(err error) bool {
	return err == errnoNotFound
}

func windowsUnavailable(action string, err error) error {
	return fmt.Errorf("%w: %s with Windows Credential Manager failed: %v", ErrUnavailable, action, err)
}
