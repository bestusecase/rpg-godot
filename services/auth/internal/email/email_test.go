package email_test

import (
	"context"
	"errors"
	"testing"

	"github.com/bestusecase/rpg-godot/services/auth/internal/email"
)

func TestFakeProviderRecordsMessages(t *testing.T) {
	var provider email.Provider = email.NewFake()
	fake := provider.(*email.Fake)

	message := email.Message{
		To:      "player@example.com",
		Subject: "Verify your account",
		Text:    "Use this link.",
	}
	if err := provider.Send(context.Background(), message); err != nil {
		t.Fatalf("Send() error = %v", err)
	}

	messages := fake.Messages()
	if len(messages) != 1 {
		t.Fatalf("message count = %d, want 1", len(messages))
	}
	if messages[0] != message {
		t.Fatalf("message = %+v, want %+v", messages[0], message)
	}

	// Messages returns a copy so handler tests cannot mutate the recording.
	messages[0].Subject = "changed"
	if got := fake.Messages()[0].Subject; got != "Verify your account" {
		t.Fatalf("recorded subject changed through returned slice: %q", got)
	}

	fake.Reset()
	if got := len(fake.Messages()); got != 0 {
		t.Fatalf("message count after Reset = %d, want 0", got)
	}
}

func TestUnconfiguredProviderReportsNotConfigured(t *testing.T) {
	var provider email.Provider = email.Unconfigured{}
	if err := provider.Send(context.Background(), email.Message{To: "player@example.com"}); !errors.Is(err, email.ErrNotConfigured) {
		t.Fatalf("Send() error = %v, want ErrNotConfigured", err)
	}
}

func TestFakeProviderCanInjectFailure(t *testing.T) {
	fake := email.NewFake()
	wantErr := errors.New("smtp down")
	fake.Fail(wantErr)

	err := fake.Send(context.Background(), email.Message{To: "player@example.com"})
	if !errors.Is(err, wantErr) {
		t.Fatalf("Send() error = %v, want %v", err, wantErr)
	}
	if len(fake.Messages()) != 0 {
		t.Fatal("failed send was recorded")
	}

	fake.Fail(nil)
	if err := fake.Send(context.Background(), email.Message{To: "player@example.com"}); err != nil {
		t.Fatalf("Send() after Fail(nil) error = %v", err)
	}
}
