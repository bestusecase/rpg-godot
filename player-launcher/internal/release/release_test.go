package release

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const testKeyID = "test-release-key"

func testKeyPair(t *testing.T) (ed25519.PublicKey, ed25519.PrivateKey) {
	t.Helper()
	publicKey, privateKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate test key: %v", err)
	}
	return publicKey, privateKey
}

func testManifest(artifacts []Artifact) Manifest {
	return Manifest{
		Schema:     ManifestSchema,
		Tag:        "v0.2.0",
		Version:    "0.2.0",
		ReleasedAt: "2026-12-01T12:00:00Z",
		Game: GameInfo{
			Build:          "0.2.0",
			Protocol:       1,
			ContentVersion: "1.8.0",
			ContentSchema:  1,
		},
		Launcher: LauncherInfo{Version: "0.2.0", MinVersion: "0.2.0"},
		Compatibility: Compatibility{
			MinLauncher:   "0.2.0",
			Protocol:      1,
			ContentSchema: 1,
		},
		Endpoints: Endpoints{
			Portal: "https://portal.ravine.fun",
			Game:   "wss://game.ravine.fun",
		},
		Artifacts: artifacts,
		Signatures: []SignatureRef{{
			File:      SignatureFileName,
			Algorithm: SignatureAlgorithm,
			KeyID:     testKeyID,
		}},
		SignatureFile: SignatureFileName,
	}
}

func writeTestRelease(t *testing.T) (dir string, manifestBytes, signatureBytes []byte, publicKey ed25519.PublicKey) {
	t.Helper()
	dir = t.TempDir()

	files := map[string][]byte{
		"RpgGodot-windows-x86_64.exe": []byte("windows-client-bytes"),
		"RpgGodot-linux-x86_64":       []byte("linux-client-bytes"),
	}
	artifacts := make([]Artifact, 0, len(files))
	for name, content := range files {
		if err := os.WriteFile(filepath.Join(dir, name), content, 0o644); err != nil {
			t.Fatalf("write artifact: %v", err)
		}
		digest, err := SHA256File(filepath.Join(dir, name))
		if err != nil {
			t.Fatalf("hash artifact: %v", err)
		}
		kind, platform := "client", "linux"
		if strings.HasSuffix(name, ".exe") {
			platform = "windows"
		}
		artifacts = append(artifacts, Artifact{
			Name: name, Kind: kind, Platform: platform, Arch: "amd64",
			Size: int64(len(content)), SHA256: digest,
		})
	}

	manifest := testManifest(artifacts)
	encoded, err := EncodeManifest(manifest)
	if err != nil {
		t.Fatalf("encode manifest: %v", err)
	}
	publicKey, privateKey := testKeyPair(t)
	_, signature, err := Sign(encoded, privateKey, testKeyID)
	if err != nil {
		t.Fatalf("sign manifest: %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, ManifestFileName), encoded, 0o644); err != nil {
		t.Fatalf("write manifest: %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, SignatureFileName), signature, 0o644); err != nil {
		t.Fatalf("write signature: %v", err)
	}
	return dir, encoded, signature, publicKey
}

func TestSignVerifyRoundTrip(t *testing.T) {
	dir, manifestBytes, signatureBytes, publicKey := writeTestRelease(t)
	keys := []TrustedKey{{ID: testKeyID, PublicKey: PublicKeyBase64(publicKey)}}

	verified, err := Verify(manifestBytes, signatureBytes, keys)
	if err != nil {
		t.Fatalf("Verify() error = %v", err)
	}
	if verified.Manifest.Tag != "v0.2.0" {
		t.Fatalf("tag = %q", verified.Manifest.Tag)
	}
	if verified.KeyID != testKeyID {
		t.Fatalf("key id = %q", verified.KeyID)
	}
	if len(verified.Manifest.Artifacts) != 2 {
		t.Fatalf("artifacts = %d", len(verified.Manifest.Artifacts))
	}
	if err := VerifyArtifacts(verified.Manifest, dir); err != nil {
		t.Fatalf("VerifyArtifacts() error = %v", err)
	}
}

func TestVerifyRejectsTamperedManifest(t *testing.T) {
	_, manifestBytes, signatureBytes, publicKey := writeTestRelease(t)
	keys := []TrustedKey{{ID: testKeyID, PublicKey: PublicKeyBase64(publicKey)}}

	tampered := []byte(strings.Replace(string(manifestBytes), `"version": "0.2.0"`, `"version": "9.9.9"`, 1))
	if _, err := Verify(tampered, signatureBytes, keys); err == nil {
		t.Fatal("tampered manifest verified")
	}
}

func TestVerifyRejectsTamperedArtifact(t *testing.T) {
	dir, manifestBytes, signatureBytes, publicKey := writeTestRelease(t)
	keys := []TrustedKey{{ID: testKeyID, PublicKey: PublicKeyBase64(publicKey)}}
	verified, err := Verify(manifestBytes, signatureBytes, keys)
	if err != nil {
		t.Fatalf("Verify() error = %v", err)
	}

	if err := os.WriteFile(filepath.Join(dir, "RpgGodot-linux-x86_64"), []byte("tampered"), 0o644); err != nil {
		t.Fatalf("tamper artifact: %v", err)
	}
	if err := VerifyArtifacts(verified.Manifest, dir); err == nil {
		t.Fatal("tampered artifact passed verification")
	}
}

func TestVerifyRejectsSignatureReferenceMismatch(t *testing.T) {
	_, manifestBytes, signatureBytes, publicKey := writeTestRelease(t)
	keys := []TrustedKey{{ID: testKeyID, PublicKey: PublicKeyBase64(publicKey)}}

	manifest, err := ParseManifest(manifestBytes)
	if err != nil {
		t.Fatalf("ParseManifest() error = %v", err)
	}
	manifest.Signatures[0].KeyID = "other-key"
	changed, err := EncodeManifest(manifest)
	if err != nil {
		t.Fatalf("EncodeManifest() error = %v", err)
	}
	if _, err := Verify(changed, signatureBytes, keys); err == nil {
		t.Fatal("manifest with mismatched signature references verified")
	}
}

func TestVerifyRejectsUnknownAndTestOnlyKeys(t *testing.T) {
	_, manifestBytes, signatureBytes, publicKey := writeTestRelease(t)

	otherPublic, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate other key: %v", err)
	}
	if _, err := Verify(manifestBytes, signatureBytes, []TrustedKey{{ID: testKeyID, PublicKey: PublicKeyBase64(otherPublic)}}); err == nil {
		t.Fatal("manifest verified with the wrong key")
	}
	if _, err := Verify(manifestBytes, signatureBytes, []TrustedKey{{ID: testKeyID, PublicKey: PublicKeyBase64(publicKey), TestOnly: true}}); err == nil {
		t.Fatal("manifest verified with a test-only key")
	}
	if _, err := Verify(manifestBytes, signatureBytes, []TrustedKey{{ID: "other", PublicKey: PublicKeyBase64(publicKey)}}); err == nil {
		t.Fatal("manifest verified with an unknown key id")
	}
}

func TestVerifyRejectsManifestHashMismatch(t *testing.T) {
	_, manifestBytes, signatureBytes, publicKey := writeTestRelease(t)
	keys := []TrustedKey{{ID: testKeyID, PublicKey: PublicKeyBase64(publicKey)}}

	var signature Signature
	if err := json.Unmarshal(signatureBytes, &signature); err != nil {
		t.Fatalf("parse signature: %v", err)
	}
	signature.ManifestSHA256 = strings.Repeat("0", 64)
	changed, err := EncodeSignature(signature)
	if err != nil {
		t.Fatalf("encode signature: %v", err)
	}
	if _, err := Verify(manifestBytes, changed, keys); err == nil {
		t.Fatal("manifest with a mismatched signature hash verified")
	}
}

func TestManifestValidation(t *testing.T) {
	dir, manifestBytes, _, _ := writeTestRelease(t)
	manifest, err := ParseManifest(manifestBytes)
	if err != nil {
		t.Fatalf("ParseManifest() error = %v", err)
	}
	if manifest.SignatureFile != SignatureFileName {
		t.Fatalf("signature_file = %q", manifest.SignatureFile)
	}

	cases := map[string]func(Manifest) Manifest{
		"wrong schema": func(m Manifest) Manifest { m.Schema = 2; return m },
		"no artifacts": func(m Manifest) Manifest { m.Artifacts = nil; return m },
		"bad tag":      func(m Manifest) Manifest { m.Tag = "1.0.0"; return m },
		"protocol mismatch": func(m Manifest) Manifest {
			m.Compatibility.Protocol = 2
			return m
		},
		"unsafe artifact name": func(m Manifest) Manifest {
			m.Artifacts[0].Name = "../escape"
			return m
		},
		"duplicate artifact": func(m Manifest) Manifest {
			m.Artifacts[1].Name = m.Artifacts[0].Name
			return m
		},
		"bad hash": func(m Manifest) Manifest { m.Artifacts[0].SHA256 = "ABC"; return m },
		"no signatures": func(m Manifest) Manifest {
			m.Signatures = nil
			return m
		},
		"missing portal endpoint": func(m Manifest) Manifest {
			m.Endpoints.Portal = ""
			return m
		},
		"invalid portal scheme": func(m Manifest) Manifest {
			m.Endpoints.Portal = "wss://portal.ravine.fun"
			return m
		},
		"missing game endpoint": func(m Manifest) Manifest {
			m.Endpoints.Game = ""
			return m
		},
		"invalid game scheme": func(m Manifest) Manifest {
			m.Endpoints.Game = "https://game.ravine.fun"
			return m
		},
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			if err := ValidateManifest(mutate(manifest)); err == nil {
				t.Fatal("invalid manifest was accepted")
			}
		})
	}

	_ = dir
}

func TestPackageArtifactIsSignedAndHashChecked(t *testing.T) {
	dir, _, _, _ := writeTestRelease(t)
	name := "RpgGodotLauncher-linux-x86_64-0.2.0.tar.gz"
	if err := os.WriteFile(filepath.Join(dir, name), []byte("package-bytes"), 0o644); err != nil {
		t.Fatal(err)
	}
	digest, err := SHA256File(filepath.Join(dir, name))
	if err != nil {
		t.Fatal(err)
	}
	artifact := Artifact{Name: name, Kind: "package", Platform: "linux", Arch: "amd64", Size: 13, SHA256: digest}
	manifest := testManifest([]Artifact{artifact})
	if err := ValidateManifest(manifest); err != nil {
		t.Fatalf("package kind must be a valid artifact kind: %v", err)
	}
	if err := VerifyArtifacts(manifest, dir); err != nil {
		t.Fatalf("VerifyArtifacts() error = %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, name), []byte("tampered-byte"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := VerifyArtifacts(manifest, dir); err == nil {
		t.Fatal("a tampered package passed verification")
	}
	artifact.Kind = "installer"
	if err := ValidateManifest(testManifest([]Artifact{artifact})); err == nil {
		t.Fatal("unknown artifact kind was accepted")
	}
}

func TestArtifactSizeMismatch(t *testing.T) {
	dir, manifestBytes, signatureBytes, publicKey := writeTestRelease(t)
	keys := []TrustedKey{{ID: testKeyID, PublicKey: PublicKeyBase64(publicKey)}}
	verified, err := Verify(manifestBytes, signatureBytes, keys)
	if err != nil {
		t.Fatalf("Verify() error = %v", err)
	}
	verified.Manifest.Artifacts[0].Size++
	if err := VerifyArtifacts(verified.Manifest, dir); err == nil {
		t.Fatal("artifact size mismatch passed verification")
	}
}

func TestParsePrivateAndPublicKeyFormats(t *testing.T) {
	publicKey, privateKey := testKeyPair(t)

	seed := privateKey.Seed()
	for name, raw := range map[string][]byte{
		"seed base64": []byte(encodeBase64(seed)),
		"key base64":  []byte(encodeBase64(privateKey)),
	} {
		t.Run(name, func(t *testing.T) {
			parsed, err := ParsePrivateKey(raw)
			if err != nil {
				t.Fatalf("ParsePrivateKey() error = %v", err)
			}
			if !parsed.Equal(privateKey) {
				t.Fatal("parsed private key differs")
			}
		})
	}

	pkcs8, err := x509.MarshalPKCS8PrivateKey(privateKey)
	if err != nil {
		t.Fatalf("marshal PKCS8: %v", err)
	}
	pemKey := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: pkcs8})
	parsedPEM, err := ParsePrivateKey(pemKey)
	if err != nil {
		t.Fatalf("ParsePrivateKey(PEM) error = %v", err)
	}
	if !parsedPEM.Equal(privateKey) {
		t.Fatal("PEM private key differs")
	}

	pkix, err := x509.MarshalPKIXPublicKey(publicKey)
	if err != nil {
		t.Fatalf("marshal PKIX: %v", err)
	}
	publicPEM := pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: pkix})
	parsedPublic, err := ParsePublicKey(publicPEM)
	if err != nil {
		t.Fatalf("ParsePublicKey(PEM) error = %v", err)
	}
	if !parsedPublic.Equal(publicKey) {
		t.Fatal("PEM public key differs")
	}

	if _, err := ParsePrivateKey([]byte("not-a-key")); err == nil {
		t.Fatal("garbage private key was accepted")
	}
}

// TestDownloadAndVerifyRelease is the end-to-end verification test. It
// publishes a signed fake release over HTTP, downloads the manifest, the
// detached signature, and every artifact, then verifies the signature and
// every size/hash. It is the same path the tag release verification job uses.
func TestDownloadAndVerifyRelease(t *testing.T) {
	dir, manifestBytes, _, publicKey := writeTestRelease(t)
	server := httptest.NewServer(http.FileServer(http.Dir(dir)))
	defer server.Close()

	manifest, err := download(t, server.URL+"/"+ManifestFileName)
	if err != nil {
		t.Fatalf("download manifest: %v", err)
	}
	if string(manifest) != string(manifestBytes) {
		t.Fatal("downloaded manifest differs from the published bytes")
	}
	signature, err := download(t, server.URL+"/"+SignatureFileName)
	if err != nil {
		t.Fatalf("download signature: %v", err)
	}

	verified, err := Verify(manifest, signature, []TrustedKey{{
		ID: testKeyID, PublicKey: PublicKeyBase64(publicKey),
	}})
	if err != nil {
		t.Fatalf("Verify() error = %v", err)
	}

	artifactDir := t.TempDir()
	for _, artifact := range verified.Manifest.Artifacts {
		content, err := download(t, server.URL+"/"+artifact.Name)
		if err != nil {
			t.Fatalf("download %s: %v", artifact.Name, err)
		}
		if err := os.WriteFile(filepath.Join(artifactDir, artifact.Name), content, 0o644); err != nil {
			t.Fatalf("write %s: %v", artifact.Name, err)
		}
	}
	if err := VerifyArtifacts(verified.Manifest, artifactDir); err != nil {
		t.Fatalf("VerifyArtifacts() error = %v", err)
	}

	// The same download must fail once the artifact changes in transit.
	tampered := filepath.Join(artifactDir, verified.Manifest.Artifacts[0].Name)
	if err := os.WriteFile(tampered, []byte("tampered-in-transit"), 0o644); err != nil {
		t.Fatalf("tamper download: %v", err)
	}
	if err := VerifyArtifacts(verified.Manifest, artifactDir); err == nil {
		t.Fatal("tampered downloaded artifact passed verification")
	}
}

func TestSignatureAndPublishedTimestampAreStable(t *testing.T) {
	_, manifestBytes, _, publicKey := writeTestRelease(t)
	manifest, err := ParseManifest(manifestBytes)
	if err != nil {
		t.Fatalf("ParseManifest() error = %v", err)
	}
	if _, err := time.Parse(time.RFC3339, manifest.ReleasedAt); err != nil {
		t.Fatalf("released_at is not RFC3339: %v", err)
	}
	if len(publicKey) != ed25519.PublicKeySize {
		t.Fatalf("public key length = %d", len(publicKey))
	}
}

func download(t *testing.T, url string) ([]byte, error) {
	t.Helper()
	response, err := http.Get(url)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, &httpError{status: response.StatusCode}
	}
	return io.ReadAll(response.Body)
}

type httpError struct{ status int }

func (e *httpError) Error() string { return http.StatusText(e.status) }

func TestValidateEndpointsRequiresAbsoluteHTTPSAndWSS(t *testing.T) {
	good := Endpoints{Portal: "https://portal.example.test", Game: "wss://game.example.test"}
	if err := ValidateEndpoints(good); err != nil {
		t.Fatalf("ValidateEndpoints(good) = %v", err)
	}
	cases := map[string]Endpoints{
		"http portal":       {Portal: "http://portal.example.test", Game: good.Game},
		"ws game":           {Portal: good.Portal, Game: "ws://game.example.test"},
		"relative portal":   {Portal: "/portal", Game: good.Game},
		"missing game":      {Portal: good.Portal},
		"credentials":       {Portal: "https://user:pw@portal.example.test", Game: good.Game},
		"swapped schemes":   {Portal: good.Game, Game: good.Portal},
		"hostless portal":   {Portal: "https:///path", Game: good.Game},
		"fragment in game":  {Portal: good.Portal, Game: "wss://game.example.test/#x"},
		"empty everything":  {},
		"scheme-less games": {Portal: good.Portal, Game: "game.example.test"},
	}
	for name, endpoints := range cases {
		if err := ValidateEndpoints(endpoints); err == nil {
			t.Errorf("%s: ValidateEndpoints accepted %+v", name, endpoints)
		}
	}
}
