// Package proc provides the small cross-platform process primitives the local
// service-control commands need: PID-file records, liveness, termination, and
// detached child startup.
//
// Control is local by design. Nothing in this package opens a socket or talks
// to the game server; the operator runs the CLI on the host that owns the
// process.
package proc

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Record is the PID-file document. The command is recorded for operator
// diagnostics and best-effort stale-PID detection; the PID is authoritative.
type Record struct {
	PID       int       `json:"pid"`
	StartedAt time.Time `json:"started_at"`
	Command   []string  `json:"command,omitempty"`
}

// ReadRecord loads a PID file. A missing file returns os.ErrNotExist.
func ReadRecord(path string) (Record, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return Record{}, err
	}
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" {
		return Record{}, errors.New("pid file is empty")
	}

	// Older or hand-written PID files may contain only the number.
	var record Record
	if err := json.Unmarshal([]byte(trimmed), &record); err != nil {
		var pid int
		if _, scanErr := fmt.Sscanf(trimmed, "%d", &pid); scanErr != nil || pid <= 0 {
			return Record{}, fmt.Errorf("parse pid file %q: %w", path, err)
		}
		record.PID = pid
	}
	if record.PID <= 0 {
		return Record{}, fmt.Errorf("pid file %q has an invalid pid %d", path, record.PID)
	}
	return record, nil
}

// WriteRecord atomically writes a PID record with owner-only permissions.
func WriteRecord(path string, record Record) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return fmt.Errorf("create pid directory: %w", err)
	}
	raw, err := json.MarshalIndent(record, "", "  ")
	if err != nil {
		return err
	}
	raw = append(raw, '\n')

	temporary, err := os.CreateTemp(filepath.Dir(path), filepath.Base(path)+".*.tmp")
	if err != nil {
		return fmt.Errorf("create temporary pid file: %w", err)
	}
	temporaryPath := temporary.Name()
	cleanup := func() {
		_ = temporary.Close()
		_ = os.Remove(temporaryPath)
	}
	if err := temporary.Chmod(0o600); err != nil {
		cleanup()
		return fmt.Errorf("set pid file permissions: %w", err)
	}
	if _, err := temporary.Write(raw); err != nil {
		cleanup()
		return fmt.Errorf("write pid file: %w", err)
	}
	if err := temporary.Sync(); err != nil {
		cleanup()
		return fmt.Errorf("sync pid file: %w", err)
	}
	if err := temporary.Close(); err != nil {
		_ = os.Remove(temporaryPath)
		return fmt.Errorf("close pid file: %w", err)
	}
	if err := os.Rename(temporaryPath, path); err != nil {
		_ = os.Remove(temporaryPath)
		return fmt.Errorf("replace pid file: %w", err)
	}
	return nil
}

// Remove deletes a PID file. A missing file is not an error.
func Remove(path string) error {
	err := os.Remove(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return err
}
