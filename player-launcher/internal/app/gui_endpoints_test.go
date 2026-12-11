package app

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/credential/credentialtest"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/presenter"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/update"
)

const endpointKeyID = "window-endpoint-key"

type endpointRelease struct {
	dir       string
	key       release.TrustedKey
	endpoints release.Endpoints
}

// writeEndpointRelease publishes a signed release with a launcher and client for
// this platform, naming the given endpoints.
func writeEndpointRelease(t *testing.T, endpoints release.Endpoints) endpointRelease {
	t.Helper()
	dir := t.TempDir()
	suffix := ""
	if runtime.GOOS == "windows" {
		suffix = ".exe"
	}
	arch := map[string]string{"amd64": "x86_64", "arm64": "aarch64"}[runtime.GOARCH]
	if arch == "" {
		arch = runtime.GOARCH
	}
	launcherName := "RpgGodotLauncher-" + runtime.GOOS + "-" + runtime.GOARCH + suffix
	clientName := "RpgGodot-" + runtime.GOOS + "-" + arch + suffix
	artifacts := []release.Artifact{}
	for name, kind := range map[string]string{launcherName: "launcher", clientName: "client"} {
		content := []byte("signed-" + kind + "-" + strings.Repeat("z", 48))
		if err := os.WriteFile(filepath.Join(dir, name), content, 0o755); err != nil {
			t.Fatal(err)
		}
		digest, err := release.SHA256File(filepath.Join(dir, name))
		if err != nil {
			t.Fatal(err)
		}
		artifacts = append(artifacts, release.Artifact{
			Name: name, Kind: kind, Platform: runtime.GOOS, Arch: runtime.GOARCH,
			Size: int64(len(content)), SHA256: digest,
		})
	}
	manifest := release.Manifest{
		Schema: release.ManifestSchema, Tag: "v" + Version, Version: Version,
		ReleasedAt: "2026-12-01T12:00:00Z",
		Game:       release.GameInfo{Build: Version, Protocol: SupportedProtocol, ContentVersion: "1.8.0", ContentSchema: SupportedContentSchema},
		Launcher:   release.LauncherInfo{Version: Version, MinVersion: Version},
		Compatibility: release.Compatibility{
			MinLauncher: Version, Protocol: SupportedProtocol, ContentSchema: SupportedContentSchema,
		},
		Endpoints: endpoints,
		Artifacts: artifacts,
		Signatures: []release.SignatureRef{{
			File: release.SignatureFileName, Algorithm: release.SignatureAlgorithm, KeyID: endpointKeyID,
		}},
		SignatureFile: release.SignatureFileName,
	}
	manifestBytes, err := release.EncodeManifest(manifest)
	if err != nil {
		t.Fatal(err)
	}
	publicKey, privateKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	_, signature, err := release.Sign(manifestBytes, privateKey, endpointKeyID)
	if err != nil {
		t.Fatal(err)
	}
	for name, data := range map[string][]byte{release.ManifestFileName: manifestBytes, release.SignatureFileName: signature} {
		if err := os.WriteFile(filepath.Join(dir, name), data, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return endpointRelease{
		dir:       dir,
		key:       release.TrustedKey{ID: endpointKeyID, PublicKey: release.PublicKeyBase64(publicKey)},
		endpoints: endpoints,
	}
}

var signedEndpoints = release.Endpoints{Portal: "https://portal.signed.example.test", Game: "wss://game.signed.example.test"}

func endpointWindow(t *testing.T, feedURL string, keys []release.TrustedKey) (*windowRuntime, string) {
	t.Helper()
	installDir := t.TempDir()
	executable := filepath.Join(installDir, "player-launcher")
	if err := os.WriteFile(executable, []byte("running-launcher"), 0o755); err != nil {
		t.Fatal(err)
	}
	return newWindowRuntime(windowConfig{
		SessionPath: filepath.Join(installDir, "session.json"),
		ReleaseURL:  feedURL,
		Executable:  executable,
		Credentials: credentialtest.New(),
		TrustedKeys: keys,
		Stdout:      io.Discard,
		Stderr:      io.Discard,
	}), installDir
}

func TestWindowTakesEndpointsOnlyFromTheVerifiedManifestAndCachesThem(t *testing.T) {
	published := writeEndpointRelease(t, signedEndpoints)
	feed := httptest.NewServer(http.FileServer(http.Dir(published.dir)))
	t.Cleanup(feed.Close)
	w, installDir := endpointWindow(t, feed.URL, []release.TrustedKey{published.key})

	result, err := w.checkUpdate(context.Background())
	if err != nil {
		t.Fatalf("checkUpdate() error = %v", err)
	}
	// The feed URL is plain loopback http; the addresses must still be the
	// signed https/wss pair, never derived from where the manifest was fetched.
	if result.Endpoints.Portal != signedEndpoints.Portal || result.Endpoints.Game != signedEndpoints.Game || result.EndpointsCached {
		t.Fatalf("result = %+v", result)
	}
	if w.authURL != signedEndpoints.Portal {
		t.Fatalf("account calls would use %q, want the signed portal", w.authURL)
	}
	if _, err := os.Stat(filepath.Join(installDir, ".rpg-update", "verified", release.ManifestFileName)); err != nil {
		t.Fatalf("verified endpoints were not cached in the install root: %v", err)
	}
}

func TestWindowFallsBackToCachedVerifiedEndpointsAndClientWhenTheFeedFails(t *testing.T) {
	published := writeEndpointRelease(t, signedEndpoints)
	feed := httptest.NewServer(http.FileServer(http.Dir(published.dir)))
	w, _ := endpointWindow(t, feed.URL, []release.TrustedKey{published.key})
	if _, err := w.installUpdate(context.Background(), func(float64, string) {}); err != nil {
		t.Fatalf("installUpdate() error = %v", err)
	}
	feed.Close()

	// A fresh process: nothing in memory, only the install root.
	fresh := newWindowRuntime(w.cfg)
	result, err := fresh.checkUpdate(context.Background())
	if err == nil {
		t.Fatal("the dead feed was reported as a success")
	}
	if !result.EndpointsCached || result.Endpoints.Game != signedEndpoints.Game || !result.ClientInstalled {
		t.Fatalf("result = %+v, want the cached verified endpoints and client", result)
	}
	if fresh.authURL != signedEndpoints.Portal {
		t.Fatalf("authURL = %q", fresh.authURL)
	}

	p := presenter.New(fresh.ports())
	p.Start(context.Background())
	got := p.Snapshot()
	if !got.EndpointsReady || !got.EndpointsCached || got.Warning == "" || got.Error != "" {
		t.Fatalf("snapshot = %+v", got)
	}
}

func TestWindowWithNoVerifiedCacheHasNoEndpointAndOffersRetry(t *testing.T) {
	dead := httptest.NewServer(http.NotFoundHandler())
	dead.Close()
	w, _ := endpointWindow(t, dead.URL, nil)
	result, err := w.checkUpdate(context.Background())
	if err == nil || result.Endpoints.Game != "" || result.EndpointsCached {
		t.Fatalf("result = %+v err = %v", result, err)
	}
	if _, err := w.ports().Login(context.Background(), "player@example.com", "correct horse"); !errors.Is(err, presenter.ErrNoEndpoints) {
		t.Fatalf("Login() error = %v, want ErrNoEndpoints (no guessed server)", err)
	}
	p := presenter.New(w.ports())
	p.Start(context.Background())
	if got := p.Snapshot(); got.PlayEnabled || !got.RetryAvailable || got.EndpointsReady {
		t.Fatalf("snapshot = %+v", got)
	}
}

func TestWindowDevelopmentFeedOverrideStillVerifiesTheManifest(t *testing.T) {
	published := writeEndpointRelease(t, signedEndpoints)
	feed := httptest.NewServer(http.FileServer(http.Dir(published.dir)))
	t.Cleanup(feed.Close)

	other := writeEndpointRelease(t, release.Endpoints{Portal: "https://evil.example.test", Game: "wss://evil.example.test"})
	w, installDir := endpointWindow(t, feed.URL, []release.TrustedKey{other.key})
	result, err := w.checkUpdate(context.Background())
	if err == nil {
		t.Fatalf("a manifest signed by an untrusted key was accepted: %+v", result)
	}
	if result.Endpoints.Game != "" || w.authURL != "" {
		t.Fatalf("endpoints from an unverified manifest were used: %+v authURL=%q", result, w.authURL)
	}
	if _, err := os.Stat(filepath.Join(installDir, ".rpg-update", "verified")); !os.IsNotExist(err) {
		t.Fatalf("an unverified manifest was cached: %v", err)
	}
}

func TestWindowRefusesEndpointsThatAreNotHTTPSAndWSS(t *testing.T) {
	w := newWindowRuntime(windowConfig{})
	_, err := w.record(updateResultWithEndpoints(release.Endpoints{Portal: "http://portal.example.test", Game: "wss://game.example.test"}))
	if err == nil {
		t.Fatal("an http portal was accepted")
	}
	_, err = w.record(updateResultWithEndpoints(release.Endpoints{Portal: "https://portal.example.test", Game: "ws://game.example.test"}))
	if err == nil {
		t.Fatal("a ws game address was accepted")
	}
	if w.authURL != "" {
		t.Fatalf("invalid endpoints were adopted: %q", w.authURL)
	}
}

// The window has no player-visible server setting: neither a compiled-in
// production address nor a flag that could point it elsewhere.
func TestWindowSourceHasNoHardcodedEndpointsOrEndpointFlags(t *testing.T) {
	for _, name := range []string{"gui_fyne.go", "gui_ports.go"} {
		raw, err := os.ReadFile(name)
		if err != nil {
			t.Fatalf("read %s: %v", name, err)
		}
		source := string(raw)
		for _, forbidden := range []string{
			"https://", "http://", "wss://", "ws://", "ravine.fun",
			`"auth-url"`, `"game-url"`, `"portal-url"`, `"connect"`, "RPG_GODOT_AUTH", "RPG_GODOT_GAME",
		} {
			if strings.Contains(source, forbidden) {
				t.Errorf("%s contains %q", name, forbidden)
			}
		}
	}
}

func updateResultWithEndpoints(endpoints release.Endpoints) update.Result {
	return update.Result{Endpoints: endpoints}
}
