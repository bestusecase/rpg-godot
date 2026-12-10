package cli

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDeployRequiresTarget(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := Run(t.Context(), []string{"deploy"}, &stdout, &stderr)
	if code != 3 {
		t.Fatalf("exit = %d, stderr = %s", code, stderr.String())
	}
	if !strings.Contains(stderr.String(), "target is required") {
		t.Fatalf("stderr = %q", stderr.String())
	}
}

func TestDeployCodeRefusesWithoutYes(t *testing.T) {
	dir := t.TempDir()
	server := filepath.Join(dir, "server")
	auth := filepath.Join(dir, "portal")
	for _, path := range []string{server, auth} {
		if err := os.WriteFile(path, []byte("binary"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	journal := filepath.Join(dir, "journal.jsonl")

	var stdout, stderr bytes.Buffer
	code := Run(t.Context(), []string{
		"deploy", "code",
		"--server-artifact", server,
		"--auth-artifact", auth,
		"--server-binary", filepath.Join(dir, "bin", "server"),
		"--auth-binary", filepath.Join(dir, "bin", "portal"),
		"--snapshot-dir", filepath.Join(dir, "snapshots"),
		"--backup-dir", filepath.Join(dir, "builds"),
		"--journal", journal,
		"--db", filepath.Join(dir, "auth.db"),
	}, &stdout, &stderr)

	if code != 3 {
		t.Fatalf("exit = %d\nstdout=%s\nstderr=%s", code, stdout.String(), stderr.String())
	}
	if !strings.Contains(stdout.String(), "refusing destructive deploy without --yes") {
		t.Fatalf("stdout = %q", stdout.String())
	}
}

func TestDeployStatusEmptyJournal(t *testing.T) {
	dir := t.TempDir()
	journal := filepath.Join(dir, "journal.jsonl")
	var stdout, stderr bytes.Buffer
	code := Run(t.Context(), []string{
		"deploy", "status", "--json", "--journal", journal,
	}, &stdout, &stderr)
	if code != 0 {
		t.Fatalf("exit = %d, stderr = %s", code, stderr.String())
	}
	var document struct {
		Entries []any `json:"entries"`
	}
	if err := json.Unmarshal(stdout.Bytes(), &document); err != nil {
		t.Fatalf("decode status JSON: %v (%s)", err, stdout.String())
	}
	if len(document.Entries) != 0 {
		t.Fatalf("entries = %v", document.Entries)
	}
}
