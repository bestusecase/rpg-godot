package email_test

import (
	"context"
	"errors"
	"testing"

	"github.com/bestusecase/rpg-godot/services/observability/email"
)

func TestFakeRecordsMessagesAndCanFail(t *testing.T) {
	fake := email.NewFake()
	message := email.Message{To: "ops@example.test", Subject: "alert", Text: "body"}
	if err := fake.Send(context.Background(), message); err != nil {
		t.Fatalf("Send() error = %v", err)
	}
	if got := fake.Messages(); len(got) != 1 || got[0] != message {
		t.Fatalf("messages = %+v", got)
	}

	wantErr := errors.New("relay down")
	fake.Fail(wantErr)
	if err := fake.Send(context.Background(), message); !errors.Is(err, wantErr) {
		t.Fatalf("Send() error = %v, want %v", err, wantErr)
	}
	if len(fake.Messages()) != 1 {
		t.Fatal("failed send was recorded")
	}

	fake.Reset()
	if len(fake.Messages()) != 0 {
		t.Fatal("Reset did not clear messages")
	}
}

func TestUnconfiguredProviderIsExplicit(t *testing.T) {
	if err := (email.Unconfigured{}).Send(context.Background(), email.Message{}); !errors.Is(err, email.ErrNotConfigured) {
		t.Fatalf("Send() error = %v, want ErrNotConfigured", err)
	}
}

func TestFromEnvWithoutAddressIsUnconfigured(t *testing.T) {
	t.Setenv(email.EnvSMTPAddr, "")
	provider, err := email.FromEnv()
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := provider.(email.Unconfigured); !ok {
		t.Fatalf("provider = %T, want Unconfigured", provider)
	}
}

func TestNewSMTPRejectsIncompleteConfiguration(t *testing.T) {
	if _, err := email.NewSMTP(email.SMTPConfig{}); err == nil {
		t.Fatal("empty SMTP config was accepted")
	}
	if _, err := email.NewSMTP(email.SMTPConfig{
		Addr: "smtp.example.test:587", From: "ops@example.test", TLSMode: "bogus",
	}); err == nil {
		t.Fatal("unknown TLS mode was accepted")
	}
}
