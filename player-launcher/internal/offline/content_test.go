package offline

import (
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/data-deploy/deploy"
)

// contentTestRepo is a throwaway local Git repository. No network is used.
type contentTestRepo struct {
	t   *testing.T
	dir string
}

func newContentTestRepo(t *testing.T) *contentTestRepo {
	t.Helper()
	repository := &contentTestRepo{t: t, dir: t.TempDir()}
	repository.git("init", "-b", "main")
	return repository
}

func (r *contentTestRepo) git(arguments ...string) string {
	r.t.Helper()
	command := exec.Command("git", append([]string{"-C", r.dir}, arguments...)...)
	command.Env = append(os.Environ(),
		"GIT_AUTHOR_NAME=Offline Content Test",
		"GIT_AUTHOR_EMAIL=offline@example.com",
		"GIT_COMMITTER_NAME=Offline Content Test",
		"GIT_COMMITTER_EMAIL=offline@example.com",
	)
	output, err := command.CombinedOutput()
	if err != nil {
		r.t.Fatalf("git %s: %v\n%s", strings.Join(arguments, " "), err, output)
	}
	return strings.TrimSpace(string(output))
}

func (r *contentTestRepo) commit(version string, invalid bool) string {
	r.t.Helper()
	contentDir := filepath.Join(r.dir, "content")
	if err := os.MkdirAll(contentDir, 0o755); err != nil {
		r.t.Fatalf("create content directory: %v", err)
	}
	document := map[string]any{
		"content_schema_version": 1,
		"content_version":        version,
		"source_commit":          "local",
		"compatibility": map[string]any{
			"min_protocol_version":       1,
			"max_protocol_version":       1,
			"min_content_schema_version": 1,
			"max_content_schema_version": 1,
		},
		"resources": []any{},
	}
	data, err := json.MarshalIndent(document, "", "\t")
	if err != nil {
		r.t.Fatalf("encode manifest: %v", err)
	}
	if err := os.WriteFile(filepath.Join(contentDir, "manifest.json"), append(data, '\n'), 0o644); err != nil {
		r.t.Fatalf("write manifest: %v", err)
	}

	invalidMarker := filepath.Join(r.dir, "INVALID")
	if invalid {
		if err := os.WriteFile(invalidMarker, []byte("rejected\n"), 0o644); err != nil {
			r.t.Fatalf("write invalid marker: %v", err)
		}
	} else if err := os.Remove(invalidMarker); err != nil && !os.IsNotExist(err) {
		r.t.Fatalf("remove invalid marker: %v", err)
	}

	r.git("add", "-A")
	r.git("commit", "-m", "content "+version)
	return r.git("rev-parse", "HEAD")
}

// contentTestValidator stands in for the Godot CLI. A tracked INVALID marker
// rejects the candidate; everything else passes.
type contentTestValidator struct{}

func (contentTestValidator) Validate(_ context.Context, projectDir, _ string) (bool, []string) {
	if _, err := os.Stat(filepath.Join(projectDir, "INVALID")); err == nil {
		return false, []string{"fake validator: INVALID marker present"}
	}
	return true, nil
}

func contentTestConfig(t *testing.T, dataDir, repository string) Config {
	t.Helper()
	t.Setenv(EnvContentRepo, "")
	t.Setenv(EnvContentState, "")
	t.Setenv(EnvContentPoll, "")
	cfg := Config{
		DataDir:             dataDir,
		GodotBinary:         "/godot",
		GameDir:             t.TempDir(),
		ContentRepo:         repository,
		contentValidator:    contentTestValidator{},
		ContentPollInterval: 30 * time.Second,
	}
	return cfg
}

// TestOfflineContentActivationRejectionAndParity drives the exact shared
// data-deploy worker the offline launcher starts. It uses a local Git
// repository and a fake validator, so it never touches the network or Godot.
func TestOfflineContentActivationRejectionAndParity(t *testing.T) {
	repository := newContentTestRepo(t)
	firstCommit := repository.commit("1.7.0", false)
	ctx := context.Background()

	offline := contentTestConfig(t, filepath.Join(t.TempDir(), "offline"), repository.dir)
	if err := offline.Normalize(); err != nil {
		t.Fatalf("Normalize offline: %v", err)
	}
	offlineOptions := contentOptions(offline)
	if want := filepath.Join(offline.DataDir, "content"); offlineOptions.DataDir != want {
		t.Fatalf("offline worker data dir = %q, want %q", offlineOptions.DataDir, want)
	}
	if !strings.HasSuffix(offline.ContentStatePath, filepath.Join("content", "state.json")) {
		t.Fatalf("offline state path = %q, want <data>/content/state.json", offline.ContentStatePath)
	}

	online := contentTestConfig(t, filepath.Join(t.TempDir(), "online"), repository.dir)
	if err := online.Normalize(); err != nil {
		t.Fatalf("Normalize online: %v", err)
	}

	offlineService := startContentService(t, ctx, offlineOptions)
	onlineService := startContentService(t, ctx, contentOptions(online))

	offlineStatus := pollContent(t, ctx, offlineService)
	if offlineStatus.ActiveVersion != "1.7.0" {
		t.Fatalf("offline active version = %q, want 1.7.0", offlineStatus.ActiveVersion)
	}
	if offlineStatus.ActiveCommit != firstCommit {
		t.Fatalf("offline active commit = %q, want %q", offlineStatus.ActiveCommit, firstCommit)
	}
	if offlineStatus.DataDir != offlineOptions.DataDir {
		t.Fatalf("offline status data dir = %q, want %q", offlineStatus.DataDir, offlineOptions.DataDir)
	}

	// Parity: the same commit through the online and offline configurations
	// resolves the same content version, commit, and stamped manifest.
	onlineStatus := pollContent(t, ctx, onlineService)
	if onlineStatus.ActiveVersion != offlineStatus.ActiveVersion {
		t.Fatalf("online version %q != offline version %q",
			onlineStatus.ActiveVersion, offlineStatus.ActiveVersion)
	}
	if onlineStatus.ActiveCommit != offlineStatus.ActiveCommit {
		t.Fatalf("online commit %q != offline commit %q",
			onlineStatus.ActiveCommit, offlineStatus.ActiveCommit)
	}
	offlineManifest := readManifest(t, offlineStatus.ActivePath)
	onlineManifest := readManifest(t, onlineStatus.ActivePath)
	if string(offlineManifest) != string(onlineManifest) {
		t.Fatalf("online and offline manifests differ:\noffline=%s\nonline=%s",
			offlineManifest, onlineManifest)
	}
	var document map[string]any
	if err := json.Unmarshal(offlineManifest, &document); err != nil {
		t.Fatalf("parse offline manifest: %v", err)
	}
	if document["source_commit"] != firstCommit {
		t.Fatalf("stamped source_commit = %v, want %s", document["source_commit"], firstCommit)
	}

	// An invalid newer commit is rejected and leaves the offline active pack
	// and sequence untouched, exactly like the online worker.
	repository.commit("1.8.0", true)
	rejected := pollContent(t, ctx, offlineService)
	if rejected.ActiveVersion != "1.7.0" {
		t.Fatalf("active version after invalid pack = %q, want 1.7.0", rejected.ActiveVersion)
	}
	if rejected.ActiveCommit != firstCommit {
		t.Fatalf("active commit after invalid pack = %q, want %q", rejected.ActiveCommit, firstCommit)
	}
	if rejected.MainOutcome != "rejected" {
		t.Fatalf("main outcome after invalid pack = %q, want rejected", rejected.MainOutcome)
	}
	if rejected.Sequence != offlineStatus.Sequence {
		t.Fatalf("invalid pack changed sequence from %d to %d", offlineStatus.Sequence, rejected.Sequence)
	}
	if !strings.Contains(rejected.LastError, "INVALID marker") {
		t.Fatalf("last error = %q, want the validator detail", rejected.LastError)
	}
	if !strings.Contains(rejected.LastError, "1.8.0") {
		t.Fatalf("last error = %q, want the rejected version 1.8.0", rejected.LastError)
	}

	// A valid newer commit still activates after the rejection.
	repository.commit("1.8.0", false)
	activated := pollContent(t, ctx, offlineService)
	if activated.ActiveVersion != "1.8.0" {
		t.Fatalf("active version after valid pack = %q, want 1.8.0", activated.ActiveVersion)
	}
}

func startContentService(t *testing.T, ctx context.Context, options deploy.Options) *deploy.Service {
	t.Helper()
	options.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	service, err := deploy.Start(ctx, options)
	if err != nil {
		t.Fatalf("start content worker: %v", err)
	}
	return service
}

func pollContent(t *testing.T, ctx context.Context, service *deploy.Service) deploy.Status {
	t.Helper()
	status, err := service.Poll(ctx)
	if err != nil {
		t.Fatalf("poll content: %v", err)
	}
	return status
}

func readManifest(t *testing.T, packPath string) []byte {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(packPath, "content", "manifest.json"))
	if err != nil {
		t.Fatalf("read pack manifest: %v", err)
	}
	return data
}
