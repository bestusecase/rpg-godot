package worker

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/state"
	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/validate"
)

type testRepo struct {
	t   *testing.T
	dir string
}

func newTestRepo(t *testing.T) *testRepo {
	t.Helper()
	directory := t.TempDir()
	repo := &testRepo{t: t, dir: directory}
	repo.git("init", "-b", "main")
	return repo
}

func (r *testRepo) git(arguments ...string) string {
	r.t.Helper()
	command := exec.Command("git", append([]string{"-C", r.dir}, arguments...)...)
	command.Env = append(os.Environ(),
		"GIT_AUTHOR_NAME=Deploy Test",
		"GIT_AUTHOR_EMAIL=deploy@example.com",
		"GIT_COMMITTER_NAME=Deploy Test",
		"GIT_COMMITTER_EMAIL=deploy@example.com",
	)
	output, err := command.CombinedOutput()
	if err != nil {
		r.t.Fatalf("git %s: %v\n%s", strings.Join(arguments, " "), err, output)
	}
	return strings.TrimSpace(string(output))
}

func (r *testRepo) commit(version string, invalid bool) string {
	r.t.Helper()
	manifestDirectory := filepath.Join(r.dir, "content")
	if err := os.MkdirAll(manifestDirectory, 0o755); err != nil {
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
	if err := os.WriteFile(filepath.Join(manifestDirectory, "manifest.json"), append(data, '\n'), 0o644); err != nil {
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

func (r *testRepo) branchCommit(branch, version string, invalid bool) string {
	r.t.Helper()
	r.git("checkout", "-b", branch)
	commit := r.commit(version, invalid)
	r.git("checkout", "main")
	return commit
}

// fakeValidator stands in for the Godot CLI in worker tests. A tracked INVALID
// marker makes the commit fail validation; everything else passes.
type fakeValidator struct{}

func (fakeValidator) Validate(ctx context.Context, projectDir, manifestRel string) validate.Result {
	if err := ctx.Err(); err != nil {
		return validate.Result{Errors: []string{err.Error()}}
	}
	manifestPath := filepath.Join(projectDir, filepath.FromSlash(manifestRel))
	data, err := os.ReadFile(manifestPath)
	if err != nil {
		return validate.Result{Errors: []string{err.Error()}}
	}
	var document map[string]any
	if err := json.Unmarshal(data, &document); err != nil {
		return validate.Result{Errors: []string{err.Error()}}
	}
	if _, err := os.Stat(filepath.Join(projectDir, "INVALID")); err == nil {
		return validate.Result{Errors: []string{"fake validator: INVALID marker present"}}
	}
	return validate.Result{Valid: true}
}

func newTestWorker(t *testing.T, repoURL, dataDir string) *Worker {
	t.Helper()
	instance, err := New(context.Background(), Options{
		RepoURL:       repoURL,
		DataDir:       dataDir,
		MainBranch:    "main",
		StagePrefixes: []string{"feat/"},
		ManifestPath:  "content/manifest.json",
		Validator:     fakeValidator{},
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	return instance
}

func requireVersion(t *testing.T, label string, pack *state.Pack, version string) {
	t.Helper()
	if pack == nil {
		t.Fatalf("%s is nil, want %s", label, version)
	}
	if pack.Version != version {
		t.Fatalf("%s version = %s, want %s", label, pack.Version, version)
	}
}

func TestPollActivatesStagesRejectsAndRollsBack(t *testing.T) {
	source := newTestRepo(t)
	commit16 := source.commit("1.6.0", false)
	dataDir := filepath.Join(t.TempDir(), "deploy")
	instance := newTestWorker(t, source.dir, dataDir)
	ctx := context.Background()

	report, err := instance.Poll(ctx)
	if err != nil {
		t.Fatalf("first Poll: %v", err)
	}
	requireVersion(t, "active after first poll", report.Active, "1.6.0")
	if report.Active.Commit != commit16 {
		t.Fatalf("active commit = %s, want %s", report.Active.Commit, commit16)
	}
	if runtime.GOOS != "windows" {
		info, err := os.Stat(report.Active.Path)
		if err != nil {
			t.Fatalf("stat active pack: %v", err)
		}
		if got := info.Mode().Perm(); got != 0o750 {
			t.Fatalf("active pack mode = %04o, want 0750 so the game server can traverse it", got)
		}
	}
	if report.Previous != nil {
		t.Fatalf("previous after first activation = %+v, want nil", report.Previous)
	}
	if len(report.Staged) != 0 {
		t.Fatalf("staged after first poll = %+v, want none", report.Staged)
	}
	if report.Sequence != 1 {
		t.Fatalf("sequence = %d, want 1", report.Sequence)
	}

	stamped, err := os.ReadFile(filepath.Join(report.Active.Path, "content", "manifest.json"))
	if err != nil {
		t.Fatalf("read activated manifest: %v", err)
	}
	var stampedDocument map[string]any
	if err := json.Unmarshal(stamped, &stampedDocument); err != nil {
		t.Fatalf("parse activated manifest: %v", err)
	}
	if stampedDocument["source_commit"] != commit16 {
		t.Fatalf("source_commit = %v, want %s", stampedDocument["source_commit"], commit16)
	}

	commit17 := source.commit("1.7.0", false)
	report, err = instance.Poll(ctx)
	if err != nil {
		t.Fatalf("second Poll: %v", err)
	}
	requireVersion(t, "active after second poll", report.Active, "1.7.0")
	requireVersion(t, "previous after second poll", report.Previous, "1.6.0")
	if report.Active.Commit != commit17 {
		t.Fatalf("active commit = %s, want %s", report.Active.Commit, commit17)
	}
	if report.Sequence != 2 {
		t.Fatalf("sequence = %d, want 2", report.Sequence)
	}

	// A feature branch with a newer version validates and is staged, never
	// activated.
	featureCommit := source.branchCommit("feat/higher", "1.9.0", false)
	report, err = instance.Poll(ctx)
	if err != nil {
		t.Fatalf("feature Poll: %v", err)
	}
	requireVersion(t, "active with a feature branch", report.Active, "1.7.0")
	requireVersion(t, "previous with a feature branch", report.Previous, "1.6.0")
	if len(report.Staged) != 1 {
		t.Fatalf("staged count = %d, want 1", len(report.Staged))
	}
	if report.Staged[0].Branch != "feat/higher" {
		t.Fatalf("staged branch = %s, want feat/higher", report.Staged[0].Branch)
	}
	requireVersion(t, "staged feature", &report.Staged[0], "1.9.0")
	if !report.Staged[0].Valid {
		t.Fatalf("staged feature errors = %v", report.Staged[0].Errors)
	}
	if report.Staged[0].Commit != featureCommit {
		t.Fatalf("staged commit = %s, want %s", report.Staged[0].Commit, featureCommit)
	}
	if report.Sequence != 2 {
		t.Fatalf("staging changed sequence to %d", report.Sequence)
	}

	// An invalid main candidate leaves the active and previous packs unchanged.
	source.commit("1.8.0", true)
	report, err = instance.Poll(ctx)
	if err != nil {
		t.Fatalf("invalid main Poll: %v", err)
	}
	requireVersion(t, "active after invalid main", report.Active, "1.7.0")
	requireVersion(t, "previous after invalid main", report.Previous, "1.6.0")
	if report.Main == nil || report.Main.Valid {
		t.Fatalf("main = %+v, want an invalid candidate", report.Main)
	}
	if report.MainOutcome != state.OutcomeRejected {
		t.Fatalf("main outcome = %q, want rejected", report.MainOutcome)
	}
	if !strings.Contains(report.LastError, "INVALID marker") {
		t.Fatalf("last error = %q, want validator detail", report.LastError)
	}
	if report.Sequence != 2 {
		t.Fatalf("invalid main changed sequence to %d", report.Sequence)
	}

	// An older main candidate is refused as out-of-order.
	source.commit("1.5.0", false)
	report, err = instance.Poll(ctx)
	if err != nil {
		t.Fatalf("out-of-order Poll: %v", err)
	}
	requireVersion(t, "active after out-of-order main", report.Active, "1.7.0")
	requireVersion(t, "previous after out-of-order main", report.Previous, "1.6.0")
	if report.MainOutcome != state.OutcomeRejected {
		t.Fatalf("main outcome = %q, want rejected", report.MainOutcome)
	}
	if !strings.Contains(report.LastError, "older than active") {
		t.Fatalf("last error = %q, want an out-of-order explanation", report.LastError)
	}
	if report.Sequence != 2 {
		t.Fatalf("out-of-order main changed sequence to %d", report.Sequence)
	}

	// A valid newer main candidate activates and retains the old active pack.
	source.commit("1.8.0", false)
	report, err = instance.Poll(ctx)
	if err != nil {
		t.Fatalf("valid main Poll: %v", err)
	}
	requireVersion(t, "active after valid main", report.Active, "1.8.0")
	requireVersion(t, "previous after valid main", report.Previous, "1.7.0")
	if report.Sequence != 3 {
		t.Fatalf("sequence = %d, want 3", report.Sequence)
	}

	report, err = instance.Rollback(ctx)
	if err != nil {
		t.Fatalf("Rollback: %v", err)
	}
	requireVersion(t, "active after rollback", report.Active, "1.7.0")
	requireVersion(t, "previous after rollback", report.Previous, "1.8.0")
	if report.Sequence != 4 {
		t.Fatalf("sequence = %d, want 4", report.Sequence)
	}
}

func TestRollbackWithoutPreviousPackFails(t *testing.T) {
	source := newTestRepo(t)
	source.commit("1.0.0", false)
	instance := newTestWorker(t, source.dir, filepath.Join(t.TempDir(), "deploy"))

	if _, err := instance.Poll(context.Background()); err != nil {
		t.Fatalf("Poll: %v", err)
	}
	if _, err := instance.Rollback(context.Background()); err == nil {
		t.Fatal("Rollback succeeded without a previous pack")
	}
}
