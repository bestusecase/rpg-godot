// Package credential is the player launcher's port to the operating-system
// credential store.
//
// A remembered password is opt-in. The launcher never writes it to a file: on
// Windows the store is Credential Manager (CredWriteW/CredReadW/CredDeleteW),
// and on Linux it is the Secret Service through secret-tool with the secret on
// standard input. One record is kept for the current operating-system user: the
// account email, the auth base URL, and the password, so `run --mode online`
// can sign in again without prompting.
//
// Secrets must never be logged, placed in process arguments, or included in
// error text. Implementations return errors that describe the operation and the
// store, never the record.
package credential

import (
	"context"
	"encoding/json"
	"errors"
)

const schemaVersion = 1

var (
	// ErrNotFound means no remembered password is saved for this user.
	ErrNotFound = errors.New("no remembered password is saved")
	// ErrUnavailable means the operating-system credential store cannot be
	// used on this machine.
	ErrUnavailable = errors.New("operating-system credential store is unavailable")
	// ErrInvalidRecord means a saved record is malformed or incomplete.
	ErrInvalidRecord = errors.New("remembered password record is invalid")
)

// Credential is one remembered login. Password is secret.
type Credential struct {
	Email    string
	AuthURL  string
	Password string
}

// String redacts the password so accidental formatting cannot leak it.
func (c Credential) String() string {
	return "credential{email=" + c.Email + ", auth_url=" + c.AuthURL + ", password=<redacted>}"
}

// GoString redacts the password for the %#v verb as well.
func (c Credential) GoString() string {
	return c.String()
}

// Store is the platform credential-store port. Implementations must never log
// the credential and never pass the password in process arguments.
type Store interface {
	// Save replaces the current user's remembered credential.
	Save(ctx context.Context, credential Credential) error
	// Load returns the remembered credential or ErrNotFound.
	Load(ctx context.Context) (Credential, error)
	// Delete removes the remembered credential. It is idempotent and returns
	// nil when no credential is saved.
	Delete(ctx context.Context) error
}

// New returns the operating-system credential store.
func New() Store { return newStore() }

type record struct {
	Version  int    `json:"version"`
	Email    string `json:"email"`
	AuthURL  string `json:"auth_url"`
	Password string `json:"password"`
}

func encode(value Credential) ([]byte, error) {
	if value.Email == "" || value.AuthURL == "" || value.Password == "" {
		return nil, ErrInvalidRecord
	}
	return json.Marshal(record{
		Version:  schemaVersion,
		Email:    value.Email,
		AuthURL:  value.AuthURL,
		Password: value.Password,
	})
}

func decode(raw []byte) (Credential, error) {
	var stored record
	if err := json.Unmarshal(raw, &stored); err != nil {
		return Credential{}, ErrInvalidRecord
	}
	if stored.Version != schemaVersion ||
		stored.Email == "" || stored.AuthURL == "" || stored.Password == "" {
		return Credential{}, ErrInvalidRecord
	}
	return Credential{
		Email:    stored.Email,
		AuthURL:  stored.AuthURL,
		Password: stored.Password,
	}, nil
}
