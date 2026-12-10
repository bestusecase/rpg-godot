package control

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"time"
)

// RollbackContent asks the data-deploy worker to restore the previous active
// pack. Delegation keeps a single writer for state.json: the worker holds its
// cross-process file lock and applies the same swap sequence an operator would
// run directly. The ops CLI never edits deploy state itself.
func RollbackContent(ctx context.Context, dataDir, binary string, jsonOutput bool) ([]byte, error) {
	if strings.TrimSpace(dataDir) == "" {
		return nil, errors.New("deploy data directory is not configured")
	}
	if strings.TrimSpace(binary) == "" {
		binary = "data-deploy"
	}

	args := []string{"rollback", "--data-dir", dataDir}
	if jsonOutput {
		args = append(args, "--json")
	}
	runCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()

	command := exec.CommandContext(runCtx, binary, args...)
	var stdout, stderr bytes.Buffer
	command.Stdout = &stdout
	command.Stderr = &stderr
	if err := command.Run(); err != nil {
		detail := strings.TrimSpace(stderr.String())
		if detail == "" {
			detail = strings.TrimSpace(stdout.String())
		}
		if detail == "" {
			detail = err.Error()
		}
		return nil, fmt.Errorf("content rollback failed: %s", detail)
	}
	return stdout.Bytes(), nil
}
