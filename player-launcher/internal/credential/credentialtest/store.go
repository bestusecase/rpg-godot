// Package credentialtest provides an in-memory credential.Store for tests.
//
// It records only operation names, never credential values, so a test can
// assert what the launcher asked the store to do without keeping a second copy
// of a secret.
package credentialtest

import (
	"context"
	"sync"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential"
)

// Store is an in-memory credential.Store with injectable failures.
type Store struct {
	// SaveErr, LoadErr, and DeleteErr make the matching operation fail before
	// touching the saved value.
	SaveErr   error
	LoadErr   error
	DeleteErr error

	mu    sync.Mutex
	value credential.Credential
	saved bool
	calls []string
}

// New returns an empty fake store.
func New() *Store { return &Store{} }

// Save stores the credential unless SaveErr is set.
func (s *Store) Save(ctx context.Context, value credential.Credential) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.calls = append(s.calls, "Save")
	if s.SaveErr != nil {
		return s.SaveErr
	}
	s.value = value
	s.saved = true
	return nil
}

// Load returns the stored credential or credential.ErrNotFound.
func (s *Store) Load(ctx context.Context) (credential.Credential, error) {
	if err := ctx.Err(); err != nil {
		return credential.Credential{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.calls = append(s.calls, "Load")
	if s.LoadErr != nil {
		return credential.Credential{}, s.LoadErr
	}
	if !s.saved {
		return credential.Credential{}, credential.ErrNotFound
	}
	return s.value, nil
}

// Delete forgets the credential. It is idempotent unless DeleteErr is set.
func (s *Store) Delete(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.calls = append(s.calls, "Delete")
	if s.DeleteErr != nil {
		return s.DeleteErr
	}
	s.value = credential.Credential{}
	s.saved = false
	return nil
}

// Saved returns the stored credential and whether one is present.
func (s *Store) Saved() (credential.Credential, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.value, s.saved
}

// Calls returns the recorded operation names in order.
func (s *Store) Calls() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]string, len(s.calls))
	copy(out, s.calls)
	return out
}
