// Package password hashes and verifies account passwords.
//
// The stored format is a self-describing PBKDF2-HMAC-SHA256 string:
//
//	pbkdf2-sha256$<iterations>$<base64 salt>$<base64 derived key>
//
// Only this encoded value is persisted. Plaintext passwords, salts used by a
// caller, and derived keys never reach logs. Verification is constant-time with
// respect to the derived key. The default work factor is deliberately expensive;
// tests construct a cheaper hasher explicitly instead of weakening production.
package password

import (
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	// DefaultIterations is the production PBKDF2 work factor. OWASP recommends
	// 600,000 iterations for PBKDF2-HMAC-SHA256.
	DefaultIterations = 600_000

	algorithm  = "pbkdf2-sha256"
	saltLength = 16
	keyLength  = 32

	// MinLength and MaxLength are inclusive password character counts.
	MinLength = 8
	MaxLength = 256
)

var (
	// ErrTooShort means the password has fewer than MinLength characters.
	ErrTooShort = fmt.Errorf("password must be at least %d characters", MinLength)
	// ErrTooLong means the password has more than MaxLength characters.
	ErrTooLong = fmt.Errorf("password must be at most %d characters", MaxLength)
)

// Hasher applies PBKDF2-HMAC-SHA256 with a fixed iteration count. It is safe
// for concurrent use.
type Hasher struct {
	iterations int
}

// New returns a Hasher with the production work factor.
func New() *Hasher {
	return &Hasher{iterations: DefaultIterations}
}

// NewWithIterations returns a Hasher with an explicit work factor. Tests use a
// low value to keep the suite fast; production code should use New.
func NewWithIterations(iterations int) (*Hasher, error) {
	if iterations < 1 {
		return nil, errors.New("password hash iterations must be positive")
	}
	return &Hasher{iterations: iterations}, nil
}

// Validate checks the password length. Length is measured in characters, not
// bytes, so a non-ASCII password is judged by what the player typed.
func Validate(plaintext string) error {
	length := utf8.RuneCountInString(plaintext)
	switch {
	case length < MinLength:
		return ErrTooShort
	case length > MaxLength:
		return ErrTooLong
	default:
		return nil
	}
}

// Hash derives a salted key and returns the encoded, storable representation.
func (h *Hasher) Hash(plaintext string) (string, error) {
	salt := make([]byte, saltLength)
	if _, err := rand.Read(salt); err != nil {
		return "", fmt.Errorf("generate password salt: %w", err)
	}

	key, err := pbkdf2.Key(sha256.New, plaintext, salt, h.iterations, keyLength)
	if err != nil {
		return "", fmt.Errorf("derive password key: %w", err)
	}

	encoding := base64.RawStdEncoding
	return fmt.Sprintf("%s$%d$%s$%s",
		algorithm,
		h.iterations,
		encoding.EncodeToString(salt),
		encoding.EncodeToString(key),
	), nil
}

// Verify reports whether plaintext matches encoded. A malformed encoding is an
// error; a well-formed encoding with the wrong password returns false, nil.
func (h *Hasher) Verify(encoded, plaintext string) (bool, error) {
	parts := strings.Split(encoded, "$")
	if len(parts) != 4 {
		return false, errors.New("malformed password hash: wrong field count")
	}
	if parts[0] != algorithm {
		return false, fmt.Errorf("unsupported password hash algorithm %q", parts[0])
	}

	iterations, err := strconv.Atoi(parts[1])
	if err != nil || iterations < 1 {
		return false, errors.New("malformed password hash: invalid iterations")
	}

	encoding := base64.RawStdEncoding
	salt, err := encoding.DecodeString(parts[2])
	if err != nil || len(salt) == 0 {
		return false, errors.New("malformed password hash: invalid salt")
	}
	want, err := encoding.DecodeString(parts[3])
	if err != nil || len(want) == 0 {
		return false, errors.New("malformed password hash: invalid key")
	}

	got, err := pbkdf2.Key(sha256.New, plaintext, salt, iterations, len(want))
	if err != nil {
		return false, fmt.Errorf("derive password key: %w", err)
	}
	return subtle.ConstantTimeCompare(got, want) == 1, nil
}
