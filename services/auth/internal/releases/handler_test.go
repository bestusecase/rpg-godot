package releases_test

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/services/auth/internal/releases"
)

type fakeManifest struct {
	Schema        int            `json:"schema"`
	Tag           string         `json:"tag"`
	Artifacts     []fakeArtifact `json:"artifacts"`
	SignatureFile string         `json:"signature_file"`
}

type fakeArtifact struct {
	Name   string `json:"name"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

type fakeSignature struct {
	Schema         int    `json:"schema"`
	Algorithm      string `json:"algorithm"`
	KeyID          string `json:"key_id"`
	ManifestSHA256 string `json:"manifest_sha256"`
	Signature      string `json:"signature"`
}

func writeFakeRelease(t *testing.T) (dir string, publicKey ed25519.PublicKey) {
	t.Helper()
	dir = t.TempDir()
	artifact := []byte("fake linux client artifact")
	if err := os.WriteFile(filepath.Join(dir, "RpgGodot-linux-x86_64"), artifact, 0o644); err != nil {
		t.Fatalf("write artifact: %v", err)
	}
	digest := sha256.Sum256(artifact)
	manifest := fakeManifest{
		Schema: 1,
		Tag:    "v0.4.0",
		Artifacts: []fakeArtifact{{
			Name:   "RpgGodot-linux-x86_64",
			Size:   int64(len(artifact)),
			SHA256: hex.EncodeToString(digest[:]),
		}},
		SignatureFile: "release-manifest.json.sig",
	}
	manifestBytes, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		t.Fatalf("marshal manifest: %v", err)
	}
	manifestBytes = append(manifestBytes, '\n')
	if err := os.WriteFile(filepath.Join(dir, "release-manifest.json"), manifestBytes, 0o644); err != nil {
		t.Fatalf("write manifest: %v", err)
	}

	var privateKey ed25519.PrivateKey
	publicKey, privateKey, err = ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate key: %v", err)
	}
	manifestHash := sha256.Sum256(manifestBytes)
	signature := fakeSignature{
		Schema:         1,
		Algorithm:      "ed25519",
		KeyID:          "test-release-key",
		ManifestSHA256: hex.EncodeToString(manifestHash[:]),
		Signature:      base64.StdEncoding.EncodeToString(ed25519.Sign(privateKey, manifestBytes)),
	}
	signatureBytes, err := json.MarshalIndent(signature, "", "  ")
	if err != nil {
		t.Fatalf("marshal signature: %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, "release-manifest.json.sig"), append(signatureBytes, '\n'), 0o644); err != nil {
		t.Fatalf("write signature: %v", err)
	}
	return dir, publicKey
}

func TestPortalServesSignedReleaseDirectory(t *testing.T) {
	dir, publicKey := writeFakeRelease(t)
	handler, err := releases.New(dir, nil)
	if err != nil {
		t.Fatalf("releases.New() error = %v", err)
	}
	mux := http.NewServeMux()
	mux.Handle(releases.URLPrefix, handler)
	server := httptest.NewServer(mux)
	defer server.Close()

	// The manifest is small and mutable: JSON, revalidated every request.
	response, err := http.Get(server.URL + releases.URLPrefix + "release-manifest.json")
	if err != nil {
		t.Fatalf("GET manifest: %v", err)
	}
	manifestBytes, err := io.ReadAll(response.Body)
	response.Body.Close()
	if err != nil {
		t.Fatalf("read manifest: %v", err)
	}
	if response.StatusCode != http.StatusOK {
		t.Fatalf("manifest status = %d", response.StatusCode)
	}
	if got := response.Header.Get("Content-Type"); got != "application/json" {
		t.Fatalf("manifest Content-Type = %q", got)
	}
	if got := response.Header.Get("Cache-Control"); got != "no-cache, max-age=0, must-revalidate" {
		t.Fatalf("manifest Cache-Control = %q", got)
	}
	if got := response.Header.Get("X-Content-Type-Options"); got != "nosniff" {
		t.Fatalf("X-Content-Type-Options = %q", got)
	}

	// Verify the downloaded signature end to end with the fake test key.
	signatureResponse, err := http.Get(server.URL + releases.URLPrefix + "release-manifest.json.sig")
	if err != nil {
		t.Fatalf("GET signature: %v", err)
	}
	signatureBytes, err := io.ReadAll(signatureResponse.Body)
	signatureResponse.Body.Close()
	if err != nil {
		t.Fatalf("read signature: %v", err)
	}
	var signature fakeSignature
	if err := json.Unmarshal(signatureBytes, &signature); err != nil {
		t.Fatalf("parse signature: %v", err)
	}
	manifestHash := sha256.Sum256(manifestBytes)
	if signature.ManifestSHA256 != hex.EncodeToString(manifestHash[:]) {
		t.Fatal("served manifest SHA-256 does not match the signature")
	}
	rawSignature, err := base64.StdEncoding.DecodeString(signature.Signature)
	if err != nil {
		t.Fatalf("decode signature: %v", err)
	}
	if !ed25519.Verify(publicKey, manifestBytes, rawSignature) {
		t.Fatal("served manifest signature did not verify")
	}

	// The artifact is large and immutable enough to cache briefly.
	artifactResponse, err := http.Get(server.URL + releases.URLPrefix + "RpgGodot-linux-x86_64")
	if err != nil {
		t.Fatalf("GET artifact: %v", err)
	}
	artifactBytes, err := io.ReadAll(artifactResponse.Body)
	artifactResponse.Body.Close()
	if err != nil {
		t.Fatalf("read artifact: %v", err)
	}
	if string(artifactBytes) != "fake linux client artifact" {
		t.Fatalf("artifact body = %q", string(artifactBytes))
	}
	if got := artifactResponse.Header.Get("Content-Type"); got != "application/octet-stream" {
		t.Fatalf("artifact Content-Type = %q", got)
	}
	if got := artifactResponse.Header.Get("Cache-Control"); got != "public, max-age=3600" {
		t.Fatalf("artifact Cache-Control = %q", got)
	}
	artifactHash := sha256.Sum256(artifactBytes)
	if signature.ManifestSHA256 == "" || hex.EncodeToString(artifactHash[:]) == "" {
		t.Fatal("artifact hash was not computed")
	}
}

func TestPortalReleaseHandlerRejectsUnsafeRequests(t *testing.T) {
	dir, _ := writeFakeRelease(t)
	handler, err := releases.New(dir, nil)
	if err != nil {
		t.Fatalf("releases.New() error = %v", err)
	}

	cases := []struct {
		name   string
		method string
		target string
		status int
	}{
		{"post", http.MethodPost, releases.URLPrefix + "release-manifest.json", http.StatusMethodNotAllowed},
		{"missing", http.MethodGet, releases.URLPrefix + "missing.bin", http.StatusNotFound},
		{"directory", http.MethodGet, releases.URLPrefix, http.StatusNotFound},
		{"traversal", http.MethodGet, releases.URLPrefix + "../secret", http.StatusNotFound},
		{"nested traversal", http.MethodGet, releases.URLPrefix + "v1/../../secret", http.StatusNotFound},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			request := httptest.NewRequest(tc.method, "http://portal.example"+tc.target, nil)
			recorder := httptest.NewRecorder()
			handler.ServeHTTP(recorder, request)
			if recorder.Code != tc.status {
				t.Fatalf("status = %d, want %d (body %q)", recorder.Code, tc.status, recorder.Body.String())
			}
			if tc.status == http.StatusMethodNotAllowed && recorder.Header().Get("Allow") != "GET, HEAD" {
				t.Fatalf("Allow = %q", recorder.Header().Get("Allow"))
			}
		})
	}
}

func TestPortalReleaseHandlerRequiresDirectory(t *testing.T) {
	if _, err := releases.New("", nil); err == nil {
		t.Fatal("empty release directory was accepted")
	}
	file := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(file, []byte("x"), 0o600); err != nil {
		t.Fatalf("write file: %v", err)
	}
	if _, err := releases.New(file, nil); err == nil {
		t.Fatal("release directory pointing at a file was accepted")
	}
}

func TestHeadServesHeadersWithoutBody(t *testing.T) {
	dir, _ := writeFakeRelease(t)
	handler, err := releases.New(dir, nil)
	if err != nil {
		t.Fatalf("releases.New() error = %v", err)
	}
	request := httptest.NewRequest(http.MethodHead, "http://portal.example"+releases.URLPrefix+"release-manifest.json", nil)
	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, request)
	if recorder.Code != http.StatusOK {
		t.Fatalf("status = %d", recorder.Code)
	}
	if recorder.Body.Len() != 0 {
		t.Fatalf("HEAD returned a body: %q", recorder.Body.String())
	}
	if !strings.Contains(recorder.Header().Get("Content-Type"), "application/json") {
		t.Fatalf("Content-Type = %q", recorder.Header().Get("Content-Type"))
	}
}
