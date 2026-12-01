// Package validate runs the Godot content validator in a candidate checkout.
// The Godot CLI is the single source of truth for content validity; a non-zero
// exit, a timeout, or a missing pass marker is a rejected candidate.
package validate

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

const (
	// DefaultScript is the checked-in headless validator entry point.
	DefaultScript = "res://scripts/content/validate_content_cli.gd"
	// DefaultTimeout bounds each Godot invocation (import and validation).
	DefaultTimeout = 2 * time.Minute

	passMarker         = "CONTENT VALIDATION: PASS"
	incompatibleMarker = "CONTENT VALIDATION: INCOMPATIBLE"
	errorPrefix        = "CONTENT VALIDATION ERROR:"
	maxOutputBytes     = 64 << 10
)

// Result is the deterministic outcome of one candidate validation.
type Result struct {
	Valid        bool
	Incompatible bool
	Output       string
	Errors       []string
}

// Validator validates an extracted project tree.
type Validator interface {
	Validate(ctx context.Context, projectDir, manifestRel string) Result
}

// GodotValidator shells out to a pinned Godot binary.
type GodotValidator struct {
	// Binary is the Godot executable; empty means "godot".
	Binary string
	// Timeout bounds each Godot invocation; zero means DefaultTimeout.
	Timeout time.Duration
	// Script is the validator script; empty means DefaultScript.
	Script string
}

// Validate imports the project when its class cache is missing, then runs the
// headless validator. The import pass is required because a fresh Git archive
// has no global_script_class_cache.cfg, and class_name references fail to
// resolve without it.
func (v GodotValidator) Validate(ctx context.Context, projectDir, manifestRel string) Result {
	binary := v.Binary
	if binary == "" {
		binary = "godot"
	}
	timeout := v.Timeout
	if timeout <= 0 {
		timeout = DefaultTimeout
	}
	script := v.Script
	if script == "" {
		script = DefaultScript
	}

	var combined strings.Builder
	if !classCacheExists(projectDir) {
		imported := run(ctx, timeout, binary, "--headless", "--path", projectDir, "--import")
		combined.WriteString(imported.output)
		if imported.err != nil {
			return failure(imported, combined.String(), fmt.Sprintf("Godot import failed: %v", imported.err))
		}
	}

	manifestArgument := "res://" + filepath.ToSlash(filepath.Clean(manifestRel))
	validated := run(
		ctx,
		timeout,
		binary,
		"--headless",
		"--path",
		projectDir,
		"-s",
		script,
		"--",
		"--manifest="+manifestArgument,
	)
	combined.WriteString(validated.output)
	output := truncate(combined.String())

	if validated.timedOut {
		return Result{
			Incompatible: strings.Contains(output, incompatibleMarker),
			Output:       output,
			Errors:       []string{fmt.Sprintf("content validator timed out after %s", timeout)},
		}
	}
	if validated.err != nil {
		return failure(validated, output, fmt.Sprintf("content validator failed: %v", validated.err))
	}
	if !strings.Contains(output, passMarker) {
		return failure(validated, output, "content validator did not print a pass marker")
	}

	return Result{Valid: true, Output: output}
}

type commandResult struct {
	output   string
	err      error
	timedOut bool
}

func run(ctx context.Context, timeout time.Duration, binary string, arguments ...string) commandResult {
	runContext, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	command := exec.CommandContext(runContext, binary, arguments...)
	configureProcessGroup(command)
	var buffer bytes.Buffer
	command.Stdout = &buffer
	command.Stderr = &buffer

	if err := command.Start(); err != nil {
		return commandResult{output: "", err: err}
	}
	waited := make(chan error, 1)
	go func() {
		waited <- command.Wait()
	}()

	var err error
	select {
	case err = <-waited:
	case <-runContext.Done():
		// exec.CommandContext kills only the leader; kill the group so helpers
		// cannot keep the output pipe open past the deadline.
		killProcessGroup(command)
		err = <-waited
	}

	result := commandResult{output: truncate(buffer.String())}
	if errors.Is(runContext.Err(), context.DeadlineExceeded) {
		result.timedOut = true
		result.err = fmt.Errorf("timed out after %s", timeout)
		return result
	}
	if err != nil {
		result.err = err
	}
	return result
}

func failure(result commandResult, output, fallback string) Result {
	errorsFound := structuredErrors(output)
	if len(errorsFound) == 0 {
		errorsFound = []string{fallback}
	}
	if result.timedOut {
		errorsFound = append([]string{fallback}, errorsFound...)
	}
	return Result{
		Incompatible: strings.Contains(output, incompatibleMarker),
		Output:       truncate(output),
		Errors:       errorsFound,
	}
}

func structuredErrors(output string) []string {
	found := make([]string, 0)
	for _, line := range strings.Split(output, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, errorPrefix) {
			continue
		}
		message := strings.TrimSpace(strings.TrimPrefix(line, errorPrefix))
		if message != "" {
			found = append(found, message)
		}
	}
	return found
}

func classCacheExists(projectDir string) bool {
	_, err := os.Stat(filepath.Join(projectDir, ".godot", "global_script_class_cache.cfg"))
	return err == nil
}

func truncate(output string) string {
	if len(output) <= maxOutputBytes {
		return output
	}
	return output[:maxOutputBytes] + "\n[output truncated]"
}
