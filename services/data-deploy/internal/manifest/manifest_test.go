package manifest

import (
	"os"
	"path/filepath"
	"testing"
)

func writeManifest(t *testing.T, body string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "manifest.json")
	if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
		t.Fatalf("write manifest: %v", err)
	}
	return path
}

func TestReadAndStamp(t *testing.T) {
	t.Parallel()

	path := writeManifest(t, `{
	"content_schema_version": 1,
	"content_version": "1.8.0",
	"source_commit": "local",
	"resources": []
}
`)
	info, err := Read(path)
	if err != nil {
		t.Fatalf("Read: %v", err)
	}
	if info.ContentVersion != "1.8.0" || info.SourceCommit != "local" {
		t.Fatalf("Read = %+v", info)
	}

	if err := Stamp(path, "0123456789abcdef"); err != nil {
		t.Fatalf("Stamp: %v", err)
	}
	info, err = Read(path)
	if err != nil {
		t.Fatalf("Read after Stamp: %v", err)
	}
	if info.ContentVersion != "1.8.0" {
		t.Fatalf("content_version = %q, want 1.8.0", info.ContentVersion)
	}
	if info.SourceCommit != "0123456789abcdef" {
		t.Fatalf("source_commit = %q", info.SourceCommit)
	}
}

func TestReadRejectsMissingVersion(t *testing.T) {
	t.Parallel()

	for name, body := range map[string]string{
		"missing": `{"resources":[]}`,
		"empty":   `{"content_version":""}`,
		"wrong":   `{"content_version":2}`,
		"invalid": `not json`,
	} {
		body := body
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			if _, err := Read(writeManifest(t, body)); err == nil {
				t.Fatal("Read succeeded, want an error")
			}
		})
	}
}
