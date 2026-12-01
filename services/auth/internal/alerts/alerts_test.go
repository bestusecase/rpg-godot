package alerts_test

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/alerts"
	"github.com/bestusecase/rpg-godot/services/auth/internal/email"
	shared "github.com/bestusecase/rpg-godot/services/observability/alert"
)

func newManager(t *testing.T, fake *email.Fake) *alerts.Manager {
	t.Helper()
	inner, err := shared.New(shared.Options{
		Service:      "rpg-godot-auth",
		Recipient:    "ops@example.test",
		Provider:     fake,
		DedupeWindow: 10 * time.Minute,
		Now:          func() time.Time { return time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC) },
	})
	if err != nil {
		t.Fatal(err)
	}
	return alerts.New(inner)
}

func TestReportSendsAuthErrorEmailAndDedupes(t *testing.T) {
	fake := email.NewFake()
	manager := newManager(t, fake)

	manager.Report(context.Background(), "login", errors.New("database is locked password=leaked"))
	manager.Report(context.Background(), "login", errors.New("database is locked again"))

	if got := len(fake.Messages()); got != 1 {
		t.Fatalf("message count = %d, want 1", got)
	}
	text := fake.Messages()[0].Text
	if !strings.Contains(text, "database is locked") {
		t.Fatalf("body = %q", text)
	}
	if strings.Contains(text, "leaked") {
		t.Fatalf("body leaked a password: %q", text)
	}
}

func TestRecoverPanicsAlertsAndReturnsGeneric500(t *testing.T) {
	fake := email.NewFake()
	manager := newManager(t, fake)
	handler := manager.RecoverPanics(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		panic("boom password=secret")
	}), nil)

	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodGet, "/api/v1/session", nil))

	if recorder.Code != http.StatusInternalServerError {
		t.Fatalf("status = %d", recorder.Code)
	}
	if body := recorder.Body.String(); strings.Contains(body, "boom") || strings.Contains(body, "secret") {
		t.Fatalf("panic leaked to the client: %q", body)
	}
	if got := len(fake.Messages()); got != 1 {
		t.Fatalf("message count = %d", got)
	}
	if strings.Contains(fake.Messages()[0].Text, "secret") {
		t.Fatalf("email leaked a password: %q", fake.Messages()[0].Text)
	}
	if !strings.Contains(fake.Messages()[0].Text, "panic") {
		t.Fatalf("email = %q", fake.Messages()[0].Text)
	}
}

func TestRecoverSendsOneRecoveryEmail(t *testing.T) {
	fake := email.NewFake()
	manager := newManager(t, fake)
	manager.Report(context.Background(), "health", errors.New("db down"))

	manager.Recover(context.Background(), alerts.AuthErrorFingerprint, "healthy")
	manager.Recover(context.Background(), alerts.AuthErrorFingerprint, "healthy")

	if got := len(fake.Messages()); got != 2 {
		t.Fatalf("message count = %d, want 2", got)
	}
	if !strings.Contains(fake.Messages()[1].Subject, "recovered") {
		t.Fatalf("recovery subject = %q", fake.Messages()[1].Subject)
	}
}
