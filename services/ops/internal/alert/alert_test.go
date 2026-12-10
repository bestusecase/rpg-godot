package alert

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestNotifyLogsAndPostsWebhook(t *testing.T) {
	var received Event
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if request.Method != http.MethodPost {
			t.Errorf("method = %s", request.Method)
		}
		if request.Header.Get("Content-Type") != "application/json" {
			t.Errorf("content type = %q", request.Header.Get("Content-Type"))
		}
		if err := json.NewDecoder(request.Body).Decode(&received); err != nil {
			t.Errorf("decode webhook: %v", err)
		}
		writer.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()

	var log bytes.Buffer
	notifier := New(&log, server.URL, nil, server.Client())
	notifier.Now = func() time.Time { return time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC) }
	event := Event{
		Event: "backup_failed", Severity: "error", Message: "disk full",
		Data: map[string]string{"operation": "backup"},
	}
	if err := notifier.Notify(t.Context(), event); err != nil {
		t.Fatalf("Notify: %v", err)
	}
	if !strings.Contains(log.String(), `"event":"backup_failed"`) {
		t.Fatalf("log = %q", log.String())
	}
	var logged Event
	if err := json.Unmarshal(bytes.TrimSpace(log.Bytes()), &logged); err != nil {
		t.Fatalf("decode log: %v", err)
	}
	if logged.At.IsZero() {
		t.Fatal("logged event has no timestamp")
	}
	if received.Event != "backup_failed" || received.Message != "disk full" {
		t.Fatalf("webhook event = %+v", received)
	}
}

func TestNotifyRunsCommandWithEventOnStdin(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "event.json")
	notifier := New(nil, "", []string{"sh", "-c", "cat > " + target}, nil)
	if err := notifier.Notify(t.Context(), Event{
		Event: "restore_drill_failed", Message: "wrong key",
	}); err != nil {
		t.Fatalf("Notify: %v", err)
	}
	raw, err := os.ReadFile(target)
	if err != nil {
		t.Fatal(err)
	}
	var event Event
	if err := json.Unmarshal(raw, &event); err != nil {
		t.Fatalf("decode command event: %v", err)
	}
	if event.Event != "restore_drill_failed" {
		t.Fatalf("event = %+v", event)
	}
}

func TestNotifyReportsFailingWebhook(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		http.Error(writer, "nope", http.StatusInternalServerError)
	}))
	defer server.Close()
	notifier := New(&bytes.Buffer{}, server.URL, nil, server.Client())
	err := notifier.Notify(t.Context(), Event{Event: "backup_failed"})
	if err == nil || !strings.Contains(err.Error(), "500") {
		t.Fatalf("error = %v", err)
	}
}
