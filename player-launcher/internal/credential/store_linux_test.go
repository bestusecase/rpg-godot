//go:build linux

package credential

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// fakeSecretTool installs a secret-tool replacement that keeps one item in a
// directory. It records its arguments so a test can prove the secret only ever
// travels on standard input.
func fakeSecretTool(t *testing.T) (stateDir string) {
	t.Helper()
	dir := t.TempDir()
	stateDir = t.TempDir()
	script := `#!/bin/sh
set -eu
PATH="/usr/bin:/bin:$PATH"
export PATH
state="` + stateDir + `"
printf '%s\n' "$*" >> "$state/argv"

if [ "${FAKE_SECRET_TOOL_BROKEN:-}" = "1" ]; then
	echo "secret-tool: Could not connect: No such file or directory" >&2
	exit 1
fi

case "$1" in
	store)
		cat > "$state/secret"
		;;
	lookup)
		if [ ! -f "$state/secret" ]; then
			exit 1
		fi
		cat "$state/secret"
		;;
	clear)
		if [ ! -f "$state/secret" ]; then
			exit 1
		fi
		rm -f "$state/secret"
		;;
	*)
		exit 2
		;;
esac
`
	path := filepath.Join(dir, "secret-tool")
	if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake secret-tool: %v", err)
	}
	t.Setenv("PATH", dir)
	return stateDir
}

func TestSecretToolStoreSaveLoadAndIdempotentDelete(t *testing.T) {
	stateDir := fakeSecretTool(t)
	store := newStore()
	ctx := context.Background()

	const password = "correct horse battery staple"
	value := Credential{
		Email:    "player@example.com",
		AuthURL:  "https://auth.example.com",
		Password: password,
	}
	if err := store.Save(ctx, value); err != nil {
		t.Fatalf("Save() error = %v", err)
	}
	loaded, err := store.Load(ctx)
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if loaded != value {
		t.Fatalf("Load() = %+v, want %+v", loaded, value)
	}

	arguments, err := os.ReadFile(filepath.Join(stateDir, "argv"))
	if err != nil {
		t.Fatalf("read recorded arguments: %v", err)
	}
	if strings.Contains(string(arguments), password) {
		t.Fatalf("secret-tool received the password in its arguments:\n%s", arguments)
	}
	if !strings.Contains(string(arguments), "service rpg-godot") ||
		!strings.Contains(string(arguments), "purpose player-password") {
		t.Fatalf("secret-tool arguments do not select the launcher item:\n%s", arguments)
	}

	if err := store.Delete(ctx); err != nil {
		t.Fatalf("Delete() error = %v", err)
	}
	if _, err := store.Load(ctx); !errors.Is(err, ErrNotFound) {
		t.Fatalf("Load() after Delete() error = %v, want ErrNotFound", err)
	}
	if err := store.Delete(ctx); err != nil {
		t.Fatalf("second Delete() error = %v, want an idempotent revoke", err)
	}
}

func TestSecretToolStoreSaveReplacesTheRecord(t *testing.T) {
	fakeSecretTool(t)
	store := newStore()
	ctx := context.Background()

	first := Credential{Email: "first@example.com", AuthURL: "https://first.example.com", Password: "first password"}
	second := Credential{Email: "second@example.com", AuthURL: "https://second.example.com", Password: "second password"}
	if err := store.Save(ctx, first); err != nil {
		t.Fatalf("Save(first) error = %v", err)
	}
	if err := store.Save(ctx, second); err != nil {
		t.Fatalf("Save(second) error = %v", err)
	}
	loaded, err := store.Load(ctx)
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if loaded != second {
		t.Fatalf("Load() = %+v, want the replacement credential", loaded)
	}
}

func TestSecretToolStoreReportsUnavailableWithoutLeakingTheSecret(t *testing.T) {
	fakeSecretTool(t)
	t.Setenv("FAKE_SECRET_TOOL_BROKEN", "1")
	store := newStore()
	ctx := context.Background()
	const password = "correct horse battery staple"
	value := Credential{Email: "player@example.com", AuthURL: "https://auth.example.com", Password: password}

	cases := []struct {
		name string
		call func() error
	}{
		{"save", func() error { return store.Save(ctx, value) }},
		{"load", func() error { _, err := store.Load(ctx); return err }},
		{"delete", func() error { return store.Delete(ctx) }},
	}
	for _, test := range cases {
		err := test.call()
		if !errors.Is(err, ErrUnavailable) {
			t.Errorf("%s error = %v, want ErrUnavailable", test.name, err)
		}
		if err != nil && strings.Contains(err.Error(), password) {
			t.Errorf("%s error leaks the password: %v", test.name, err)
		}
	}
}

func TestSecretToolStoreReportsMissingBinary(t *testing.T) {
	t.Setenv("PATH", t.TempDir())
	store := newStore()
	ctx := context.Background()

	_, err := store.Load(ctx)
	if !errors.Is(err, ErrUnavailable) {
		t.Fatalf("Load() error = %v, want ErrUnavailable", err)
	}
	if !strings.Contains(err.Error(), "secret-tool") {
		t.Fatalf("Load() error = %v, want a message naming secret-tool", err)
	}
	if err := store.Save(ctx, Credential{Email: "a@b", AuthURL: "https://auth.example.com", Password: "x"}); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("Save() error = %v, want ErrUnavailable", err)
	}
	if err := store.Delete(ctx); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("Delete() error = %v, want ErrUnavailable", err)
	}
}
