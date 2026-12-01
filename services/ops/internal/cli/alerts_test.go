package cli

import (
	"bytes"
	"context"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/observability/alert"
	"github.com/bestusecase/rpg-godot/services/observability/email"
	"github.com/bestusecase/rpg-godot/services/ops/internal/status"
)

func testAlertManager(t *testing.T, fake *email.Fake) *alert.Manager {
	t.Helper()
	manager, err := alert.New(alert.Options{
		Service:      "rpg-godot-ops",
		Recipient:    "ops@example.test",
		Provider:     fake,
		DedupeWindow: 10 * time.Minute,
		Now:          func() time.Time { return time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC) },
	})
	if err != nil {
		t.Fatal(err)
	}
	return manager
}

func TestAlertCrashCommandEmailsOnceAndRecovers(t *testing.T) {
	fake := email.NewFake()
	manager := testAlertManager(t, fake)
	var stdout, stderr bytes.Buffer

	if code := runAlert(context.Background(), []string{"crash", "rpg-godot-auth"}, manager, true, &stdout, &stderr); code != 0 {
		t.Fatalf("exit = %d, stderr = %s", code, stderr.String())
	}
	if code := runAlert(context.Background(), []string{"crash", "rpg-godot-auth"}, manager, true, &stdout, &stderr); code != 0 {
		t.Fatalf("exit = %d, stderr = %s", code, stderr.String())
	}
	if got := len(fake.Messages()); got != 1 {
		t.Fatalf("message count = %d, want 1", got)
	}
	if !strings.Contains(fake.Messages()[0].Subject, "rpg-godot-auth") {
		t.Fatalf("subject = %q", fake.Messages()[0].Subject)
	}

	stdout.Reset()
	if code := runAlert(context.Background(), []string{"recover", "rpg-godot-auth"}, manager, true, &stdout, &stderr); code != 0 {
		t.Fatalf("recover exit = %d, stderr = %s", code, stderr.String())
	}
	if got := len(fake.Messages()); got != 2 {
		t.Fatalf("message count after recovery = %d, want 2", got)
	}
	if !strings.Contains(fake.Messages()[1].Subject, "recovered") {
		t.Fatalf("recovery subject = %q", fake.Messages()[1].Subject)
	}
}

func TestNotifyStatusRaisesAndRecovers(t *testing.T) {
	fake := email.NewFake()
	manager := testAlertManager(t, fake)
	logger := slog.New(slog.DiscardHandler)

	degraded := status.Report{
		Overall:  status.OverallDegraded,
		ExitCode: status.ExitDegraded,
		Auth:     status.AuthReport{Status: "unavailable", Error: "connection refused"},
		Errors:   []string{"auth health is unavailable: connection refused"},
	}
	notifyStatus(context.Background(), degraded, status.ExitDegraded, manager, logger)
	if got := len(fake.Messages()); got != 1 {
		t.Fatalf("degraded message count = %d", got)
	}
	if !strings.Contains(fake.Messages()[0].Subject, "health_degraded") {
		t.Fatalf("subject = %q", fake.Messages()[0].Subject)
	}

	// Raise a crash lane too, then prove a healthy probe recovers both.
	if _, err := manager.Raise(context.Background(), alert.Event{
		Event:       "crash",
		Service:     "rpg-godot-auth",
		Fingerprint: "rpg-godot-auth/crash",
	}); err != nil {
		t.Fatal(err)
	}
	healthy := status.Report{
		Overall:    status.OverallOK,
		Auth:       status.AuthReport{Status: "ok"},
		GameServer: status.GameReport{Status: "ok"},
		Worker:     status.WorkerReport{Status: "ok"},
	}
	notifyStatus(context.Background(), healthy, status.ExitOK, manager, logger)
	if got := len(fake.Messages()); got != 4 {
		t.Fatalf("message count after recovery = %d, want 4", got)
	}
	recovered := 0
	for _, message := range fake.Messages() {
		if strings.Contains(message.Subject, "recovered") {
			recovered++
		}
	}
	if recovered != 2 {
		t.Fatalf("recovery message count = %d, want 2", recovered)
	}
}
