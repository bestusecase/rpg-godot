package release

import (
	"bytes"
	"crypto/ed25519"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"strings"
)

// TrustedKey is one embedded release verification key. PublicKey is the raw
// 32-byte ed25519 public key encoded as base64 (or a PEM public key block).
type TrustedKey struct {
	ID        string
	PublicKey string
	// TestOnly keys are accepted by package tests and local tooling but are
	// rejected by Verify, so a development key can never ship as a trust
	// anchor for a real release.
	TestOnly bool
}

// ParsePrivateKey accepts a PEM PKCS#8 ed25519 private key, raw base64 of a
// 32-byte seed, raw base64 of a 64-byte private key, or the same bytes as hex.
// Errors never include key material.
func ParsePrivateKey(raw []byte) (ed25519.PrivateKey, error) {
	text := strings.TrimSpace(string(raw))
	if text == "" {
		return nil, errors.New("signing key is empty")
	}

	if strings.Contains(text, "-----BEGIN") {
		block, _ := pem.Decode([]byte(text))
		if block == nil {
			return nil, errors.New("signing key PEM block is malformed")
		}
		switch block.Type {
		case "PRIVATE KEY":
			parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
			if err != nil {
				return nil, errors.New("signing key is not a valid PKCS#8 private key")
			}
			key, ok := parsed.(ed25519.PrivateKey)
			if !ok {
				return nil, errors.New("signing key is not an ed25519 private key")
			}
			return key, nil
		case "ED25519 PRIVATE KEY":
			return privateKeyFromSeed(block.Bytes)
		default:
			return nil, fmt.Errorf("unsupported signing key PEM type %q (want PRIVATE KEY)", block.Type)
		}
	}

	decoded, err := decodeBase64OrHex(text)
	if err != nil {
		return nil, errors.New("signing key is neither PEM, base64, nor hex")
	}
	switch len(decoded) {
	case ed25519.SeedSize:
		return privateKeyFromSeed(decoded)
	case ed25519.PrivateKeySize:
		return ed25519.PrivateKey(decoded), nil
	default:
		return nil, fmt.Errorf("signing key has %d bytes; want a %d-byte seed or %d-byte ed25519 key",
			len(decoded), ed25519.SeedSize, ed25519.PrivateKeySize)
	}
}

func privateKeyFromSeed(seed []byte) (ed25519.PrivateKey, error) {
	if len(seed) != ed25519.SeedSize {
		return nil, fmt.Errorf("ed25519 seed has %d bytes; want %d", len(seed), ed25519.SeedSize)
	}
	return ed25519.NewKeyFromSeed(seed), nil
}

// ParsePublicKey accepts a PEM PKIX public key, base64 of the raw 32-byte
// ed25519 public key, or the same bytes as hex.
func ParsePublicKey(raw []byte) (ed25519.PublicKey, error) {
	text := strings.TrimSpace(string(raw))
	if text == "" {
		return nil, errors.New("public key is empty")
	}

	if strings.Contains(text, "-----BEGIN") {
		block, _ := pem.Decode([]byte(text))
		if block == nil {
			return nil, errors.New("public key PEM block is malformed")
		}
		if block.Type != "PUBLIC KEY" {
			return nil, fmt.Errorf("unsupported public key PEM type %q (want PUBLIC KEY)", block.Type)
		}
		parsed, err := x509.ParsePKIXPublicKey(block.Bytes)
		if err != nil {
			return nil, errors.New("public key is not a valid PKIX public key")
		}
		key, ok := parsed.(ed25519.PublicKey)
		if !ok {
			return nil, errors.New("public key is not an ed25519 public key")
		}
		return key, nil
	}

	decoded, err := decodeBase64OrHex(text)
	if err != nil {
		return nil, errors.New("public key is neither PEM, base64, nor hex")
	}
	if len(decoded) != ed25519.PublicKeySize {
		return nil, fmt.Errorf("public key has %d bytes; want %d", len(decoded), ed25519.PublicKeySize)
	}
	return ed25519.PublicKey(decoded), nil
}

// PublicKeyBase64 returns the canonical raw base64 form embedded in the
// launcher trust store.
func PublicKeyBase64(publicKey ed25519.PublicKey) string {
	return base64.StdEncoding.EncodeToString(publicKey)
}

// MatchesTrustedKey reports whether publicKey equals any key in keys. It is
// the release-time guard that refuses to sign with a key the shipped launcher
// does not trust.
func MatchesTrustedKey(publicKey ed25519.PublicKey, keys []TrustedKey) (TrustedKey, bool) {
	for _, key := range keys {
		expected, err := ParsePublicKey([]byte(key.PublicKey))
		if err != nil {
			continue
		}
		if bytes.Equal(expected, publicKey) {
			return key, true
		}
	}
	return TrustedKey{}, false
}

// ProductionTrustedKeys returns the non-test keys. An empty result means the
// operator has not provisioned the production public key yet.
func ProductionTrustedKeys(keys []TrustedKey) []TrustedKey {
	production := make([]TrustedKey, 0, len(keys))
	for _, key := range keys {
		if !key.TestOnly {
			production = append(production, key)
		}
	}
	return production
}

func decodeBase64OrHex(text string) ([]byte, error) {
	if decoded, err := base64.StdEncoding.DecodeString(text); err == nil {
		return decoded, nil
	}
	if decoded, err := base64.RawStdEncoding.DecodeString(text); err == nil {
		return decoded, nil
	}
	if decoded, err := hex.DecodeString(text); err == nil {
		return decoded, nil
	}
	return nil, errors.New("not base64 or hex")
}

func encodeBase64(raw []byte) string {
	return base64.StdEncoding.EncodeToString(raw)
}

func decodeBase64(text string) ([]byte, error) {
	if decoded, err := base64.StdEncoding.DecodeString(text); err == nil {
		return decoded, nil
	}
	return base64.RawStdEncoding.DecodeString(text)
}
