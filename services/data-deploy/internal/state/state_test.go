package state

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"testing"
	"time"
)

func validPack(version, commit string) Pack {
	return Pack{
		Branch:  "main",
		Version: version,
		Commit:  commit,
		Path:    "/packs/" + commit,
		Valid:   true,
	}
}

func TestActivateIsMonotonic(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	current := New()

	outcome, reason := current.Activate(validPack("1.6.0", "aaa"), now)
	if outcome != OutcomeActivated || reason != "" {
		t.Fatalf("first activation = %q, %q; want activated", outcome, reason)
	}
	if current.Active == nil || current.Active.Version != "1.6.0" {
		t.Fatalf("active = %+v, want 1.6.0", current.Active)
	}
	if current.Previous != nil {
		t.Fatalf("previous = %+v, want nil", current.Previous)
	}
	if current.Sequence != 1 {
		t.Fatalf("sequence = %d, want 1", current.Sequence)
	}

	outcome, reason = current.Activate(validPack("1.5.0", "old"), now)
	if outcome != OutcomeRejected {
		t.Fatalf("older activation = %q, want rejected", outcome)
	}
	if reason == "" {
		t.Fatal("older activation has no reason")
	}
	if current.Active.Version != "1.6.0" || current.Sequence != 1 {
		t.Fatalf("older activation changed state: active=%s sequence=%d", current.Active.Version, current.Sequence)
	}

	outcome, reason = current.Activate(validPack("1.6.0", "aaa"), now)
	if outcome != OutcomeUpToDate || reason != "" {
		t.Fatalf("equal activation = %q, %q; want up_to_date", outcome, reason)
	}
	if current.Sequence != 1 {
		t.Fatalf("equal activation changed sequence to %d", current.Sequence)
	}

	outcome, reason = current.Activate(validPack("1.7.0", "bbb"), now)
	if outcome != OutcomeActivated || reason != "" {
		t.Fatalf("newer activation = %q, %q; want activated", outcome, reason)
	}
	if current.Active.Version != "1.7.0" {
		t.Fatalf("active = %s, want 1.7.0", current.Active.Version)
	}
	if current.Previous == nil || current.Previous.Version != "1.6.0" {
		t.Fatalf("previous = %+v, want 1.6.0", current.Previous)
	}
	if current.Sequence != 2 {
		t.Fatalf("sequence = %d, want 2", current.Sequence)
	}
}

func TestActivateRejectsInvalidCandidates(t *testing.T) {
	t.Parallel()

	current := New()
	invalid := validPack("2.0.0", "bad")
	invalid.Valid = false
	invalid.Errors = []string{"validator failed"}

	if outcome, _ := current.Activate(invalid, time.Now()); outcome != OutcomeRejected {
		t.Fatalf("invalid candidate outcome = %q, want rejected", outcome)
	}
	if current.Active != nil || current.Sequence != 0 {
		t.Fatalf("invalid candidate changed state: active=%+v sequence=%d", current.Active, current.Sequence)
	}

	unparseable := validPack("not-a-version", "weird")
	if outcome, _ := current.Activate(unparseable, time.Now()); outcome != OutcomeRejected {
		t.Fatalf("unparseable candidate outcome = %q, want rejected", outcome)
	}
}

func TestStageNeverTouchesActive(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	current := New()
	current.Activate(validPack("1.6.0", "aaa"), now)

	feature := Pack{Branch: "feat/new", Version: "9.0.0", Commit: "feature", Valid: true}
	current.Stage(feature, now)
	if current.Active.Version != "1.6.0" {
		t.Fatalf("staging changed active to %s", current.Active.Version)
	}
	if current.Previous != nil {
		t.Fatalf("staging changed previous to %+v", current.Previous)
	}
	staged, ok := current.Staged["feat/new"]
	if !ok || staged.Version != "9.0.0" {
		t.Fatalf("staged = %+v, want feat/new at 9.0.0", current.Staged)
	}
	if staged.StagedAt == nil || !staged.StagedAt.Equal(now) {
		t.Fatalf("staged_at = %v, want %v", staged.StagedAt, now)
	}
}

func TestRollbackSwapsActiveAndPrevious(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	current := New()
	current.Activate(validPack("1.6.0", "aaa"), now)
	current.Activate(validPack("1.7.0", "bbb"), now)

	restored, ok := current.Rollback(now)
	if !ok {
		t.Fatal("Rollback returned false after an activation")
	}
	if restored.Version != "1.6.0" {
		t.Fatalf("restored version = %s, want 1.6.0", restored.Version)
	}
	if current.Active.Version != "1.6.0" {
		t.Fatalf("active = %s, want 1.6.0", current.Active.Version)
	}
	if current.Previous.Version != "1.7.0" {
		t.Fatalf("previous = %s, want 1.7.0", current.Previous.Version)
	}
	if current.Sequence != 3 {
		t.Fatalf("sequence = %d, want 3", current.Sequence)
	}

	// Rollback can be rolled forward.
	if _, ok := current.Rollback(now); !ok {
		t.Fatal("second Rollback returned false")
	}
	if current.Active.Version != "1.7.0" || current.Previous.Version != "1.6.0" {
		t.Fatalf("second rollback left active=%s previous=%s", current.Active.Version, current.Previous.Version)
	}

	empty := New()
	if _, ok := empty.Rollback(now); ok {
		t.Fatal("Rollback succeeded without a previous pack")
	}
}

func TestReportSortsStagedAndCopies(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	current := New()
	current.Activate(validPack("1.6.0", "aaa"), now)
	current.Stage(Pack{Branch: "feat/zeta", Version: "1.8.0", Commit: "z", Valid: true}, now)
	current.Stage(Pack{Branch: "feat/alpha", Version: "1.7.0", Commit: "a", Valid: false}, now)

	report := current.Report("/data")
	if len(report.Staged) != 2 {
		t.Fatalf("staged count = %d, want 2", len(report.Staged))
	}
	if report.Staged[0].Branch != "feat/alpha" || report.Staged[1].Branch != "feat/zeta" {
		t.Fatalf("staged order = %s, %s", report.Staged[0].Branch, report.Staged[1].Branch)
	}

	report.Active.Version = "mutated"
	if current.Active.Version != "1.6.0" {
		t.Fatal("Report exposed a pointer into live state")
	}
}

func TestStorePersistsAndLocksConcurrentWriters(t *testing.T) {
	t.Parallel()

	dir := filepath.Join(t.TempDir(), "deploy")
	first, err := Open(dir)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}

	if _, err := first.WithLock(context.Background(), func(current *State) error {
		now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
		candidate := validPack("1.6.0", "aaa")
		outcome, reason := current.Activate(candidate, now)
		if outcome != OutcomeActivated {
			t.Fatalf("Activate = %q, %q", outcome, reason)
		}
		current.LastPollAt = &now
		return nil
	}); err != nil {
		t.Fatalf("WithLock: %v", err)
	}

	reopened, err := Open(dir)
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	loaded, err := reopened.Load()
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if loaded.Active == nil || loaded.Active.Version != "1.6.0" {
		t.Fatalf("persisted active = %+v, want 1.6.0", loaded.Active)
	}

	// Two stores model two worker processes. The file lock must serialise their
	// read-modify-write cycles so no increment is lost.
	const writers = 12
	var group sync.WaitGroup
	errors := make(chan error, writers)
	for index := 0; index < writers; index++ {
		group.Add(1)
		go func() {
			defer group.Done()
			store, err := Open(dir)
			if err != nil {
				errors <- err
				return
			}
			if _, err := store.WithLock(context.Background(), func(current *State) error {
				current.Sequence++
				return nil
			}); err != nil {
				errors <- err
			}
		}()
	}
	group.Wait()
	close(errors)
	for err := range errors {
		t.Fatalf("concurrent writer: %v", err)
	}

	final, err := reopened.Load()
	if err != nil {
		t.Fatalf("final Load: %v", err)
	}
	if final.Sequence != 1+writers {
		t.Fatalf("sequence = %d, want %d; writers were not serialised", final.Sequence, 1+writers)
	}
}

// TestStateFileIsGroupReadable pins the deployment contract: the worker runs as
// a separate build user, while the game server and ops CLI read state.json
// through the shared runtime group.
func TestStateFileIsGroupReadable(t *testing.T) {
	t.Parallel()
	if runtime.GOOS == "windows" {
		t.Skip("Windows does not expose Unix permission bits")
	}

	dir := filepath.Join(t.TempDir(), "deploy")
	store, err := Open(dir)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	if err := store.Save(New()); err != nil {
		t.Fatalf("Save: %v", err)
	}

	info, err := os.Stat(filepath.Join(dir, stateFileName))
	if err != nil {
		t.Fatalf("stat state.json: %v", err)
	}
	if got := info.Mode().Perm(); got != 0o640 {
		t.Fatalf("state.json mode = %04o, want 0640", got)
	}
}
