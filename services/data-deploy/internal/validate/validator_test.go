package validate

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

// These tests write and execute temporary fake Godot binaries. They run
// sequentially (no t.Parallel): a concurrent fork can inherit another test's
// open write descriptor and make exec fail with ETXTBSY on Linux.

func writeFakeGodot(t *testing.T, body string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "fake-godot")
	script := "#!/bin/sh\n" + body + "\n"
	if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake godot: %v", err)
	}
	return path
}

func projectWithCache(t *testing.T) string {
	t.Helper()
	directory := t.TempDir()
	cache := filepath.Join(directory, ".godot", "global_script_class_cache.cfg")
	if err := os.MkdirAll(filepath.Dir(cache), 0o755); err != nil {
		t.Fatalf("create cache directory: %v", err)
	}
	if err := os.WriteFile(cache, []byte(""), 0o644); err != nil {
		t.Fatalf("write cache: %v", err)
	}
	return directory
}

func TestGodotValidatorAcceptsPassMarker(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("fake shell binary requires a Unix shell")
	}
	binary := writeFakeGodot(t, `echo "CONTENT VALIDATION: PASS"`)
	result := (GodotValidator{Binary: binary, Timeout: 5 * time.Second}).Validate(
		context.Background(), projectWithCache(t), "content/manifest.json",
	)
	if !result.Valid {
		t.Fatalf("Valid = false, errors = %v, output = %s", result.Errors, result.Output)
	}
	if !strings.Contains(result.Output, passMarker) {
		t.Fatalf("output = %q, want pass marker", result.Output)
	}
}

func TestGodotValidatorRejectsNonZeroExit(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("fake shell binary requires a Unix shell")
	}
	binary := writeFakeGodot(t, `
echo "CONTENT VALIDATION ERROR: duplicate stable id 'greatsword'"
echo "CONTENT VALIDATION: FAIL"
exit 1
`)
	result := (GodotValidator{Binary: binary, Timeout: 5 * time.Second}).Validate(
		context.Background(), projectWithCache(t), "content/manifest.json",
	)
	if result.Valid {
		t.Fatal("Valid = true for a non-zero validator exit")
	}
	if len(result.Errors) == 0 || !strings.Contains(strings.Join(result.Errors, "\n"), "duplicate stable id") {
		t.Fatalf("Errors = %v, want the structured validator message", result.Errors)
	}
}

func TestGodotValidatorRejectsIncompatiblePack(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("fake shell binary requires a Unix shell")
	}
	binary := writeFakeGodot(t, `
echo "CONTENT VALIDATION ERROR: pack requires protocol 2, build speaks 1"
echo "CONTENT VALIDATION: INCOMPATIBLE"
exit 1
`)
	result := (GodotValidator{Binary: binary, Timeout: 5 * time.Second}).Validate(
		context.Background(), projectWithCache(t), "content/manifest.json",
	)
	if result.Valid {
		t.Fatal("Valid = true for an incompatible pack")
	}
	if !result.Incompatible {
		t.Fatal("Incompatible = false, want true")
	}
}

func TestGodotValidatorTimesOut(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("fake shell binary requires a Unix shell")
	}
	binary := writeFakeGodot(t, `sleep 30`)
	started := time.Now()
	result := (GodotValidator{Binary: binary, Timeout: 150 * time.Millisecond}).Validate(
		context.Background(), projectWithCache(t), "content/manifest.json",
	)
	if result.Valid {
		t.Fatal("Valid = true for a timed-out validator")
	}
	if elapsed := time.Since(started); elapsed > 5*time.Second {
		t.Fatalf("timeout took %v, process was not killed promptly", elapsed)
	}
	if !strings.Contains(strings.Join(result.Errors, "\n"), "timed out") {
		t.Fatalf("Errors = %v, want a timeout message", result.Errors)
	}
}

func TestGodotValidatorRejectsFailedImport(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("fake shell binary requires a Unix shell")
	}
	binary := writeFakeGodot(t, `
for argument in "$@"; do
  if [ "$argument" = "--import" ]; then
    echo "IMPORT ERROR: script parse failure"
    exit 7
  fi
done
echo "CONTENT VALIDATION: PASS"
`)
	result := (GodotValidator{Binary: binary, Timeout: 5 * time.Second}).Validate(
		context.Background(), t.TempDir(), "content/manifest.json",
	)
	if result.Valid {
		t.Fatal("Valid = true when the import pass failed")
	}
	if !strings.Contains(strings.Join(result.Errors, "\n"), "import failed") {
		t.Fatalf("Errors = %v, want an import failure", result.Errors)
	}
}

func TestGodotValidatorSkipsImportWhenCacheExists(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("fake shell binary requires a Unix shell")
	}
	binary := writeFakeGodot(t, `
for argument in "$@"; do
  if [ "$argument" = "--import" ]; then
    echo "unexpected import"
    exit 9
  fi
done
echo "CONTENT VALIDATION: PASS"
`)
	result := (GodotValidator{Binary: binary, Timeout: 5 * time.Second}).Validate(
		context.Background(), projectWithCache(t), "content/manifest.json",
	)
	if !result.Valid {
		t.Fatalf("Valid = false, errors = %v", result.Errors)
	}
}
