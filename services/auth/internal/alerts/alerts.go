// Package alerts adapts the shared alert manager to the auth service.
//
// API handlers report an unexpected failure through the small Reporter
// interface; panic recovery and operator-configured recipients live here so
// handlers never import transport or alerting details.
package alerts

import (
	"context"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"runtime/debug"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/email"
	shared "github.com/bestusecase/rpg-godot/services/observability/alert"
	"github.com/bestusecase/rpg-godot/services/observability/logging"
)

const (
	// Service is the stable alert service name.
	Service = "rpg-godot-auth"
	// AuthErrorFingerprint is one dedupe lane for unexpected auth API errors.
	AuthErrorFingerprint = Service + "/auth_error"
	// PanicFingerprint is one dedupe lane for recovered HTTP panics.
	PanicFingerprint = Service + "/panic"
)

// Environment names. The operator mailbox and state path are deliberately
// separate from transactional-email settings so alerting can be enabled
// without changing player mail.
const (
	EnvAlertEmail     = "AUTH_ALERT_EMAIL"
	EnvAlertStateFile = "AUTH_ALERT_STATE_FILE"
	EnvAlertWindow    = "AUTH_ALERT_DEDUPE_WINDOW"
)

// Manager owns the shared alert manager for this service.
type Manager struct {
	inner *shared.Manager
}

// NewFromEnv builds the auth alert manager. A missing recipient leaves alerts
// in journald without email, which is the correct local and test default.
func NewFromEnv(provider email.Provider, logger *slog.Logger) (*Manager, error) {
	recipient := firstNonEmpty(os.Getenv(EnvAlertEmail), os.Getenv("RPG_ALERT_EMAIL"))
	statePath := firstNonEmpty(os.Getenv(EnvAlertStateFile), os.Getenv("RPG_ALERT_STATE_FILE"))
	if statePath == "" && recipient != "" {
		statePath = "/var/lib/rpg-godot/alerts.json"
	}
	window := shared.DefaultDedupeWindow
	if raw := strings.TrimSpace(os.Getenv(EnvAlertWindow)); raw != "" {
		parsed, err := time.ParseDuration(raw)
		if err != nil {
			return nil, fmt.Errorf("parse %s: %w", EnvAlertWindow, err)
		}
		window = parsed
	}
	inner, err := shared.New(shared.Options{
		Service:      Service,
		Recipient:    recipient,
		From:         firstNonEmpty(os.Getenv("RPG_SMTP_FROM"), recipient),
		Provider:     provider,
		Logger:       logger,
		StatePath:    statePath,
		DedupeWindow: window,
	})
	if err != nil {
		return nil, err
	}
	return &Manager{inner: inner}, nil
}

// New wraps an existing manager. Tests use it with a fake email provider.
func New(inner *shared.Manager) *Manager {
	return &Manager{inner: inner}
}

// Report implements the API handler's Reporter seam.
func (m *Manager) Report(ctx context.Context, operation string, err error) {
	if m == nil || m.inner == nil || err == nil {
		return
	}
	_, _ = m.inner.Raise(ctx, shared.Event{
		Event:       "auth_error",
		Service:     Service,
		Severity:    "error",
		Message:     err.Error(),
		Fingerprint: AuthErrorFingerprint,
		Data:        map[string]string{"operation": operation},
	})
}

// Recover clears active auth alerts after a stable healthy probe. The ops
// healthcheck shares the same state file when RPG_ALERT_STATE_FILE is set.
func (m *Manager) Recover(ctx context.Context, fingerprint, message string) {
	if m == nil || m.inner == nil {
		return
	}
	_, _ = m.inner.Recover(ctx, fingerprint, message)
}

// RecoverPanics returns a middleware that logs and alerts a recovered panic,
// then answers with a generic 500. A panic is an auth-service error and must
// never expose request input to the client.
func (m *Manager) RecoverPanics(next http.Handler, logger *slog.Logger) http.Handler {
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}
	return http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		defer func() {
			if recovered := recover(); recovered != nil {
				message := logging.Redact(fmt.Sprint(recovered))
				logger.Error("auth_panic",
					"panic", message,
					"method", request.Method,
					"path", request.URL.Path,
					"stack", logging.Redact(string(debug.Stack())),
				)
				if m != nil && m.inner != nil {
					_, _ = m.inner.Raise(request.Context(), shared.Event{
						Event:       "panic",
						Service:     Service,
						Severity:    "error",
						Message:     "recovered HTTP panic: " + message,
						Fingerprint: PanicFingerprint,
						Data: map[string]string{
							"method": request.Method,
							"path":   request.URL.Path,
						},
					})
				}
				if !headersWritten(writer) {
					writer.Header().Set("Content-Type", "application/json")
					writer.WriteHeader(http.StatusInternalServerError)
					_, _ = writer.Write([]byte(`{"status":"error","error":"request could not be completed"}` + "\n"))
				}
			}
		}()
		next.ServeHTTP(writer, request)
	})
}

// headersWritten is best-effort: a panic after a partial response must not try
// to rewrite the status line.
func headersWritten(writer http.ResponseWriter) bool {
	type written interface{ Written() bool }
	if value, ok := writer.(written); ok {
		return value.Written()
	}
	return false
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if trimmed := strings.TrimSpace(value); trimmed != "" {
			return trimmed
		}
	}
	return ""
}
