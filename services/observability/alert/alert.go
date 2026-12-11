// Package alert turns a failure event into a redacted journald record and an
// email notification.
//
// It is deliberately small: no queue, no metrics platform, no dashboard. The
// manager persists one state document so a crash loop cannot send one email per
// restart, and a later healthy probe can send exactly one recovery message.
package alert

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/bestusecase/rpg-godot/services/observability/email"
	"github.com/bestusecase/rpg-godot/services/observability/logging"
)

const (
	// CurrentSchemaVersion is the persisted-state shape.
	CurrentSchemaVersion = 1
	// DefaultDedupeWindow suppresses a repeated unresolved event for this long.
	DefaultDedupeWindow = 15 * time.Minute

	redacted = "[REDACTED]"
)

// Event is the stable alert document. A fingerprint identifies one logical
// failure; repeats within the dedupe window update its count without sending
// another email.
type Event struct {
	Event       string            `json:"event"`
	Service     string            `json:"service,omitempty"`
	Severity    string            `json:"severity,omitempty"`
	Message     string            `json:"message"`
	At          time.Time         `json:"at"`
	Fingerprint string            `json:"fingerprint,omitempty"`
	Data        map[string]string `json:"data,omitempty"`
}

// Options configures a Manager.
type Options struct {
	// Service is the default service name for events that omit one.
	Service string
	// Recipient is the operator mailbox. An empty recipient keeps the alert in
	// journald without sending email.
	Recipient string
	// From is the envelope/header sender. It defaults to Recipient.
	From string
	// Provider is normally email.SMTP; tests pass email.Fake.
	Provider email.Provider
	// Logger receives raise/suppress/recover/email-failure records.
	Logger *slog.Logger
	// StatePath persists dedupe and recovery state across processes. An empty
	// path keeps state in memory (tests and local one-shot commands).
	StatePath string
	// DedupeWindow defaults to DefaultDedupeWindow.
	DedupeWindow time.Duration
	// Now is injectable for tests.
	Now func() time.Time
}

// Manager sends and deduplicates alerts.
type Manager struct {
	service      string
	recipient    string
	from         string
	provider     email.Provider
	logger       *slog.Logger
	statePath    string
	dedupeWindow time.Duration
	now          func() time.Time

	mu     sync.Mutex
	memory stateDocument
}

type alertRecord struct {
	Event          string    `json:"event"`
	Service        string    `json:"service,omitempty"`
	Severity       string    `json:"severity,omitempty"`
	Message        string    `json:"message"`
	Fingerprint    string    `json:"fingerprint"`
	FirstAt        time.Time `json:"first_at"`
	LastAt         time.Time `json:"last_at"`
	LastNotifiedAt time.Time `json:"last_notified_at"`
	Count          int       `json:"count"`
	Recovered      bool      `json:"recovered"`
}

type stateDocument struct {
	SchemaVersion int                    `json:"schema_version"`
	Alerts        map[string]alertRecord `json:"alerts"`
}

// New validates options and loads persisted state. A missing state file is a
// fresh manager, not an error.
func New(options Options) (*Manager, error) {
	if options.DedupeWindow <= 0 {
		options.DedupeWindow = DefaultDedupeWindow
	}
	if options.Now == nil {
		options.Now = time.Now
	}
	if options.Logger == nil {
		options.Logger = slog.New(slog.DiscardHandler)
	}
	if options.Provider == nil {
		options.Provider = email.Unconfigured{}
	}
	if strings.TrimSpace(options.From) == "" {
		options.From = options.Recipient
	}
	manager := &Manager{
		service:      strings.TrimSpace(options.Service),
		recipient:    strings.TrimSpace(options.Recipient),
		from:         strings.TrimSpace(options.From),
		provider:     options.Provider,
		logger:       options.Logger.With("component", "alerts"),
		statePath:    strings.TrimSpace(options.StatePath),
		dedupeWindow: options.DedupeWindow,
		now:          options.Now,
		memory:       stateDocument{SchemaVersion: CurrentSchemaVersion, Alerts: map[string]alertRecord{}},
	}
	if _, err := manager.loadState(); err != nil {
		return nil, err
	}
	return manager, nil
}

// Fingerprint is the stable identity of one logical failure.
func Fingerprint(service, event string) string {
	service = strings.TrimSpace(service)
	event = strings.TrimSpace(event)
	if service == "" {
		return event
	}
	if event == "" {
		return service
	}
	return service + "/" + event
}

// Raise logs an event and sends an email unless the same unresolved
// fingerprint was notified inside the dedupe window. The boolean reports
// whether an email was attempted.
func (m *Manager) Raise(ctx context.Context, event Event) (bool, error) {
	if m == nil {
		return false, nil
	}
	event = m.normalize(event)
	suppressed := false
	var record alertRecord
	err := m.withState(func(state *stateDocument) error {
		now := m.now().UTC()
		existing, ok := state.Alerts[event.Fingerprint]
		if ok && !existing.Recovered &&
			now.Sub(existing.LastNotifiedAt) < m.dedupeWindow {
			existing.LastAt = now
			existing.Count++
			existing.Message = event.Message
			state.Alerts[event.Fingerprint] = existing
			record = existing
			suppressed = true
			return nil
		}

		count := 1
		firstAt := now
		if ok {
			count = existing.Count + 1
			firstAt = existing.FirstAt
		}
		record = alertRecord{
			Event:          event.Event,
			Service:        event.Service,
			Severity:       event.Severity,
			Message:        event.Message,
			Fingerprint:    event.Fingerprint,
			FirstAt:        firstAt,
			LastAt:         now,
			LastNotifiedAt: now,
			Count:          count,
		}
		state.Alerts[event.Fingerprint] = record
		return nil
	})
	if err != nil {
		return false, err
	}

	fields := []any{
		"alert", event.Event,
		"alert_service", event.Service,
		"severity", event.Severity,
		"fingerprint", event.Fingerprint,
		"count", record.Count,
	}
	if suppressed {
		m.logger.Info("alert_suppressed", fields...)
		return false, nil
	}
	m.logger.Error("alert_raised", append(fields, "message", event.Message)...)
	if err := m.send(ctx, event, "alert", record.Count); err != nil {
		m.logger.Error("alert_email_failed",
			"fingerprint", event.Fingerprint,
			"error", err,
		)
		return false, err
	}
	return true, nil
}

// Recover clears one active fingerprint and sends one recovery email. It is a
// no-op when the fingerprint is unknown or already recovered, so a healthy
// healthcheck every minute cannot spam recovery mail.
func (m *Manager) Recover(ctx context.Context, fingerprint, message string) (bool, error) {
	if m == nil {
		return false, nil
	}
	fingerprint = strings.TrimSpace(fingerprint)
	message = logging.Redact(strings.TrimSpace(message))
	if fingerprint == "" {
		return false, nil
	}
	var record alertRecord
	err := m.withState(func(state *stateDocument) error {
		existing, ok := state.Alerts[fingerprint]
		if !ok || existing.Recovered {
			return nil
		}
		existing.Recovered = true
		existing.LastAt = m.now().UTC()
		if message == "" {
			message = "service recovered"
		}
		existing.Message = message
		state.Alerts[fingerprint] = existing
		record = existing
		return nil
	})
	if err != nil {
		return false, err
	}
	if record.Fingerprint == "" {
		return false, nil
	}

	m.logger.Info("alert_recovered",
		"alert", record.Event,
		"alert_service", record.Service,
		"fingerprint", fingerprint,
		"message", message,
	)
	recovery := Event{
		Event:       record.Event + "_recovered",
		Service:     record.Service,
		Severity:    "info",
		Message:     message,
		At:          m.now().UTC(),
		Fingerprint: fingerprint,
	}
	if err := m.send(ctx, recovery, "recovered", record.Count); err != nil {
		m.logger.Error("alert_email_failed",
			"fingerprint", fingerprint,
			"error", err,
		)
		return false, err
	}
	return true, nil
}

// Active returns a copy of the unresolved fingerprints. It is useful for
// diagnostics and tests; it never exposes message bodies.
func (m *Manager) Active() ([]string, error) {
	if m == nil {
		return nil, nil
	}
	state, err := m.loadState()
	if err != nil {
		return nil, err
	}
	active := make([]string, 0, len(state.Alerts))
	for fingerprint, record := range state.Alerts {
		if !record.Recovered {
			active = append(active, fingerprint)
		}
	}
	sort.Strings(active)
	return active, nil
}

func (m *Manager) normalize(event Event) Event {
	event.Event = strings.TrimSpace(event.Event)
	if event.Event == "" {
		event.Event = "alert"
	}
	event.Service = strings.TrimSpace(event.Service)
	if event.Service == "" {
		event.Service = m.service
	}
	event.Severity = strings.TrimSpace(event.Severity)
	if event.Severity == "" {
		event.Severity = "error"
	}
	if event.At.IsZero() {
		event.At = m.now().UTC()
	} else {
		event.At = event.At.UTC()
	}
	if strings.TrimSpace(event.Fingerprint) == "" {
		event.Fingerprint = Fingerprint(event.Service, event.Event)
	}
	event.Message = logging.Redact(strings.TrimSpace(event.Message))
	if len(event.Data) > 0 {
		data := make(map[string]string, len(event.Data))
		for key, value := range event.Data {
			if logging.IsSecretKey(key) {
				data[key] = redacted
				continue
			}
			data[key] = logging.Redact(value)
		}
		event.Data = data
	}
	return event
}

func (m *Manager) send(ctx context.Context, event Event, kind string, count int) error {
	if m.recipient == "" {
		m.logger.Info("alert_email_skipped",
			"reason", "recipient_not_configured",
			"fingerprint", event.Fingerprint,
		)
		return nil
	}
	subject := fmt.Sprintf("[rpg-godot][%s] %s: %s", kind, event.Service, event.Event)
	message := email.Message{
		To:      m.recipient,
		Subject: logging.Redact(subject),
		Text:    m.body(event, kind, count),
	}
	if err := m.provider.Send(ctx, message); err != nil {
		if errors.Is(err, email.ErrNotConfigured) {
			m.logger.Info("alert_email_skipped",
				"reason", "provider_not_configured",
				"fingerprint", event.Fingerprint,
			)
			return nil
		}
		return err
	}
	m.logger.Info("alert_email_sent",
		"fingerprint", event.Fingerprint,
		"kind", kind,
	)
	return nil
}

func (m *Manager) body(event Event, kind string, count int) string {
	var builder strings.Builder
	fmt.Fprintf(&builder, "RPG Godot %s\n\n", kind)
	fmt.Fprintf(&builder, "service: %s\n", event.Service)
	fmt.Fprintf(&builder, "event: %s\n", event.Event)
	fmt.Fprintf(&builder, "severity: %s\n", event.Severity)
	fmt.Fprintf(&builder, "time: %s\n", event.At.Format(time.RFC3339))
	fmt.Fprintf(&builder, "fingerprint: %s\n", event.Fingerprint)
	fmt.Fprintf(&builder, "occurrences: %d\n", count)
	fmt.Fprintf(&builder, "message: %s\n", logging.Redact(event.Message))
	if len(event.Data) > 0 {
		keys := make([]string, 0, len(event.Data))
		for key := range event.Data {
			keys = append(keys, key)
		}
		sort.Strings(keys)
		builder.WriteString("data:\n")
		for _, key := range keys {
			value := event.Data[key]
			if logging.IsSecretKey(key) {
				value = redacted
			} else {
				value = logging.Redact(value)
			}
			fmt.Fprintf(&builder, "  %s: %s\n", key, value)
		}
	}
	builder.WriteString("\nThis message contains no passwords, session/game/reconnect tokens, join codes, cookies, or Authorization headers.\n")
	return builder.String()
}

func (m *Manager) loadState() (stateDocument, error) {
	state := stateDocument{SchemaVersion: CurrentSchemaVersion, Alerts: map[string]alertRecord{}}
	if m.statePath == "" {
		m.mu.Lock()
		defer m.mu.Unlock()
		return m.memory, nil
	}
	raw, err := os.ReadFile(m.statePath)
	if errors.Is(err, os.ErrNotExist) {
		return state, nil
	}
	if err != nil {
		return state, fmt.Errorf("read alert state: %w", err)
	}
	if len(raw) == 0 {
		return state, nil
	}
	if err := json.Unmarshal(raw, &state); err != nil {
		return state, fmt.Errorf("parse alert state: %w", err)
	}
	if state.Alerts == nil {
		state.Alerts = map[string]alertRecord{}
	}
	if state.SchemaVersion == 0 {
		state.SchemaVersion = CurrentSchemaVersion
	}
	return state, nil
}

func (m *Manager) saveState(state stateDocument) error {
	if m.statePath == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(m.statePath), 0o750); err != nil {
		return fmt.Errorf("create alert state directory: %w", err)
	}
	raw, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return fmt.Errorf("encode alert state: %w", err)
	}
	temp, err := os.CreateTemp(filepath.Dir(m.statePath), ".alerts-*.tmp")
	if err != nil {
		return fmt.Errorf("create alert state temp file: %w", err)
	}
	tempName := temp.Name()
	defer os.Remove(tempName)
	if err := temp.Chmod(0o640); err != nil {
		_ = temp.Close()
		return err
	}
	inheritStateOwner(temp, m.statePath)
	if _, err := temp.Write(append(raw, '\n')); err != nil {
		_ = temp.Close()
		return fmt.Errorf("write alert state: %w", err)
	}
	if err := temp.Close(); err != nil {
		return fmt.Errorf("close alert state: %w", err)
	}
	if err := os.Rename(tempName, m.statePath); err != nil {
		return fmt.Errorf("replace alert state: %w", err)
	}
	return nil
}

func (m *Manager) withState(update func(*stateDocument) error) error {
	if m.statePath == "" {
		m.mu.Lock()
		defer m.mu.Unlock()
		if m.memory.Alerts == nil {
			m.memory = stateDocument{SchemaVersion: CurrentSchemaVersion, Alerts: map[string]alertRecord{}}
		}
		return update(&m.memory)
	}
	release, err := acquireLock(m.statePath + ".lock")
	if err != nil {
		return err
	}
	defer release()
	state, err := m.loadState()
	if err != nil {
		return err
	}
	if err := update(&state); err != nil {
		return err
	}
	return m.saveState(state)
}

// acquireLock is a portable cross-process lock for the small alert state file.
// A process that dies while holding it leaves a stale lock; the next caller
// removes it after ten seconds.
func acquireLock(path string) (func(), error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o750); err != nil {
		return nil, fmt.Errorf("create alert lock directory: %w", err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for {
		file, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o640)
		if err == nil {
			_, _ = io.WriteString(file, fmt.Sprintf("%d\n", os.Getpid()))
			_ = file.Close()
			return func() { _ = os.Remove(path) }, nil
		}
		if !errors.Is(err, os.ErrExist) {
			return nil, fmt.Errorf("create alert lock: %w", err)
		}
		if info, statErr := os.Stat(path); statErr == nil && time.Since(info.ModTime()) > 10*time.Second {
			_ = os.Remove(path)
			continue
		}
		if time.Now().After(deadline) {
			return nil, errors.New("alert state is locked by another process")
		}
		time.Sleep(10 * time.Millisecond)
	}
}
