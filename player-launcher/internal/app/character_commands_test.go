package app

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/session"
)

func writeTestSession(t *testing.T, authURL string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "session.json")
	if err := session.Save(path, session.Session{
		Version:   session.Version,
		AuthURL:   authURL,
		Token:     "opaque-session-token",
		ExpiresAt: time.Now().Add(time.Hour).Unix(),
		AccountID: 42,
		Email:     "player@example.com",
	}); err != nil {
		t.Fatalf("save session: %v", err)
	}
	return path
}

func TestCharacterListRendersTheRoster(t *testing.T) {
	var authorized string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/characters/list" {
			t.Errorf("path = %q", r.URL.Path)
		}
		authorized = r.Header.Get("Authorization")
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{
			"status":"ok",
			"characters":[
				{"id":7,"name":"Aria","body_color":"#aabbcc","created_at":"2026-03-01T10:00:00Z"},
				{"id":8,"name":"Élodie","body_color":"blue","created_at":"2026-03-01T10:01:00Z"}
			],
			"selected_id":8,
			"limit":3
		}`)
	}))
	t.Cleanup(server.Close)

	code, stdout, stderr := runCLI(t, "",
		"character", "list", "--session-file", writeTestSession(t, server.URL))
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if authorized != "Bearer opaque-session-token" {
		t.Fatalf("Authorization = %q", authorized)
	}
	for _, want := range []string{"Characters (2/3)", "Aria", "Élodie", "* 8", "selected character"} {
		if !strings.Contains(stdout, want) {
			t.Fatalf("stdout is missing %q:\n%s", want, stdout)
		}
	}
	if strings.Contains(stdout, "opaque-session-token") {
		t.Fatalf("stdout leaks the session token:\n%s", stdout)
	}
}

func TestCharacterCreateSendsNameAndColour(t *testing.T) {
	var received map[string]string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/characters/create" {
			t.Errorf("path = %q", r.URL.Path)
		}
		if err := json.NewDecoder(r.Body).Decode(&received); err != nil {
			t.Errorf("decode create request: %v", err)
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusCreated)
		_, _ = io.WriteString(w, `{
			"status":"created",
			"character":{"id":9,"name":"Élodie","body_color":"#aabbcc","created_at":"2026-03-01T10:00:00Z"},
			"selected_id":9
		}`)
	}))
	t.Cleanup(server.Close)

	code, stdout, stderr := runCLI(t, "",
		"character", "create",
		"--name", "Élodie",
		"--body-color", "#AABBCC",
		"--session-file", writeTestSession(t, server.URL),
	)
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if received["name"] != "Élodie" || received["body_color"] != "#AABBCC" {
		t.Fatalf("request body = %v", received)
	}
	if !strings.Contains(stdout, "Created character Élodie") {
		t.Fatalf("stdout = %q", stdout)
	}
}

func TestCharacterSelectSendsTheCharacterID(t *testing.T) {
	var received map[string]int64
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/characters/select" {
			t.Errorf("path = %q", r.URL.Path)
		}
		if err := json.NewDecoder(r.Body).Decode(&received); err != nil {
			t.Errorf("decode select request: %v", err)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{
			"status":"selected",
			"character":{"id":8,"name":"Aria","body_color":"#aabbcc","created_at":"2026-03-01T10:00:00Z"},
			"selected_id":8
		}`)
	}))
	t.Cleanup(server.Close)

	code, stdout, stderr := runCLI(t, "",
		"character", "select", "--id", "8", "--session-file", writeTestSession(t, server.URL))
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if received["character_id"] != 8 {
		t.Fatalf("request body = %v", received)
	}
	if !strings.Contains(stdout, "Selected character Aria") {
		t.Fatalf("stdout = %q", stdout)
	}
}

func TestCharacterDeleteRequiresTheTypedName(t *testing.T) {
	var received map[string]any
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/characters/delete" {
			t.Errorf("path = %q", r.URL.Path)
		}
		if err := json.NewDecoder(r.Body).Decode(&received); err != nil {
			t.Errorf("decode delete request: %v", err)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{
			"status":"deleted",
			"name":"Aria",
			"selected_id":0,
			"message":"Character deleted."
		}`)
	}))
	t.Cleanup(server.Close)
	sessionPath := writeTestSession(t, server.URL)

	code, _, stderr := runCLI(t, "", "character", "delete", "--id", "7", "--session-file", sessionPath)
	if code != ExitUsage {
		t.Fatalf("missing confirmation exit = %d, want %d (stderr %q)", code, ExitUsage, stderr)
	}

	code, stdout, stderr := runCLI(t, "",
		"character", "delete", "--id", "7", "--confirm-name", "Aria", "--session-file", sessionPath)
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if int64(received["character_id"].(float64)) != 7 || received["name"] != "Aria" {
		t.Fatalf("request body = %v", received)
	}
	if !strings.Contains(stdout, "Deleted character Aria") || !strings.Contains(stdout, "slot is free") {
		t.Fatalf("stdout = %q", stdout)
	}
}

func TestCharacterArchiveListsPublicDeathsWithoutASession(t *testing.T) {
	var (
		authorized string
		path       string
	)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path = r.URL.Path
		authorized = r.Header.Get("Authorization")
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{
			"status":"ok",
			"characters":[
				{"name":"Ayla","died_at":"2026-03-01T10:00:00Z"},
				{"name":"Élodie","died_at":"2026-02-28T09:30:00Z"}
			],
			"limit":50
		}`)
	}))
	t.Cleanup(server.Close)

	code, stdout, stderr := runCLI(t, "",
		"character", "archive", "--auth-url", server.URL)
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if path != "/api/v1/archive/list" {
		t.Fatalf("path = %q", path)
	}
	if authorized != "" {
		t.Fatalf("public archive sent Authorization = %q", authorized)
	}
	for _, want := range []string{
		"Dead archive (2)",
		"Ayla",
		"2026-03-01 10:00:00 UTC",
		"Élodie",
		"2026-02-28 09:30:00 UTC",
		"newest fifty",
	} {
		if !strings.Contains(stdout, want) {
			t.Fatalf("stdout is missing %q:\n%s", want, stdout)
		}
	}
}

func TestCharacterArchiveUsesTheSavedAuthURL(t *testing.T) {
	var path string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path = r.URL.Path
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"status":"ok","characters":[],"limit":50}`)
	}))
	t.Cleanup(server.Close)

	code, stdout, stderr := runCLI(t, "",
		"character", "archive", "--session-file", writeTestSession(t, server.URL))
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if path != "/api/v1/archive/list" {
		t.Fatalf("path = %q", path)
	}
	if !strings.Contains(stdout, "The dead archive is empty.") {
		t.Fatalf("stdout = %q", stdout)
	}
}

func TestCharacterErrorsAreClearInTheLauncher(t *testing.T) {
	cases := []struct {
		status  string
		message string
		want    string
	}{
		{"invalid_character_name", "bad name", "Character name is invalid"},
		{"duplicate_character_name", "duplicate", "already exists"},
		{"character_limit", "limit", "already has three living characters"},
		{"name_mismatch", "mismatch", "typed name does not match"},
		{"character_not_found", "missing", "Character not found"},
		{"invalid_session", "expired", "Session is invalid or expired"},
	}
	for _, testCase := range cases {
		t.Run(testCase.status, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(http.StatusConflict)
				_ = json.NewEncoder(w).Encode(map[string]string{
					"status": testCase.status,
					"error":  testCase.message,
				})
			}))
			t.Cleanup(server.Close)

			code, _, stderr := runCLI(t, "", "character", "create",
				"--name", "Aria", "--body-color", "#112233",
				"--session-file", writeTestSession(t, server.URL))
			if code != ExitError {
				t.Fatalf("exit = %d, want %d", code, ExitError)
			}
			if !strings.Contains(stderr, testCase.want) {
				t.Fatalf("stderr = %q, want %q", stderr, testCase.want)
			}
		})
	}
}

func TestCharacterCommandRequiresASavedSession(t *testing.T) {
	path := filepath.Join(t.TempDir(), "missing", "session.json")
	code, _, stderr := runCLI(t, "", "character", "list", "--session-file", path)
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if !strings.Contains(stderr, "log in first") {
		t.Fatalf("stderr = %q", stderr)
	}
}
