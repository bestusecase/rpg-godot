// Package email defines the transactional-email seam for the auth service.
//
// Registration, verification, and password-reset handlers depend on Provider,
// never on a concrete mail transport. Production wires an SMTP/API sender;
// tests wire Fake and assert exactly which messages were sent.
package email

import (
	"context"
	"errors"
	"sync"
)

// Message is one transactional email.
type Message struct {
	To      string
	Subject string
	Text    string
}

// Provider delivers transactional email.
type Provider interface {
	Send(ctx context.Context, message Message) error
}

// Fake is an in-memory Provider that records every message. It is safe for
// concurrent use by httptest servers and handler tests.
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

// ErrNotConfigured can be returned by a production provider that is missing
// credentials. Tests may inject it through Fake.Fail to exercise error paths.
var ErrNotConfigured = errors.New("email provider is not configured")

// Unconfigured is the Provider used when no mail transport is deployed yet. It
// fails every send, so registration still succeeds but reports delayed email
// and the launcher offers resend. Deployments replace it with the chosen SMTP
// or API sender.
type Unconfigured struct{}

// Send implements Provider.
func (Unconfigured) Send(context.Context, Message) error {
	return ErrNotConfigured
}
