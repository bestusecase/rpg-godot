// Package email is the transactional and operational mail seam.
//
// Auth handlers and the alert manager depend on Provider, never on a concrete
// transport. Production wires SMTP; tests wire Fake and assert the exact
// messages that would leave the host.
package email

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"net"
	"net/smtp"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Message is one email.
type Message struct {
	To      string
	Subject string
	Text    string
}

// Provider delivers email.
type Provider interface {
	Send(ctx context.Context, message Message) error
}

// Fake is an in-memory Provider that records every message. It is safe for
// concurrent use by HTTP handlers, alert managers, and tests.
type Fake struct {
	mu       sync.Mutex
	messages []Message
	err      error
}

// NewFake returns an empty recording provider.
func NewFake() *Fake {
	return &Fake{}
}

// Send implements Provider.
func (f *Fake) Send(ctx context.Context, message Message) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return f.err
	}
	f.messages = append(f.messages, message)
	return nil
}

// Messages returns a copy of the messages recorded so far.
func (f *Fake) Messages() []Message {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]Message(nil), f.messages...)
}

// Fail makes every subsequent Send return err. Passing nil restores delivery.
func (f *Fake) Fail(err error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.err = err
}

// Reset clears recorded messages and the injected failure.
func (f *Fake) Reset() {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.messages = nil
	f.err = nil
}

// ErrNotConfigured is returned when no mail transport is deployed.
var ErrNotConfigured = errors.New("email provider is not configured")

// Unconfigured is the Provider used when no mail transport is deployed. It
// fails every send, so callers can report delayed email or log a skipped alert
// instead of pretending delivery succeeded.
type Unconfigured struct{}

// Send implements Provider.
func (Unconfigured) Send(context.Context, Message) error {
	return ErrNotConfigured
}

// SMTPConfig describes a plain SMTP relay. TLSMode is "starttls", "implicit",
// or "none"; starttls is the default.
type SMTPConfig struct {
	Addr     string
	Username string
	Password string
	From     string
	TLSMode  string
	Timeout  time.Duration
}

// SMTP is a standard-library SMTP provider. It never logs the password.
type SMTP struct {
	config SMTPConfig
}

// NewSMTP validates and returns an SMTP provider.
func NewSMTP(config SMTPConfig) (*SMTP, error) {
	config.Addr = strings.TrimSpace(config.Addr)
	config.From = strings.TrimSpace(config.From)
	config.TLSMode = strings.ToLower(strings.TrimSpace(config.TLSMode))
	if config.TLSMode == "" {
		config.TLSMode = "starttls"
	}
	if config.Addr == "" || config.From == "" {
		return nil, errors.New("SMTP address and From address are required")
	}
	if config.Timeout <= 0 {
		config.Timeout = 10 * time.Second
	}
	switch config.TLSMode {
	case "starttls", "implicit", "none":
	default:
		return nil, fmt.Errorf("unknown SMTP TLS mode %q", config.TLSMode)
	}
	return &SMTP{config: config}, nil
}

// Environment names shared by auth, ops, and deploy alerts.
const (
	EnvSMTPAddr     = "RPG_SMTP_ADDR"
	EnvSMTPUsername = "RPG_SMTP_USERNAME"
	EnvSMTPPassword = "RPG_SMTP_PASSWORD"
	EnvSMTPFrom     = "RPG_SMTP_FROM"
	EnvSMTPTLS      = "RPG_SMTP_TLS"
)

// FromEnv wires SMTP from the shared RPG_SMTP_* variables. An absent address
// returns Unconfigured, which keeps local and test runs quiet.
func FromEnv() (Provider, error) {
	addr := strings.TrimSpace(os.Getenv(EnvSMTPAddr))
	if addr == "" {
		return Unconfigured{}, nil
	}
	timeout := 10 * time.Second
	if raw := strings.TrimSpace(os.Getenv("RPG_SMTP_TIMEOUT")); raw != "" {
		parsed, err := time.ParseDuration(raw)
		if err != nil {
			return nil, fmt.Errorf("parse RPG_SMTP_TIMEOUT: %w", err)
		}
		timeout = parsed
	}
	return NewSMTP(SMTPConfig{
		Addr:     addr,
		Username: os.Getenv(EnvSMTPUsername),
		Password: os.Getenv(EnvSMTPPassword),
		From:     os.Getenv(EnvSMTPFrom),
		TLSMode:  os.Getenv(EnvSMTPTLS),
		Timeout:  timeout,
	})
}

// Send implements Provider.
func (s *SMTP) Send(ctx context.Context, message Message) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if strings.TrimSpace(message.To) == "" || strings.TrimSpace(message.Subject) == "" {
		return errors.New("email recipient and subject are required")
	}
	host, _, err := net.SplitHostPort(s.config.Addr)
	if err != nil {
		return fmt.Errorf("parse SMTP address: %w", err)
	}

	client, err := s.dial(ctx, host)
	if err != nil {
		return err
	}
	defer client.Close()

	if s.config.TLSMode == "starttls" {
		if ok, _ := client.Extension("STARTTLS"); !ok {
			return errors.New("SMTP server does not advertise STARTTLS")
		}
		if err := client.StartTLS(&tls.Config{ServerName: host, MinVersion: tls.VersionTLS12}); err != nil {
			return fmt.Errorf("SMTP STARTTLS: %w", err)
		}
	}
	if s.config.Username != "" {
		auth := smtp.PlainAuth("", s.config.Username, s.config.Password, host)
		if err := client.Auth(auth); err != nil {
			return fmt.Errorf("SMTP auth: %w", err)
		}
	}
	if err := client.Mail(s.config.From); err != nil {
		return fmt.Errorf("SMTP MAIL FROM: %w", err)
	}
	if err := client.Rcpt(message.To); err != nil {
		return fmt.Errorf("SMTP RCPT TO: %w", err)
	}
	writer, err := client.Data()
	if err != nil {
		return fmt.Errorf("SMTP DATA: %w", err)
	}
	if _, err := writer.Write(s.document(message)); err != nil {
		_ = writer.Close()
		return fmt.Errorf("SMTP write: %w", err)
	}
	if err := writer.Close(); err != nil {
		return fmt.Errorf("SMTP finish: %w", err)
	}
	return client.Quit()
}

func (s *SMTP) dial(ctx context.Context, host string) (*smtp.Client, error) {
	dialer := net.Dialer{Timeout: s.config.Timeout}
	if s.config.TLSMode == "implicit" {
		connection, err := tls.DialWithDialer(&dialer, "tcp", s.config.Addr, &tls.Config{
			ServerName: host,
			MinVersion: tls.VersionTLS12,
		})
		if err != nil {
			return nil, fmt.Errorf("SMTP TLS dial: %w", err)
		}
		return smtp.NewClient(connection, host)
	}
	connection, err := dialer.DialContext(ctx, "tcp", s.config.Addr)
	if err != nil {
		return nil, fmt.Errorf("SMTP dial: %w", err)
	}
	client, err := smtp.NewClient(connection, host)
	if err != nil {
		_ = connection.Close()
		return nil, fmt.Errorf("SMTP handshake: %w", err)
	}
	return client, nil
}

func (s *SMTP) document(message Message) []byte {
	headers := []string{
		"From: " + sanitizeHeader(s.config.From),
		"To: " + sanitizeHeader(message.To),
		"Subject: " + sanitizeHeader(message.Subject),
		"MIME-Version: 1.0",
		"Content-Type: text/plain; charset=utf-8",
		"Content-Transfer-Encoding: 8bit",
	}
	return []byte(strings.Join(headers, "\r\n") + "\r\n\r\n" + message.Text + "\r\n")
}

func sanitizeHeader(value string) string {
	return strings.NewReplacer("\r", "", "\n", "").Replace(value)
}

// PortFromEnv is a small helper for configuration tests and documentation.
func PortFromEnv(value string, fallback int) int {
	port, err := strconv.Atoi(strings.TrimSpace(value))
	if err != nil || port <= 0 || port > 65535 {
		return fallback
	}
	return port
}
