// Package session persists the player launcher's opaque auth session.
//
// The file contains only the service-issued token, its absolute expiry, the
// auth base URL, and basic account identity. It never contains the account
// password. The default location lives in the per-user config directory and is
// created with 0700; the file itself is written with 0600. RPG_GODOT_SESSION_FILE
// overrides the path for tests and portable installs.
package session

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	// Version is the persisted session schema version.
	Version = 1
	// FileEnv overrides the default session file path.
	FileEnv = "RPG_GODOT_SESSION_FILE"

	fileMode = 0o600
	dirMode  = 0o700
)

var (
	// ErrNoSession means no saved session file exists.
	ErrNoSession = errors.New("no saved session")
	// ErrInvalidSessionFile means the saved file is malformed or from an
	// unsupported version.
	ErrInvalidSessionFile = errors.New("saved session file is invalid")
)

// Session is the launcher's local record of one auth session.
type Session struct {
	Version   int    `json:"version"`
	AuthURL   string `json:"auth_url"`
	Token     string `json:"token"`
	ExpiresAt int64  `json:"expires_at"`
	AccountID int64  `json:"account_id"`
	Email     string `json:"email"`
}

// Expired reports whether the absolute session expiry has passed.
func (s Session) Expired(now time.Time) bool {
	return s.ExpiresAt <= now.Unix()
}

// DefaultPath returns the session file path. RPG_GODOT_SESSION_FILE wins when
// set; otherwise the file lives under the user's config directory.
func DefaultPath() (string, error) {
	if override := strings.TrimSpace(os.Getenv(FileEnv)); override != "" {
		return override, nil
	}
	dir, err := os.UserConfigDir()
	if err != nil {
		return "", fmt.Errorf("locate user config directory: %w", err)
	}
	return filepath.Join(dir, "rpg-godot", "session.json"), nil
}

// Load reads and validates a saved session. A missing file returns
// ErrNoSession; malformed contents return ErrInvalidSessionFile.
func Load(path string) (Session, error) {
	path = strings.TrimSpace(path)
	if path == "" {
		return Session{}, errors.New("session file path is required")
	}

	raw, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return Session{}, ErrNoSession
	}
	if err != nil {
		return Session{}, fmt.Errorf("read session file: %w", err)
	}

	var value Session
	if err := json.Unmarshal(raw, &value); err != nil {
		return Session{}, fmt.Errorf("%w: %v", ErrInvalidSessionFile, err)
	}
	if value.Version != Version || strings.TrimSpace(value.Token) == "" || strings.TrimSpace(value.AuthURL) == "" || value.ExpiresAt <= 0 {
		return Session{}, ErrInvalidSessionFile
	}
	return value, nil
}

// Save writes the session atomically with private permissions. Missing parent
// directories are created with 0700; an existing parent is left untouched.
func Save(path string, value Session) error {
	path = strings.TrimSpace(path)
	if path == "" {
		return errors.New("session file path is required")
	}
	if strings.TrimSpace(value.Token) == "" {
		return errors.New("session token is required")
	}
	if strings.TrimSpace(value.AuthURL) == "" {
		return errors.New("auth URL is required")
	}
	if value.Version == 0 {
		value.Version = Version
	}
	if value.Version != Version {
		return fmt.Errorf("unsupported session file version %d", value.Version)
	}

	parent := filepath.Dir(path)
	if _, err := os.Stat(parent); errors.Is(err, fs.ErrNotExist) {
		if err := os.MkdirAll(parent, dirMode); err != nil {
			return fmt.Errorf("create session directory: %w", err)
		}
	} else if err != nil {
		return fmt.Errorf("inspect session directory: %w", err)
	}

	encoded, err := json.Marshal(value)
	if err != nil {
		return fmt.Errorf("encode session: %w", err)
	}

	temp, err := os.CreateTemp(parent, ".session-*.tmp")
	if err != nil {
		return fmt.Errorf("create temporary session file: %w", err)
	}
	tempPath := temp.Name()
	defer func() {
		_ = temp.Close()
		_ = os.Remove(tempPath)
	}()

	if err := temp.Chmod(fileMode); err != nil {
		return fmt.Errorf("secure temporary session file: %w", err)
	}
	if _, err := temp.Write(append(encoded, '\n')); err != nil {
		return fmt.Errorf("write session: %w", err)
	}
	if err := temp.Sync(); err != nil {
		return fmt.Errorf("sync session: %w", err)
	}
	if err := temp.Close(); err != nil {
		return fmt.Errorf("close session: %w", err)
	}
	if err := os.Rename(tempPath, path); err != nil {
		return fmt.Errorf("replace session file: %w", err)
	}
	// Rename keeps the temporary file's mode. Chmod explicitly so an unusual
	// umask or a platform that ignores CreateTemp permissions still ends 0600.
	if err := os.Chmod(path, fileMode); err != nil {
		return fmt.Errorf("secure session file: %w", err)
	}
	return nil
}

// Remove deletes the saved session. A missing file is not an error.
func Remove(path string) error {
	path = strings.TrimSpace(path)
	if path == "" {
		return errors.New("session file path is required")
	}
	if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return fmt.Errorf("remove session file: %w", err)
	}
	return nil
}
