package password_test

import (
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/services/auth/internal/password"
)

func TestHashStoresSaltedPBKDF2Output(t *testing.T) {
	hasher, err := password.NewWithIterations(1000)
	if err != nil {
		t.Fatalf("NewWithIterations() error = %v", err)
	}

	encoded, err := hasher.Hash("correct horse battery staple")
	if err != nil {
		t.Fatalf("Hash() error = %v", err)
	}
	parts := strings.Split(encoded, "$")
	if len(parts) != 4 {
		t.Fatalf("encoded hash = %q, want four $-separated fields", encoded)
	}
	if parts[0] != "pbkdf2-sha256" {
		t.Fatalf("algorithm = %q, want pbkdf2-sha256", parts[0])
	}
	if parts[1] != "1000" {
		t.Fatalf("iterations = %q, want 1000", parts[1])
	}
	if parts[2] == "" || parts[3] == "" {
		t.Fatalf("encoded hash is missing salt or key: %q", encoded)
	}
	if strings.Contains(encoded, "correct horse") {
		t.Fatal("encoded hash contains the plaintext password")
	}

	ok, err := hasher.Verify(encoded, "correct horse battery staple")
	if err != nil {
		t.Fatalf("Verify() error = %v", err)
	}
	if !ok {
		t.Fatal("Verify() rejected the correct password")
	}

	ok, err = hasher.Verify(encoded, "wrong password")
	if err != nil {
		t.Fatalf("Verify(wrong) error = %v", err)
	}
	if ok {
		t.Fatal("Verify() accepted a wrong password")
	}
}

func TestHashUsesAFreshSaltAndDeliberateDefaultCost(t *testing.T) {
	first, err := password.New().Hash("same password twice")
	if err != nil {
		t.Fatalf("Hash() error = %v", err)
	}
	second, err := password.New().Hash("same password twice")
	if err != nil {
		t.Fatalf("Hash() error = %v", err)
	}
	if first == second {
		t.Fatal("two hashes of the same password are identical; salt was not random")
	}

	if got := strings.Split(first, "$")[1]; got != "600000" {
		t.Fatalf("default iterations = %q, want 600000", got)
	}
}

func TestVerifyRejectsMalformedHashes(t *testing.T) {
	hasher, err := password.NewWithIterations(1000)
	if err != nil {
		t.Fatalf("NewWithIterations() error = %v", err)
	}

	for _, encoded := range []string{
		"",
		"plaintext",
		"pbkdf2-sha256$1000$onlythree",
		"pbkdf2-sha256$notanumber$c2FsdA$a2V5",
		"bcrypt$1000$c2FsdA$a2V5",
		"pbkdf2-sha256$1000$!!!$!!!",
	} {
		if _, err := hasher.Verify(encoded, "password"); err == nil {
			t.Errorf("Verify(%q) accepted a malformed hash", encoded)
		}
	}
}

func TestValidatePasswordLength(t *testing.T) {
	if err := password.Validate("1234567"); err == nil {
		t.Fatal("7-character password was accepted")
	}
	if err := password.Validate("12345678"); err != nil {
		t.Fatalf("8-character password rejected: %v", err)
	}
	if err := password.Validate(strings.Repeat("a", 256)); err != nil {
		t.Fatalf("256-character password rejected: %v", err)
	}
	if err := password.Validate(strings.Repeat("a", 257)); err == nil {
		t.Fatal("257-character password was accepted")
	}
	if err := password.Validate("pässwörd"); err != nil {
		t.Fatalf("unicode password rejected: %v", err)
	}
}
