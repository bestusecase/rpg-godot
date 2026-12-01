package state

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/lock"
)

const (
	stateFileName = "state.json"
	lockFileName  = "state.lock"
	packsDirName  = "packs"
)

// Store persists state in one data directory. Writes go through a temporary
// file and an atomic rename while the file lock is held, so readers observe
// either the whole old document or the whole new one.
type Store struct {
	dir       string
	statePath string
	lock      *lock.FileLock
}

// Open prepares a data directory for use. The returned directory paths are
// absolute, which makes stored pack paths portable across later commands.
func Open(dir string) (*Store, error) {
	if dir == "" {
		return nil, errors.New("state directory is empty")
	}
	absolute, err := filepath.Abs(dir)
	if err != nil {
		return nil, fmt.Errorf("resolve state directory: %w", err)
	}
	if err := os.MkdirAll(filepath.Join(absolute, packsDirName), 0o755); err != nil {
		return nil, fmt.Errorf("create state directory: %w", err)
	}
	return &Store{
		dir:       absolute,
		statePath: filepath.Join(absolute, stateFileName),
		lock:      lock.New(filepath.Join(absolute, lockFileName)),
	}, nil
}

// Dir returns the absolute data directory.
func (s *Store) Dir() string {
	return s.dir
}

// PacksDir returns the absolute directory for materialised packs.
func (s *Store) PacksDir() string {
	return filepath.Join(s.dir, packsDirName)
}

// Load reads the current state. A missing file is an empty state.
func (s *Store) Load() (State, error) {
	data, err := os.ReadFile(s.statePath)
	if errors.Is(err, os.ErrNotExist) {
		return New(), nil
	}
	if err != nil {
		return New(), fmt.Errorf("read deploy state: %w", err)
	}

	current := New()
	if err := json.Unmarshal(data, &current); err != nil {
		return New(), fmt.Errorf("parse deploy state: %w", err)
	}
	current.Normalize()
	return current, nil
}

// WithLock acquires the cross-process lock, loads the latest state, runs
// mutate, and atomically saves the result. On a mutation error the state is
// left untouched.
func (s *Store) WithLock(ctx context.Context, mutate func(*State) error) (State, error) {
	if err := s.lock.Acquire(ctx); err != nil {
		return State{}, fmt.Errorf("acquire deploy lock: %w", err)
	}
	defer func() {
		_ = s.lock.Release()
	}()

	current, err := s.Load()
	if err != nil {
		return State{}, err
	}
	if err := mutate(&current); err != nil {
		return current, err
	}
	current.SchemaVersion = CurrentSchemaVersion
	if err := s.Save(current); err != nil {
		return current, err
	}
	return current, nil
}

// Save atomically replaces the state document.
func (s *Store) Save(current State) error {
	current.SchemaVersion = CurrentSchemaVersion
	current.Normalize()

	data, err := json.MarshalIndent(current, "", "  ")
	if err != nil {
		return fmt.Errorf("encode deploy state: %w", err)
	}
	data = append(data, '\n')

	temporary, err := os.CreateTemp(s.dir, stateFileName+".*.tmp")
	if err != nil {
		return fmt.Errorf("create temporary state file: %w", err)
	}
	temporaryPath := temporary.Name()
	// The game server and ops CLI read this document through the shared
	// runtime group while the worker runs as a separate build user. Keep the
	// file group-readable so the pointer can be followed without making the
	// directory world-readable.
	if err := temporary.Chmod(0o640); err != nil {
		_ = temporary.Close()
		_ = os.Remove(temporaryPath)
		return fmt.Errorf("set state file permissions: %w", err)
	}
	cleanup := func() {
		_ = temporary.Close()
		_ = os.Remove(temporaryPath)
	}
	if _, err := temporary.Write(data); err != nil {
		cleanup()
		return fmt.Errorf("write temporary state file: %w", err)
	}
	if err := temporary.Sync(); err != nil {
		cleanup()
		return fmt.Errorf("sync temporary state file: %w", err)
	}
	if err := temporary.Close(); err != nil {
		_ = os.Remove(temporaryPath)
		return fmt.Errorf("close temporary state file: %w", err)
	}
	if err := os.Rename(temporaryPath, s.statePath); err != nil {
		_ = os.Remove(temporaryPath)
		return fmt.Errorf("replace deploy state: %w", err)
	}

	// Best effort: persist the directory entry on filesystems that support it.
	if directory, err := os.Open(s.dir); err == nil {
		_ = directory.Sync()
		_ = directory.Close()
	}
	return nil
}
