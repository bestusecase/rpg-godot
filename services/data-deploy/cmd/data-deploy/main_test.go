package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/state"
)

func seedState(t *testing.T) string {
	t.Helper()
	directory := t.TempDir()
	store, err := state.Open(directory)
	if err != nil {
		t.Fatalf("state.Open: %v", err)
	}
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	if _, err := store.WithLock(context.Background(), func(current *state.State) error {
		current.Activate(state.Pack{
			Branch: "main", Version: "1.6.0", Commit: "aaaabbbbcccc", Path: "/packs/aaaabbbbcccc", Valid: true,
		}, now)
		current.Activate(state.Pack{
			Branch: "main", Version: "1.7.0", Commit: "ddddeeeeffff", Path: "/packs/ddddeeeeffff", Valid: true,
		}, now)
		current.Stage(state.Pack{
			Branch: "feat/candidate", Version: "1.8.0", Commit: "111122223333", Path: "/packs/111122223333", Valid: true,
		}, now)
		current.MainOutcome = state.OutcomeUpToDate
		return nil
	}); err != nil {
		t.Fatalf("seed WithLock: %v", err)
	}
	return directory
}

func testLogger() *slog.Logger {
	return slog.New(slog.NewTextHandler(io.Discard, nil))
}

func TestStatusJSONContract(t *testing.T) {
	directory := seedState(t)

	var stdout, stderr bytes.Buffer
	if err := run([]string{"status", "--data-dir", directory, "--json"}, &stdout, &stderr, testLogger()); err != nil {
		t.Fatalf("run status: %v; stderr=%s", err, stderr.String())
	}

	var report state.Report
	if err := json.Unmarshal(stdout.Bytes(), &report); err != nil {
		t.Fatalf("decode status JSON: %v\n%s", err, stdout.String())
	}
	if report.Active == nil || report.Active.Version != "1.7.0" {
		t.Fatalf("active = %+v, want 1.7.0", report.Active)
	}
	if report.Previous == nil || report.Previous.Version != "1.6.0" {
		t.Fatalf("previous = %+v, want 1.6.0", report.Previous)
	}
	if len(report.Staged) != 1 || report.Staged[0].Version != "1.8.0" {
		t.Fatalf("staged = %+v, want feat/candidate 1.8.0", report.Staged)
	}
	if report.DataDir == "" || report.Sequence != 2 {
		t.Fatalf("data_dir/sequence = %q/%d", report.DataDir, report.Sequence)
	}
}

func TestStatusHumanOutputNamesEveryPack(t *testing.T) {
	directory := seedState(t)

	var stdout, stderr bytes.Buffer
	if err := run([]string{"status", "--data-dir", directory}, &stdout, &stderr, testLogger()); err != nil {
		t.Fatalf("run status: %v; stderr=%s", err, stderr.String())
	}
	output := stdout.String()
	for _, fragment := range []string{
		"active: 1.7.0",
		"previous: 1.6.0",
		"staged:",
		"feat/candidate: 1.8.0",
	} {
		if !strings.Contains(output, fragment) {
			t.Fatalf("status output missing %q:\n%s", fragment, output)
		}
	}
}

func TestRollbackCommandRestoresPrevious(t *testing.T) {
	directory := seedState(t)

	var stdout, stderr bytes.Buffer
	if err := run([]string{"rollback", "--data-dir", directory, "--json"}, &stdout, &stderr, testLogger()); err != nil {
		t.Fatalf("run rollback: %v; stderr=%s", err, stderr.String())
	}

	var report state.Report
	if err := json.Unmarshal(stdout.Bytes(), &report); err != nil {
		t.Fatalf("decode rollback JSON: %v\n%s", err, stdout.String())
	}
	if report.Active == nil || report.Active.Version != "1.6.0" {
		t.Fatalf("active after rollback = %+v, want 1.6.0", report.Active)
	}
	if report.Previous == nil || report.Previous.Version != "1.7.0" {
		t.Fatalf("previous after rollback = %+v, want 1.7.0", report.Previous)
	}
}

func TestRollbackCommandWithoutPreviousFails(t *testing.T) {
	directory := t.TempDir()

	var stdout, stderr bytes.Buffer
	err := run([]string{"rollback", "--data-dir", directory}, &stdout, &stderr, testLogger())
	if err == nil {
		t.Fatal("rollback succeeded without previous state")
	}
	if !strings.Contains(err.Error(), "no previous pack") {
		t.Fatalf("error = %v, want a no-previous message", err)
	}
}
