//go:build linux

package credential

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os/exec"
	"strings"
)

// The Secret Service item is identified by non-secret attributes. The password
// itself is written to secret-tool's standard input, never its arguments.
const (
	secretToolBinary    = "secret-tool"
	storeLabel          = "RPG Godot remembered password"
	attributeKeyService = "service"
	attributeService    = "rpg-godot"
	attributeKeyPurpose = "purpose"
	attributePurpose    = "player-password"
)

type secretServiceStore struct{}

func newStore() Store { return secretServiceStore{} }

func (secretServiceStore) Save(ctx context.Context, value Credential) error {
	payload, err := encode(value)
	if err != nil {
		return err
	}
	path, err := secretToolPath()
	if err != nil {
		return err
	}

	command := exec.CommandContext(ctx, path,
		"store", "--label", storeLabel,
		attributeKeyService, attributeService,
		attributeKeyPurpose, attributePurpose,
	)
	// The secret travels only on stdin; argv contains attributes and a label.
	command.Stdin = bytes.NewReader(payload)
	command.Stderr = &bytes.Buffer{}
	if err := command.Run(); err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil {
			return ctxErr
		}
		return unavailable("save the remembered password", err)
	}
	return nil
}

func (secretServiceStore) Load(ctx context.Context) (Credential, error) {
	path, err := secretToolPath()
	if err != nil {
		return Credential{}, err
	}

	var stdout, stderr bytes.Buffer
	command := exec.CommandContext(ctx, path,
		"lookup",
		attributeKeyService, attributeService,
		attributeKeyPurpose, attributePurpose,
	)
	command.Stdout = &stdout
	command.Stderr = &stderr
	if err := command.Run(); err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil {
			return Credential{}, ctxErr
		}
		// secret-tool exits 1 with no diagnostic when no item matches. A
		// missing Secret Service also exits 1 but writes to stderr, which is
		// treated as unavailable rather than absent.
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) && exitErr.ExitCode() == 1 && strings.TrimSpace(stderr.String()) == "" {
			return Credential{}, ErrNotFound
		}
		return Credential{}, unavailable("read the remembered password", err)
	}
	return decode(stdout.Bytes())
}

func (secretServiceStore) Delete(ctx context.Context) error {
	path, err := secretToolPath()
	if err != nil {
		return err
	}

	var stderr bytes.Buffer
	command := exec.CommandContext(ctx, path,
		"clear",
		attributeKeyService, attributeService,
		attributeKeyPurpose, attributePurpose,
	)
	command.Stderr = &stderr
	if err := command.Run(); err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil {
			return ctxErr
		}
		// A missing item is already forgotten. secret-tool exits 1 without a
		// diagnostic for that case.
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) && exitErr.ExitCode() == 1 && strings.TrimSpace(stderr.String()) == "" {
			return nil
		}
		return unavailable("remove the remembered password", err)
	}
	return nil
}

func secretToolPath() (string, error) {
	path, err := exec.LookPath(secretToolBinary)
	if err != nil {
		return "", fmt.Errorf("%w: %s was not found on PATH; install libsecret-tools", ErrUnavailable, secretToolBinary)
	}
	return path, nil
}

func unavailable(action string, err error) error {
	return fmt.Errorf("%w: %s with %s failed: %v", ErrUnavailable, action, secretToolBinary, err)
}
