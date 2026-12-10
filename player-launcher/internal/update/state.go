package update

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const (
	// StateSchema is the current on-disk install-state schema.
	StateSchema = 1
	stateFile   = "state.json"
)

// Record describes one retained installation. Paths are relative to the
// install root so an installation directory can be moved without invalidating
// its state.
type Record struct {
	Version        string            `json:"version"`
	Tag            string            `json:"tag,omitempty"`
	ManifestSHA256 string            `json:"manifest_sha256,omitempty"`
	InstalledAt    string            `json:"installed_at"`
	Directory      string            `json:"directory"`
	Components     []ComponentRecord `json:"components"`
	Manifest       string            `json:"manifest,omitempty"`
	Signature      string            `json:"signature,omitempty"`
}

// ComponentRecord is one installed file (launcher, client) and its retained
// backup.
type ComponentRecord struct {
	Kind   string `json:"kind"`
	Name   string `json:"name"`
	SHA256 string `json:"sha256"`
	Size   int64  `json:"size"`
	Entry  string `json:"entry"`
	Backup string `json:"backup"`
}

// State is the atomic pointer selecting the current and previous release.
type State struct {
	Schema   int     `json:"schema"`
	Current  *Record `json:"current,omitempty"`
	Previous *Record `json:"previous,omitempty"`
	Pending  bool    `json:"pending,omitempty"`
}

func loadState(root string) (State, error) {
	path := filepath.Join(root, updateDirName, stateFile)
	raw, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return State{Schema: StateSchema}, nil
		}
		return State{}, fmt.Errorf("read install state: %w", err)
	}
	var state State
	if err := json.Unmarshal(raw, &state); err != nil {
		return State{}, fmt.Errorf("parse install state: %w", err)
	}
	if state.Schema != StateSchema {
		return State{}, fmt.Errorf("unsupported install-state schema %d (want %d)", state.Schema, StateSchema)
	}
	return state, nil
}

// writeState replaces the install state atomically. A crash either leaves the
// previous pointer or the new one, never a truncated file.
func writeState(root string, state State) error {
	dir := filepath.Join(root, updateDirName)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("create update directory: %w", err)
	}
	raw, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return fmt.Errorf("encode install state: %w", err)
	}
	raw = append(raw, '\n')
	temp, err := os.CreateTemp(dir, "."+stateFile+".tmp-*")
	if err != nil {
		return fmt.Errorf("create install state: %w", err)
	}
	tempName := temp.Name()
	defer os.Remove(tempName)
	if _, err := temp.Write(raw); err != nil {
		temp.Close()
		return fmt.Errorf("write install state: %w", err)
	}
	if err := temp.Chmod(0o600); err != nil {
		temp.Close()
		return fmt.Errorf("chmod install state: %w", err)
	}
	if err := temp.Sync(); err != nil {
		temp.Close()
		return fmt.Errorf("sync install state: %w", err)
	}
	if err := temp.Close(); err != nil {
		return fmt.Errorf("close install state: %w", err)
	}
	if err := os.Rename(tempName, filepath.Join(dir, stateFile)); err != nil {
		return fmt.Errorf("replace install state: %w", err)
	}
	return nil
}

// safeJoin joins a relative path from state to root, rejecting traversal and
// absolute paths so a corrupt or hostile state file cannot escape the install
// directory.
func safeJoin(root, relative string) (string, error) {
	if relative == "" {
		return "", errors.New("empty relative path in install state")
	}
	if filepath.IsAbs(relative) {
		return "", fmt.Errorf("absolute path %q in install state", relative)
	}
	cleaned := filepath.Clean(relative)
	if cleaned == ".." || strings.HasPrefix(cleaned, ".."+string(os.PathSeparator)) {
		return "", fmt.Errorf("path %q escapes the install directory", relative)
	}
	return filepath.Join(root, cleaned), nil
}

func relativeToRoot(root, path string) (string, error) {
	absoluteRoot, err := filepath.Abs(root)
	if err != nil {
		return "", err
	}
	absolutePath, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	relative, err := filepath.Rel(absoluteRoot, absolutePath)
	if err != nil {
		return "", err
	}
	if relative == "." || filepath.IsAbs(relative) ||
		relative == ".." || strings.HasPrefix(relative, ".."+string(os.PathSeparator)) {
		return "", fmt.Errorf("%s is outside the install directory %s", path, root)
	}
	return relative, nil
}
