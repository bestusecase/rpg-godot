package alert

import (
	"bytes"
	"context"
	"strings"
	"testing"
	"time"

	shared "github.com/bestusecase/rpg-godot/services/observability/alert"
	"github.com/bestusecase/rpg-godot/services/observability/email"
)

func TestNotifierDeliversCrashEmailAndRecovers(t *testing.T) {
	fake := email.NewFake()
	manager, err := shared.New(shared.Options{
		Service:      "rpg-godot-server",
		Recipient:    "ops@example.test",
		Provider:     fake,
		DedupeWindow: 10 * time.Minute,
		Now:          func() time.Time { return time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC) },
	})
	if err != nil {
		t.Fatal(err)
	}
	var log bytes.Buffer
	notifier := NewWithEmail(&log, "", nil, nil, manager)

	event := Event{
		Event:    "crash",
		Service:  "rpg-godot-server",
		Severity: "error",
		Message:  "unit entered failed state",
	}
	if err := notifier.Notify(context.Background(), event); err != nil {
		t.Fatalf("Notify() error = %v", err)
	}
	if got := len(fake.Messages()); got != 1 {
		t.Fatalf("message count = %d", got)
	}
	if !strings.Contains(fake.Messages()[0].Subject, "rpg-godot-server") {
		t.Fatalf("subject = %q", fake.Messages()[0].Subject)
	}

	if err := notifier.Notify(context.Background(), event); err != nil {
		t.Fatalf("repeat Notify() error = %v", err)
	}
	if got := len(fake.Messages()); got != 1 {
		t.Fatalf("dedupe sent another message: %d", got)
	}

	recovered, err := manager.Recover(context.Background(), "rpg-godot-server/crash", "unit active")
	if err != nil || !recovered {
		t.Fatalf("Recover() = %v, %v", recovered, err)
	}
	if got := len(fake.Messages()); got != 2 {
		t.Fatalf("message count after recovery = %d", got)
	}
	if !strings.Contains(fake.Messages()[1].Subject, "recovered") {
		t.Fatalf("recovery subject = %q", fake.Messages()[1].Subject)
	}
}

func TestNotifierRedactsSecretsBeforeEverySink(t *testing.T) {
	fake := email.NewFake()
	manager, err := shared.New(shared.Options{
		Service:      "rpg-godot-backup",
		Recipient:    "ops@example.test",
		Provider:     fake,
		DedupeWindow: 10 * time.Minute,
		Now:          func() time.Time { return time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC) },
	})
	if err != nil {
		t.Fatal(err)
	}
	var log bytes.Buffer
	notifier := NewWithEmail(&log, "", nil, nil, manager)
	err = notifier.Notify(context.Background(), Event{
		Event:   "backup_failed",
		Message: "password=LOG-PASSWORD token=LOG-TOKEN",
		Data: map[string]string{
			"join_code":     "JOIN-SECRET",
			"authorization": "Bearer HEADER-SECRET",
			"cookie":        "COOKIE-SECRET",
			"operation":     "backup",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	text := log.String()
	if len(fake.Messages()) != 1 {
		t.Fatalf("email count = %d", len(fake.Messages()))
	}
	text += fake.Messages()[0].Subject + fake.Messages()[0].Text
	for _, secret := range []string{"LOG-PASSWORD", "LOG-TOKEN", "JOIN-SECRET", "HEADER-SECRET", "COOKIE-SECRET"} {
		if strings.Contains(text, secret) {
			t.Errorf("secret %q reached a sink:\n%s", secret, text)
		}
	}
	if !strings.Contains(text, "operation") {
		t.Errorf("safe context was removed:\n%s", text)
	}
}
