// Package alert is the minimal, redaction-conscious notification hook used by
// backup and restore-drill failures. It always writes a structured line to the
// supplied log writer and can additionally POST the same document to a webhook
// URL and/or run an operator-configured command.
//
// The hook intentionally carries only the fields the caller supplies. Callers
// must never put a key, credential, SQLite path, or row content in Event.Data.
// Monitoring (#117) can replace or wrap this notifier without changing backup
// behaviour.
package alert

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"time"

	shared "github.com/bestusecase/rpg-godot/services/observability/alert"
	"github.com/bestusecase/rpg-godot/services/observability/logging"
)

// Event is the shared stable notification document. It is re-exported here so
// callers of the #116 backup hook keep one contract.
type Event = shared.Event

// EmailAlerter is the shared email manager's raise/recover surface. Keeping it
// as an interface lets backup and deploy tests use the fake provider without
// SMTP.
type EmailAlerter interface {
	Raise(ctx context.Context, event Event) (bool, error)
	Recover(ctx context.Context, fingerprint, message string) (bool, error)
}

// Notifier delivers an Event to its configured sinks.
type Notifier struct {
	Writer     io.Writer
	WebhookURL string
	Command    []string
	Client     *http.Client
	Now        func() time.Time
	Email      EmailAlerter
}

// New returns a notifier. A nil writer falls back to stderr, which is journald
// for the systemd units.
func New(writer io.Writer, webhookURL string, command []string, client *http.Client) *Notifier {
	if writer == nil {
		writer = os.Stderr
	}
	if client == nil {
		client = &http.Client{Timeout: 10 * time.Second}
	}
	return &Notifier{
		Writer:     writer,
		WebhookURL: strings.TrimSpace(webhookURL),
		Command:    append([]string(nil), command...),
		Client:     client,
		Now:        time.Now,
	}
}

// NewWithEmail is New plus the shared email/dedupe/recovery manager.
func NewWithEmail(
	writer io.Writer,
	webhookURL string,
	command []string,
	client *http.Client,
	email EmailAlerter,
) *Notifier {
	notifier := New(writer, webhookURL, command, client)
	notifier.Email = email
	return notifier
}

// Notify logs the event, then delivers it to every configured sink. A failing
// sink does not prevent later sinks from running; all failures are reported.
func (n *Notifier) Notify(ctx context.Context, event Event) error {
	if n == nil {
		return nil
	}
	if event.At.IsZero() {
		now := time.Now
		if n.Now != nil {
			now = n.Now
		}
		event.At = now().UTC()
	}
	if event.Severity == "" {
		event.Severity = "error"
	}
	event.Message = logging.Redact(event.Message)
	event.Service = logging.Redact(event.Service)
	if len(event.Data) > 0 {
		data := make(map[string]string, len(event.Data))
		for key, value := range event.Data {
			if logging.IsSecretKey(key) {
				data[key] = "[REDACTED]"
				continue
			}
			data[key] = logging.Redact(value)
		}
		event.Data = data
	}
	document, err := json.Marshal(event)
	if err != nil {
		return fmt.Errorf("encode alert: %w", err)
	}

	var problems []string
	if n.Writer != nil {
		if _, err := n.Writer.Write(append(document, '\n')); err != nil {
			problems = append(problems, "write alert log: "+err.Error())
		}
	}
	if n.WebhookURL != "" {
		if err := postWebhook(ctx, n.Client, n.WebhookURL, document); err != nil {
			problems = append(problems, "post alert webhook: "+err.Error())
		}
	}
	if len(n.Command) > 0 {
		if err := runCommand(ctx, n.Command, document); err != nil {
			problems = append(problems, "run alert command: "+err.Error())
		}
	}
	if n.Email != nil {
		if _, err := n.Email.Raise(ctx, event); err != nil {
			problems = append(problems, "send alert email: "+err.Error())
		}
	}
	if len(problems) > 0 {
		return errors.New(strings.Join(problems, "; "))
	}
	return nil
}

func postWebhook(ctx context.Context, client *http.Client, url string, document []byte) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(document))
	if err != nil {
		return err
	}
	request.Header.Set("Content-Type", "application/json")
	response, err := client.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 4096))
	if response.StatusCode < 200 || response.StatusCode > 299 {
		return fmt.Errorf("webhook returned %s", response.Status)
	}
	return nil
}

func runCommand(ctx context.Context, argv []string, document []byte) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	command := exec.CommandContext(ctx, argv[0], argv[1:]...)
	command.Stdin = bytes.NewReader(append(document, '\n'))
	command.Stdout = io.Discard
	command.Stderr = io.Discard
	if err := command.Run(); err != nil {
		return fmt.Errorf("%s: %w", argv[0], err)
	}
	return nil
}
