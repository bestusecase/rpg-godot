// Package email re-exports the shared mail seam used by auth handlers and the
// operational alert manager.
//
// Registration, verification, and password-reset handlers depend on Provider,
// never on a concrete mail transport. Production wires SMTP; tests wire Fake
// and assert exactly which messages were sent.
package email

import shared "github.com/bestusecase/rpg-godot/services/observability/email"

// Message is one email.
type Message = shared.Message

// Provider delivers email.
type Provider = shared.Provider

// Fake is an in-memory recording Provider.
type Fake = shared.Fake

// NewFake returns an empty recording provider.
func NewFake() *Fake { return shared.NewFake() }

// ErrNotConfigured is returned when no mail transport is deployed.
var ErrNotConfigured = shared.ErrNotConfigured

// Unconfigured fails every send until a transport is configured.
type Unconfigured = shared.Unconfigured

// SMTPConfig configures the standard-library SMTP transport.
type SMTPConfig = shared.SMTPConfig

// NewSMTP returns an SMTP provider.
func NewSMTP(config SMTPConfig) (*shared.SMTP, error) { return shared.NewSMTP(config) }

// FromEnv wires the shared RPG_SMTP_* variables.
func FromEnv() (Provider, error) { return shared.FromEnv() }

// Environment variable names used by FromEnv.
const (
	EnvSMTPAddr     = shared.EnvSMTPAddr
	EnvSMTPUsername = shared.EnvSMTPUsername
	EnvSMTPPassword = shared.EnvSMTPPassword
	EnvSMTPFrom     = shared.EnvSMTPFrom
	EnvSMTPTLS      = shared.EnvSMTPTLS
)
