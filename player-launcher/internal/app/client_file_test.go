package app

import (
	"os"
	"path/filepath"
	"testing"
)

func TestClientFilePresent(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, "RpgGodot")
	if err := os.WriteFile(file, []byte("binary"), 0o755); err != nil {
		t.Fatalf("write client: %v", err)
	}

	if !clientFilePresent(file) {
		t.Fatal("existing client file was reported missing")
	}
	if clientFilePresent(dir) {
		t.Fatal("a directory was reported as a client binary")
	}
	if clientFilePresent(filepath.Join(dir, "missing")) {
		t.Fatal("missing client was reported present")
	}
	if clientFilePresent("") {
		t.Fatal("empty path was reported present")
	}
}
