package alert_test

import (
	"context"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/observability/alert"
	"github.com/bestusecase/rpg-godot/services/observability/email"
)

func fixedClock() (func() time.Time, func(time.Duration)) {
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	return func() time.Time { return now }, func(delta time.Duration) { now = now.Add(delta) }
}

func newManager(t *testing.T, fake *email.Fake, statePath string, now func() time.Time) *alert.Manager {
	t.Helper()
	manager, err := alert.New(alert.Options{
		Service:      "rpg-godot-auth",
		Recipient:    "ops@example.test",
		From:         "alerts@example.test",
		Provider:     fake,
		StatePath:    statePath,
		DedupeWindow: 10 * time.Minute,
		Now:          now,
	})
	if err != nil {
		t.Fatal(err)
	}
	return manager
}

func TestRaiseSendsOneEmailAndSuppressesRepeats(t *testing.T) {
	fake := email.NewFake()
	now, advance := fixedClock()
	manager := newManager(t, fake, "", now)

	event := alert.Event{
		Event:   "crash",
		Message: "process exited",
		Data:    map[string]string{"unit": "rpg-godot-auth.service"},
	}
	sent, err := manager.Raise(context.Background(), event)
	if err != nil || !sent {
		t.Fatalf("Raise() = %v, %v", sent, err)
	}
	if got := len(fake.Messages()); got != 1 {
		t.Fatalf("message count = %d, want 1", got)
	}
	first := fake.Messages()[0]
	if first.To != "ops@example.test" || !strings.Contains(first.Subject, "crash") {
		t.Fatalf("message = %+v", first)
	}
	if !strings.Contains(first.Text, "service: rpg-godot-auth") {
		t.Fatalf("body = %q", first.Text)
	}

	advance(2 * time.Minute)
	sent, err = manager.Raise(context.Background(), event)
	if err != nil {
		t.Fatal(err)
	}
	if sent {
		t.Fatal("repeat inside the dedupe window was emailed")
	}
	if got := len(fake.Messages()); got != 1 {
		t.Fatalf("message count after dedupe = %d, want 1", got)
	}

	advance(11 * time.Minute)
	sent, err = manager.Raise(context.Background(), event)
	if err != nil || !sent {
		t.Fatalf("Raise() after window = %v, %v", sent, err)
	}
	if got := len(fake.Messages()); got != 2 {
		t.Fatalf("message count after window = %d, want 2", got)
	}
	if !strings.Contains(fake.Messages()[1].Text, "occurrences: 3") {
		t.Fatalf("repeat count missing: %q", fake.Messages()[1].Text)
	}
}

func TestDifferentFingerprintsAreNotDeduped(t *testing.T) {
	fake := email.NewFake()
	now, _ := fixedClock()
	manager := newManager(t, fake, "", now)

	if _, err := manager.Raise(context.Background(), alert.Event{Event: "crash", Service: "auth"}); err != nil {
		t.Fatal(err)
	}
	if _, err := manager.Raise(context.Background(), alert.Event{Event: "backup_failed", Service: "backup"}); err != nil {
		t.Fatal(err)
	}
	if got := len(fake.Messages()); got != 2 {
		t.Fatalf("message count = %d, want 2", got)
	}
}

func TestRecoverSendsExactlyOneRecoveryEmail(t *testing.T) {
	fake := email.NewFake()
	now, advance := fixedClock()
	manager := newManager(t, fake, "", now)

	event := alert.Event{Event: "crash", Message: "process exited"}
	if _, err := manager.Raise(context.Background(), event); err != nil {
		t.Fatal(err)
	}
	advance(time.Minute)
	recovered, err := manager.Recover(context.Background(), "rpg-godot-auth/crash", "service is healthy again")
	if err != nil || !recovered {
		t.Fatalf("Recover() = %v, %v", recovered, err)
	}
	if got := len(fake.Messages()); got != 2 {
		t.Fatalf("message count = %d, want 2", got)
	}
	recovery := fake.Messages()[1]
	if !strings.Contains(recovery.Subject, "recovered") || !strings.Contains(recovery.Text, "service is healthy again") {
		t.Fatalf("recovery = %+v", recovery)
	}

	recovered, err = manager.Recover(context.Background(), "rpg-godot-auth/crash", "duplicate")
	if err != nil {
		t.Fatal(err)
	}
	if recovered {
		t.Fatal("duplicate recovery was emailed")
	}
	if got := len(fake.Messages()); got != 2 {
		t.Fatalf("message count after duplicate recovery = %d, want 2", got)
	}
}

func TestRecoveryAllowsANewAlert(t *testing.T) {
	fake := email.NewFake()
	now, advance := fixedClock()
	manager := newManager(t, fake, "", now)

	event := alert.Event{Event: "crash"}
	if _, err := manager.Raise(context.Background(), event); err != nil {
		t.Fatal(err)
	}
	if _, err := manager.Recover(context.Background(), "rpg-godot-auth/crash", "back"); err != nil {
		t.Fatal(err)
	}
	advance(time.Second)
	sent, err := manager.Raise(context.Background(), event)
	if err != nil || !sent {
		t.Fatalf("Raise after recovery = %v, %v", sent, err)
	}
	if got := len(fake.Messages()); got != 3 {
		t.Fatalf("message count = %d, want 3", got)
	}
}

func TestStatePersistsDedupeAcrossManagers(t *testing.T) {
	fake := email.NewFake()
	now, _ := fixedClock()
	statePath := t.TempDir() + "/alerts.json"

	first := newManager(t, fake, statePath, now)
	if _, err := first.Raise(context.Background(), alert.Event{Event: "crash"}); err != nil {
		t.Fatal(err)
	}

	second, err := alert.New(alert.Options{
		Service:      "rpg-godot-auth",
		Recipient:    "ops@example.test",
		Provider:     fake,
		StatePath:    statePath,
		DedupeWindow: 10 * time.Minute,
		Now:          now,
	})
	if err != nil {
		t.Fatal(err)
	}
	sent, err := second.Raise(context.Background(), alert.Event{Event: "crash"})
	if err != nil {
		t.Fatal(err)
	}
	if sent {
		t.Fatal("a new process inside the dedupe window emailed a repeat")
	}
	if got := len(fake.Messages()); got != 1 {
		t.Fatalf("message count = %d, want 1", got)
	}
	active, err := second.Active()
	if err != nil {
		t.Fatal(err)
	}
	if len(active) != 1 || active[0] != "rpg-godot-auth/crash" {
		t.Fatalf("active = %v", active)
	}
	info, err := os.Stat(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if got := info.Mode().Perm(); got != 0o640 {
		t.Fatalf("state file mode = %o, want 640", got)
	}
}

func TestAlertEmailNeverContainsInjectedSecrets(t *testing.T) {
	fake := email.NewFake()
	now, _ := fixedClock()
	manager := newManager(t, fake, "", now)

	_, err := manager.Raise(context.Background(), alert.Event{
		Event:   "auth_error",
		Message: "login failed password=correct-horse Authorization: Bearer header-token session_token=session-secret",
		Data: map[string]string{
			"join_code":     "JOIN-SECRET",
			"game_token":    "GAME-SECRET",
			"cookie":        "COOKIE-SECRET",
			"safe_context":  "operation=login",
			"nested_secret": "token=NESTED-SECRET",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(fake.Messages()) != 1 {
		t.Fatalf("message count = %d", len(fake.Messages()))
	}
	text := fake.Messages()[0].Subject + "\n" + fake.Messages()[0].Text
	for _, secret := range []string{
		"correct-horse", "header-token", "session-secret", "JOIN-SECRET",
		"GAME-SECRET", "COOKIE-SECRET", "NESTED-SECRET",
	} {
		if strings.Contains(text, secret) {
			t.Errorf("email leaked %q:\n%s", secret, text)
		}
	}
	if !strings.Contains(text, "operation=login") {
		t.Errorf("safe context was removed:\n%s", text)
	}
}
