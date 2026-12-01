package backup

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

const (
	// CurrentManifestVersion versions the encrypted payload and its manifest.
	CurrentManifestVersion = 1

	// DefaultKeyEnv is the environment variable that may carry the key inline.
	DefaultKeyEnv = "RPG_BACKUP_KEY"
	// KeyFileEnv names an alternative key file path.
	KeyFileEnv = "RPG_BACKUP_KEY_FILE"
	// WebhookEnv names an alert webhook URL, useful when the URL itself is a
	// secret and should not live in ops.json.
	WebhookEnv = "RPG_BACKUP_ALERT_WEBHOOK"

	encryptionInfo     = "rpg-godot backup encryption v1"
	authenticationInfo = "rpg-godot backup authentication v1"
	keyBytes           = 32
	nonceBytes         = 16
	tagBytes           = sha256.Size
	headerBytes        = 8 + 8 + nonceBytes
	maxManifestBytes   = 1 << 20
)

var magic = []byte("RPGBAK01")

// ErrWrongKey means decryption authentication failed. A corrupt file produces
// the same failure because the authentication tag covers the whole ciphertext.
var ErrWrongKey = errors.New("backup authentication failed: wrong key or corrupt backup")

// ErrCorrupt means the file is not a recognised backup container.
var ErrCorrupt = errors.New("backup file is corrupt or not a recognised rpg-godot backup")

// Key is a 32-byte backup encryption key. Its material is deliberately
// unexported and it has no JSON representation, so it cannot be logged by
// accident.
type Key struct {
	material [keyBytes]byte
	id       [8]byte
}

// KeyID is the non-secret fingerprint recorded in backups and reports.
func (k Key) KeyID() string {
	return hex.EncodeToString(k.id[:])
}

// String prevents accidental disclosure through fmt.
func (k Key) String() string { return "backup-key(" + k.KeyID() + ")" }

// GoString prevents accidental disclosure through %#v.
func (k Key) GoString() string { return k.String() }

// LoadKey resolves the key from a direct value, an environment variable, or a
// file, in that order. It never returns the key material in an error.
func LoadKey(keyFile, envName string, direct []byte) (Key, error) {
	if len(direct) > 0 {
		return parseKey(string(direct))
	}
	if strings.TrimSpace(envName) == "" {
		envName = DefaultKeyEnv
	}
	if value := strings.TrimSpace(os.Getenv(envName)); value != "" {
		return parseKey(value)
	}
	if value := strings.TrimSpace(os.Getenv(KeyFileEnv)); value != "" {
		keyFile = value
	}
	if strings.TrimSpace(keyFile) != "" {
		raw, err := os.ReadFile(keyFile)
		if err != nil {
			return Key{}, fmt.Errorf("read backup key file: %w", err)
		}
		return parseKey(string(raw))
	}
	return Key{}, fmt.Errorf(
		"backup encryption key is not configured (set %s or key_file/%s)",
		DefaultKeyEnv, KeyFileEnv,
	)
}

func parseKey(value string) (Key, error) {
	// A raw 32-byte key is valid. Strip only a trailing line ending so
	// `openssl rand 32 > key` (no newline) and `echo` (one newline) both work
	// without corrupting a key that happens to start or end with a space.
	raw := strings.TrimRight(value, "\r\n")
	if len(raw) == keyBytes {
		return keyFromMaterial([]byte(raw))
	}
	value = strings.TrimSpace(value)
	if value == "" {
		return Key{}, errors.New("backup encryption key is empty")
	}
	var material []byte
	switch {
	case len(value) == len(hex.EncodeToString(make([]byte, keyBytes))):
		decoded, err := hex.DecodeString(value)
		if err != nil {
			return Key{}, errors.New("backup encryption key is not valid hex")
		}
		material = decoded
	default:
		for _, encoding := range []*base64.Encoding{
			base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding,
		} {
			decoded, err := encoding.DecodeString(value)
			if err == nil && len(decoded) == keyBytes {
				material = decoded
				break
			}
		}
	}
	if len(material) != keyBytes {
		return Key{}, fmt.Errorf(
			"backup encryption key must decode to %d bytes (got %d)",
			keyBytes, len(material),
		)
	}
	return keyFromMaterial(material)
}

func keyFromMaterial(material []byte) (Key, error) {
	if len(material) != keyBytes {
		return Key{}, fmt.Errorf(
			"backup encryption key must decode to %d bytes (got %d)",
			keyBytes, len(material),
		)
	}
	var key Key
	copy(key.material[:], material)
	sum := sha256.Sum256(material)
	copy(key.id[:], sum[:len(key.id)])
	return key, nil
}

type encryptedHeader struct {
	keyID [8]byte
	nonce [nonceBytes]byte
}

func deriveKeys(key Key) (encryptionKey, authenticationKey []byte) {
	encryptionKey = hmacSHA256(key.material[:], []byte(encryptionInfo))
	authenticationKey = hmacSHA256(key.material[:], []byte(authenticationInfo))
	return encryptionKey, authenticationKey
}

func hmacSHA256(key, message []byte) []byte {
	mac := hmac.New(sha256.New, key)
	mac.Write(message)
	return mac.Sum(nil)
}

// encryptPayload writes one authenticated, encrypted backup container. The
// plaintext is a length-prefixed manifest followed by the SQLite database.
func encryptPayload(key Key, plaintext io.Reader, target string, manifest Manifest) (int64, error) {
	manifestBytes, err := manifestJSON(manifest)
	if err != nil {
		return 0, err
	}
	if len(manifestBytes) > maxManifestBytes {
		return 0, errors.New("backup manifest is too large")
	}

	encryptionKey, authenticationKey := deriveKeys(key)
	block, err := aes.NewCipher(encryptionKey)
	if err != nil {
		return 0, fmt.Errorf("initialise backup cipher: %w", err)
	}
	var nonce [nonceBytes]byte
	if _, err := io.ReadFull(rand.Reader, nonce[:]); err != nil {
		return 0, fmt.Errorf("generate backup nonce: %w", err)
	}
	header := make([]byte, 0, headerBytes)
	header = append(header, magic...)
	header = append(header, key.id[:]...)
	header = append(header, nonce[:]...)

	file, err := os.OpenFile(target, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return 0, fmt.Errorf("create encrypted backup: %w", err)
	}
	cleanup := func() {
		_ = file.Close()
		_ = os.Remove(target)
	}
	mac := hmac.New(sha256.New, authenticationKey)
	if _, err := file.Write(header); err != nil {
		cleanup()
		return 0, fmt.Errorf("write backup header: %w", err)
	}
	if _, err := mac.Write(header); err != nil {
		cleanup()
		return 0, fmt.Errorf("authenticate backup header: %w", err)
	}

	ciphertext := &cipher.StreamWriter{
		S: cipher.NewCTR(block, nonce[:]),
		W: io.MultiWriter(file, mac),
	}
	if _, err := ciphertext.Write(manifestLengthPrefix(len(manifestBytes))); err != nil {
		cleanup()
		return 0, fmt.Errorf("write backup payload: %w", err)
	}
	payload := io.MultiReader(bytes.NewReader(manifestBytes), plaintext)
	if _, err := io.Copy(ciphertext, payload); err != nil {
		cleanup()
		return 0, fmt.Errorf("encrypt backup database: %w", err)
	}
	if _, err := file.Write(mac.Sum(nil)); err != nil {
		cleanup()
		return 0, fmt.Errorf("write backup authentication tag: %w", err)
	}
	if err := file.Sync(); err != nil {
		cleanup()
		return 0, fmt.Errorf("sync encrypted backup: %w", err)
	}
	if err := file.Close(); err != nil {
		_ = os.Remove(target)
		return 0, fmt.Errorf("close encrypted backup: %w", err)
	}
	info, err := os.Stat(target)
	if err != nil {
		return 0, fmt.Errorf("stat encrypted backup: %w", err)
	}
	return info.Size(), nil
}

// decryptPayload authenticates and decrypts a container into scratchDir,
// returning the embedded manifest and the restored plaintext database path.
// The ciphertext is authenticated before any plaintext is written.
func decryptPayload(key Key, encryptedPath, scratchDir string) (Manifest, string, error) {
	file, err := os.Open(encryptedPath)
	if err != nil {
		return Manifest{}, "", fmt.Errorf("open encrypted backup: %w", err)
	}
	defer file.Close()

	header := make([]byte, headerBytes)
	if _, err := io.ReadFull(file, header); err != nil {
		return Manifest{}, "", fmt.Errorf("%w: truncated header", ErrCorrupt)
	}
	if !bytes.Equal(header[:len(magic)], magic) {
		return Manifest{}, "", ErrCorrupt
	}
	var storedKeyID [8]byte
	copy(storedKeyID[:], header[len(magic):len(magic)+len(storedKeyID)])
	if !hmac.Equal(storedKeyID[:], key.id[:]) {
		return Manifest{}, "", ErrWrongKey
	}
	nonce := header[len(magic)+len(storedKeyID):]

	info, err := file.Stat()
	if err != nil {
		return Manifest{}, "", fmt.Errorf("stat encrypted backup: %w", err)
	}
	ciphertextLength := info.Size() - int64(headerBytes) - int64(tagBytes)
	if ciphertextLength <= 0 {
		return Manifest{}, "", fmt.Errorf("%w: truncated ciphertext", ErrCorrupt)
	}

	encryptionKey, authenticationKey := deriveKeys(key)
	block, err := aes.NewCipher(encryptionKey)
	if err != nil {
		return Manifest{}, "", fmt.Errorf("initialise backup cipher: %w", err)
	}

	ciphertextFile, err := os.CreateTemp(scratchDir, "ciphertext-*")
	if err != nil {
		return Manifest{}, "", fmt.Errorf("create scratch ciphertext: %w", err)
	}
	ciphertextPath := ciphertextFile.Name()
	defer os.Remove(ciphertextPath)

	mac := hmac.New(sha256.New, authenticationKey)
	if _, err := mac.Write(header); err != nil {
		_ = ciphertextFile.Close()
		return Manifest{}, "", fmt.Errorf("authenticate backup header: %w", err)
	}
	if _, err := io.Copy(io.MultiWriter(ciphertextFile, mac), io.LimitReader(file, ciphertextLength)); err != nil {
		_ = ciphertextFile.Close()
		return Manifest{}, "", fmt.Errorf("read encrypted backup: %w", err)
	}
	tag := make([]byte, tagBytes)
	if _, err := io.ReadFull(file, tag); err != nil {
		_ = ciphertextFile.Close()
		return Manifest{}, "", fmt.Errorf("%w: truncated authentication tag", ErrCorrupt)
	}
	if !hmac.Equal(tag, mac.Sum(nil)) {
		_ = ciphertextFile.Close()
		return Manifest{}, "", ErrWrongKey
	}
	if _, err := ciphertextFile.Seek(0, io.SeekStart); err != nil {
		_ = ciphertextFile.Close()
		return Manifest{}, "", fmt.Errorf("rewind scratch ciphertext: %w", err)
	}

	plaintext := &cipher.StreamReader{
		S: cipher.NewCTR(block, nonce),
		R: ciphertextFile,
	}
	lengthPrefix := make([]byte, 8)
	if _, err := io.ReadFull(plaintext, lengthPrefix); err != nil {
		_ = ciphertextFile.Close()
		return Manifest{}, "", fmt.Errorf("%w: missing manifest length", ErrCorrupt)
	}
	manifestLength := binary.BigEndian.Uint64(lengthPrefix)
	if manifestLength == 0 || manifestLength > maxManifestBytes {
		_ = ciphertextFile.Close()
		return Manifest{}, "", fmt.Errorf("%w: invalid manifest length", ErrCorrupt)
	}
	manifestBytes := make([]byte, manifestLength)
	if _, err := io.ReadFull(plaintext, manifestBytes); err != nil {
		_ = ciphertextFile.Close()
		return Manifest{}, "", fmt.Errorf("%w: truncated manifest", ErrCorrupt)
	}
	var manifest Manifest
	if err := decodeManifest(manifestBytes, &manifest); err != nil {
		_ = ciphertextFile.Close()
		return Manifest{}, "", err
	}
	if manifest.ManifestVersion != CurrentManifestVersion {
		_ = ciphertextFile.Close()
		return Manifest{}, "", fmt.Errorf("unsupported backup manifest version %d", manifest.ManifestVersion)
	}

	restoredPath := filepath.Join(scratchDir, "restored.db")
	restored, err := os.OpenFile(restoredPath, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		_ = ciphertextFile.Close()
		return Manifest{}, "", fmt.Errorf("create scratch database: %w", err)
	}
	written, copyErr := io.Copy(restored, plaintext)
	closeErr := restored.Close()
	_ = ciphertextFile.Close()
	if copyErr != nil {
		_ = os.Remove(restoredPath)
		return Manifest{}, "", fmt.Errorf("decrypt backup database: %w", copyErr)
	}
	if closeErr != nil {
		_ = os.Remove(restoredPath)
		return Manifest{}, "", fmt.Errorf("close scratch database: %w", closeErr)
	}
	if written == 0 {
		_ = os.Remove(restoredPath)
		return Manifest{}, "", fmt.Errorf("%w: empty database payload", ErrCorrupt)
	}
	return manifest, restoredPath, nil
}

func manifestLengthPrefix(length int) []byte {
	prefix := make([]byte, 8)
	binary.BigEndian.PutUint64(prefix, uint64(length))
	return prefix
}
