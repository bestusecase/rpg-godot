// Package account implements registration, email verification, resend,
// password reset, login, logout, session validation, and short-lived game
// handoff tokens for the auth/portal service.
//
// The package owns account policy; HTTP handlers only parse transport input and
// map errors. Every operation that can be abused is rate-limited through the
// injected clock, and observable responses never disclose whether an email is
// registered or whether a login failed because of the address, password, or
// verification state.
package account

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"net/mail"
	"net/url"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
	"github.com/bestusecase/rpg-godot/services/auth/internal/email"
	"github.com/bestusecase/rpg-godot/services/auth/internal/password"
	"github.com/bestusecase/rpg-godot/services/auth/internal/ratelimit"
)

const (
	// VerificationTokenTTL is the lifetime of a verification token.
	VerificationTokenTTL = 24 * time.Hour
	// ResetTokenTTL is the lifetime of a password-reset token.
	ResetTokenTTL = time.Hour
	// SessionTTL is the absolute lifetime of an authenticated session.
	SessionTTL = 24 * time.Hour
	// GameTokenTTL is the lifetime of a one-shot game handoff token. It is
	// deliberately short: the launcher exchanges it immediately.
	GameTokenTTL = 60 * time.Second

	// timestampLayout matches SQLite's strftime('%Y-%m-%dT%H:%M:%fZ') output.
	// Using one fixed-width layout keeps lexical and chronological order equal.
	timestampLayout = "2006-01-02T15:04:05.000Z"

	tokenBytes = 32
)

var (
	// ErrRateLimited is wrapped by RateLimitError.
	ErrRateLimited = errors.New("rate limit exceeded")
	// ErrInvalidJoinCode means the supplied private join code is not accepted.
	ErrInvalidJoinCode = errors.New("invalid join code")
	// ErrInvalidEmail means the address is syntactically unusable.
	ErrInvalidEmail = errors.New("invalid email address")
	// ErrInvalidToken covers unknown, expired, consumed, and malformed tokens.
	ErrInvalidToken = errors.New("verification token is invalid or expired")
	// ErrInvalidResetToken covers unknown, expired, consumed, and malformed
	// password-reset tokens. Callers must not distinguish these cases.
	ErrInvalidResetToken = errors.New("password reset token is invalid or expired")
	// ErrEmailUnverified blocks session issuance and authentication.
	ErrEmailUnverified = errors.New("email address is not verified")
	// ErrSessionActive means the account already has an unexpired session.
	ErrSessionActive = errors.New("account already has an active session")
	// ErrInvalidSession covers unknown, revoked, and expired sessions.
	ErrInvalidSession = errors.New("session is invalid or expired")
	// ErrAccountNotFound is returned when a session is requested for no account.
	ErrAccountNotFound = errors.New("account not found")
	// ErrInvalidCredentials covers unknown emails, wrong passwords, and
	// unverified accounts. Callers must not distinguish these cases.
	ErrInvalidCredentials = errors.New("email or password is incorrect")
	// ErrInvalidGameToken covers unknown, expired, consumed, and malformed
	// game handoff tokens.
	ErrInvalidGameToken = errors.New("game token is invalid or expired")
)

// Delivery reports whether the transactional email was handed to the provider.
type Delivery string

const (
	// DeliverySent means the provider accepted the message.
	DeliverySent Delivery = "sent"
	// DeliveryDelayed means the account operation succeeded but email delivery
	// failed. The launcher tells the player to retry with resend.
	DeliveryDelayed Delivery = "delayed"
)

// Limits configures fixed-window request limits.
type Limits struct {
	RegistrationWindow   time.Duration
	RegistrationPerIP    int
	RegistrationPerEmail int

	VerificationWindow     time.Duration
	VerificationPerIP      int
	VerificationPerAccount int

	ResendWindow   time.Duration
	ResendPerIP    int
	ResendPerEmail int

	ResetRequestWindow   time.Duration
	ResetRequestPerIP    int
	ResetRequestPerEmail int

	ResetCompleteWindow     time.Duration
	ResetCompletePerIP      int
	ResetCompletePerAccount int

	LoginWindow     time.Duration
	LoginPerIP      int
	LoginPerAccount int
}

// DefaultLimits returns the initial production policy. Windows and thresholds
// are operational tunables; they are constants rather than request input.
func DefaultLimits() Limits {
	return Limits{
		RegistrationWindow:      15 * time.Minute,
		RegistrationPerIP:       10,
		RegistrationPerEmail:    3,
		VerificationWindow:      15 * time.Minute,
		VerificationPerIP:       30,
		VerificationPerAccount:  5,
		ResendWindow:            15 * time.Minute,
		ResendPerIP:             5,
		ResendPerEmail:          3,
		ResetRequestWindow:      15 * time.Minute,
		ResetRequestPerIP:       5,
		ResetRequestPerEmail:    3,
		ResetCompleteWindow:     15 * time.Minute,
		ResetCompletePerIP:      20,
		ResetCompletePerAccount: 10,
		LoginWindow:             15 * time.Minute,
		LoginPerIP:              20,
		LoginPerAccount:         10,
	}
}

// PasswordHasher hashes and verifies encoded account passwords. Production
// uses *password.Hasher; tests may wrap it to observe work on the unknown-email
// path.
type PasswordHasher interface {
	Hash(plaintext string) (string, error)
	Verify(encoded, plaintext string) (bool, error)
}

// Options constructs a Service.
type Options struct {
	DB       *database.DB
	Mail     email.Provider
	Clock    clock.Clock
	Hasher   PasswordHasher
	Logger   *slog.Logger
	JoinCode string
	// RequireJoinCode makes registration demand JoinCode. Online mode always
	// sets this; offline mode sets it only when an operator configured a code.
	RequireJoinCode bool
	Limits          Limits
	// PublicURL is the externally reachable portal base URL. When set, every
	// verification message carries a clickable link as well as the code.
	PublicURL string
}

// Service implements the account operations. It is safe for concurrent use.
type Service struct {
	db              *database.DB
	mail            email.Provider
	clock           clock.Clock
	hasher          PasswordHasher
	dummyHash       string
	logger          *slog.Logger
	joinCode        string
	requireJoinCode bool
	publicURL       string

	registerIP    *ratelimit.Limiter
	registerEmail *ratelimit.Limiter
	verifyIP      *ratelimit.Limiter
	verifyAccount *ratelimit.Limiter
	resendIP      *ratelimit.Limiter
	resendEmail   *ratelimit.Limiter
	resetIP       *ratelimit.Limiter
	resetEmail    *ratelimit.Limiter
	resetDoneIP   *ratelimit.Limiter
	resetDoneAcct *ratelimit.Limiter
	loginIP       *ratelimit.Limiter
	loginAccount  *ratelimit.Limiter
}

// RegisterRequest is one account registration attempt.
type RegisterRequest struct {
	Email    string
	Password string
	JoinCode string
	ClientIP string
}

// RegisterResult intentionally contains no account identifier or existence
// flag. New and existing addresses produce the same result.
type RegisterResult struct {
	Delivery Delivery
}

// ResendRequest asks for a fresh verification message.
type ResendRequest struct {
	Email    string
	ClientIP string
}

// ResendResult intentionally contains no account existence flag.
type ResendResult struct {
	Delivery Delivery
}

// ResetRequest asks for a password-reset message.
type ResetRequest struct {
	Email    string
	ClientIP string
}

// ResetResult intentionally contains no account existence flag.
type ResetResult struct {
	Delivery Delivery
}

// CompleteResetRequest consumes a reset token and replaces the password.
type CompleteResetRequest struct {
	Token    string
	Password string
	ClientIP string
}

// Principal is the authenticated account attached to a session.
type Principal struct {
	AccountID int64
	Email     string
	SessionID int64
}

// LoginRequest is one credential login attempt.
type LoginRequest struct {
	Email    string
	Password string
	ClientIP string
}

// LoginResult is a freshly created session. The raw token is returned exactly
// once; only its hash is persisted.
type LoginResult struct {
	Token     string
	ExpiresAt time.Time
	Principal Principal
}

// SessionInfo is a validated session and its absolute expiry.
type SessionInfo struct {
	Principal
	ExpiresAt time.Time
}

// GameToken is a short-lived, single-use handoff token issued to a launcher.
type GameToken struct {
	Token     string
	ExpiresAt time.Time
}

// RateLimitError reports how long remains in the current fixed window.
type RateLimitError struct {
	RetryAfter time.Duration
}

// Error implements error.
func (e *RateLimitError) Error() string {
	return "too many attempts; try again later"
}

// Unwrap lets callers match ErrRateLimited.
func (e *RateLimitError) Unwrap() error { return ErrRateLimited }

// New validates options and builds the account service.
func New(options Options) (*Service, error) {
	if options.DB == nil {
		return nil, errors.New("account service requires a database")
	}
	if options.Mail == nil {
		return nil, errors.New("account service requires an email provider")
	}
	if options.Clock == nil {
		return nil, errors.New("account service requires a clock")
	}

	hasher := options.Hasher
	if hasher == nil {
		hasher = password.New()
	}
	logger := options.Logger
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}

	// Unknown-email logins verify against this throwaway hash so the expensive
	// password work does not reveal whether an account exists. The plaintext is
	// random and discarded immediately.
	dummySecret, err := newToken()
	if err != nil {
		return nil, fmt.Errorf("prepare login verifier: %w", err)
	}
	dummyHash, err := hasher.Hash(dummySecret)
	if err != nil {
		return nil, fmt.Errorf("prepare login verifier: %w", err)
	}
	limits := options.Limits
	if limits == (Limits{}) {
		limits = DefaultLimits()
	}
	if err := validateLimits(limits); err != nil {
		return nil, err
	}

	joinCode := strings.TrimSpace(options.JoinCode)
	if options.RequireJoinCode {
		if len(joinCode) < 8 {
			return nil, errors.New("join code must be at least 8 characters when required")
		}
		if len(joinCode) > 256 {
			return nil, errors.New("join code must be at most 256 characters")
		}
	}

	publicURL := strings.TrimRight(strings.TrimSpace(options.PublicURL), "/")
	if publicURL != "" {
		parsed, err := url.Parse(publicURL)
		if err != nil || parsed.Host == "" || (parsed.Scheme != "https" && parsed.Scheme != "http") {
			return nil, errors.New("public URL must be an absolute http(s) URL")
		}
		if parsed.RawQuery != "" || parsed.Fragment != "" || parsed.Path != "" {
			return nil, errors.New("public URL must have no path, query, or fragment")
		}
	}

	return &Service{
		db:              options.DB,
		mail:            options.Mail,
		clock:           options.Clock,
		hasher:          hasher,
		dummyHash:       dummyHash,
		logger:          logger,
		joinCode:        joinCode,
		requireJoinCode: options.RequireJoinCode,
		publicURL:       publicURL,
		registerIP:      ratelimit.New(options.Clock, limits.RegistrationPerIP, limits.RegistrationWindow),
		registerEmail:   ratelimit.New(options.Clock, limits.RegistrationPerEmail, limits.RegistrationWindow),
		verifyIP:        ratelimit.New(options.Clock, limits.VerificationPerIP, limits.VerificationWindow),
		verifyAccount:   ratelimit.New(options.Clock, limits.VerificationPerAccount, limits.VerificationWindow),
		resendIP:        ratelimit.New(options.Clock, limits.ResendPerIP, limits.ResendWindow),
		resendEmail:     ratelimit.New(options.Clock, limits.ResendPerEmail, limits.ResendWindow),
		resetIP:         ratelimit.New(options.Clock, limits.ResetRequestPerIP, limits.ResetRequestWindow),
		resetEmail:      ratelimit.New(options.Clock, limits.ResetRequestPerEmail, limits.ResetRequestWindow),
		resetDoneIP:     ratelimit.New(options.Clock, limits.ResetCompletePerIP, limits.ResetCompleteWindow),
		resetDoneAcct:   ratelimit.New(options.Clock, limits.ResetCompletePerAccount, limits.ResetCompleteWindow),
		loginIP:         ratelimit.New(options.Clock, limits.LoginPerIP, limits.LoginWindow),
		loginAccount:    ratelimit.New(options.Clock, limits.LoginPerAccount, limits.LoginWindow),
	}, nil
}

func validateLimits(limits Limits) error {
	positive := []struct {
		name  string
		value int
	}{
		{"registration per IP", limits.RegistrationPerIP},
		{"registration per email", limits.RegistrationPerEmail},
		{"verification per IP", limits.VerificationPerIP},
		{"verification per account", limits.VerificationPerAccount},
		{"resend per IP", limits.ResendPerIP},
		{"resend per email", limits.ResendPerEmail},
		{"reset request per IP", limits.ResetRequestPerIP},
		{"reset request per email", limits.ResetRequestPerEmail},
		{"reset completion per IP", limits.ResetCompletePerIP},
		{"reset completion per account", limits.ResetCompletePerAccount},
		{"login per IP", limits.LoginPerIP},
		{"login per account", limits.LoginPerAccount},
	}
	for _, item := range positive {
		if item.value < 1 {
			return fmt.Errorf("%s limit must be positive", item.name)
		}
	}
	if limits.RegistrationWindow <= 0 ||
		limits.VerificationWindow <= 0 ||
		limits.ResendWindow <= 0 ||
		limits.ResetRequestWindow <= 0 ||
		limits.ResetCompleteWindow <= 0 ||
		limits.LoginWindow <= 0 {
		return errors.New("rate-limit windows must be positive")
	}
	return nil
}

// Register creates or re-sends verification for an address without disclosing
// which case occurred. The password hash is computed for every valid request so
// a new and an existing address take comparable work.
func (s *Service) Register(ctx context.Context, request RegisterRequest) (RegisterResult, error) {
	now := s.clock.Now()
	if ok, retryAfter := s.registerIP.Allow(ipKey(request.ClientIP)); !ok {
		return RegisterResult{}, &RateLimitError{RetryAfter: retryAfter}
	}
	if err := s.checkJoinCode(request.JoinCode); err != nil {
		return RegisterResult{}, err
	}

	address := NormalizeEmail(request.Email)
	if err := validateEmail(address); err != nil {
		return RegisterResult{}, err
	}
	if err := password.Validate(request.Password); err != nil {
		return RegisterResult{}, err
	}
	if ok, retryAfter := s.registerEmail.Allow("email:" + address); !ok {
		return RegisterResult{}, &RateLimitError{RetryAfter: retryAfter}
	}

	// Deliberately hash even when the account exists. This keeps the request's
	// expensive work independent of account existence.
	encodedHash, err := s.hasher.Hash(request.Password)
	if err != nil {
		return RegisterResult{}, fmt.Errorf("hash password: %w", err)
	}

	nowText := timestamp(now)
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return RegisterResult{}, fmt.Errorf("begin registration: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO accounts (email, password_hash, created_at, updated_at)
		VALUES (?, ?, ?, ?)
		ON CONFLICT(email) DO NOTHING`,
		address, encodedHash, nowText, nowText,
	); err != nil {
		return RegisterResult{}, fmt.Errorf("insert account: %w", err)
	}

	var (
		accountID  int64
		verifiedAt sql.NullString
	)
	if err := tx.QueryRowContext(ctx,
		`SELECT id, email_verified_at FROM accounts WHERE email = ?`, address,
	).Scan(&accountID, &verifiedAt); err != nil {
		return RegisterResult{}, fmt.Errorf("read registered account: %w", err)
	}

	var message email.Message
	if verifiedAt.Valid {
		message = existingAccountMessage(address)
	} else {
		token, err := s.issueVerificationToken(ctx, tx, accountID, now)
		if err != nil {
			return RegisterResult{}, err
		}
		message = verificationMessage(s.publicURL, address, token)
	}

	if err := tx.Commit(); err != nil {
		return RegisterResult{}, fmt.Errorf("commit registration: %w", err)
	}

	return RegisterResult{Delivery: s.deliver(ctx, accountID, message)}, nil
}

// Verify consumes a verification token and marks its account verified. A token
// is single-use: the update is conditional and transactional, so concurrent
// attempts cannot both succeed.
func (s *Service) Verify(ctx context.Context, token, clientIP string) error {
	now := s.clock.Now()
	if ok, retryAfter := s.verifyIP.Allow(ipKey(clientIP)); !ok {
		return &RateLimitError{RetryAfter: retryAfter}
	}

	token = strings.TrimSpace(token)
	if token == "" {
		return ErrInvalidToken
	}

	var (
		tokenID   int64
		accountID int64
		usedAt    sql.NullString
		expiresAt string
	)
	err := s.db.QueryRowContext(ctx, `
		SELECT id, account_id, used_at, expires_at
		FROM email_tokens
		WHERE token_hash = ? AND kind = 'verify_email'`,
		hashToken(token),
	).Scan(&tokenID, &accountID, &usedAt, &expiresAt)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrInvalidToken
	}
	if err != nil {
		return fmt.Errorf("read verification token: %w", err)
	}

	if ok, retryAfter := s.verifyAccount.Allow(accountKey(accountID)); !ok {
		return &RateLimitError{RetryAfter: retryAfter}
	}

	nowText := timestamp(now)
	if usedAt.Valid || expiresAt <= nowText {
		return ErrInvalidToken
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin verification: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	result, err := tx.ExecContext(ctx, `
		UPDATE email_tokens
		SET used_at = ?
		WHERE id = ? AND used_at IS NULL AND expires_at > ?`,
		nowText, tokenID, nowText,
	)
	if err != nil {
		return fmt.Errorf("consume verification token: %w", err)
	}
	consumed, err := result.RowsAffected()
	if err != nil {
		return fmt.Errorf("consume verification token: %w", err)
	}
	if consumed != 1 {
		return ErrInvalidToken
	}

	if _, err := tx.ExecContext(ctx, `
		UPDATE accounts
		SET email_verified_at = COALESCE(email_verified_at, ?), updated_at = ?
		WHERE id = ?`,
		nowText, nowText, accountID,
	); err != nil {
		return fmt.Errorf("mark account verified: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return fmt.Errorf("commit verification: %w", err)
	}
	return nil
}

// Resend issues a fresh token for an unverified account. Unknown and verified
// addresses return the same accepted result and no message.
func (s *Service) Resend(ctx context.Context, request ResendRequest) (ResendResult, error) {
	now := s.clock.Now()
	if ok, retryAfter := s.resendIP.Allow(ipKey(request.ClientIP)); !ok {
		return ResendResult{}, &RateLimitError{RetryAfter: retryAfter}
	}

	address := NormalizeEmail(request.Email)
	if err := validateEmail(address); err != nil {
		return ResendResult{}, err
	}
	if ok, retryAfter := s.resendEmail.Allow("email:" + address); !ok {
		return ResendResult{}, &RateLimitError{RetryAfter: retryAfter}
	}

	var (
		accountID  int64
		verifiedAt sql.NullString
	)
	err := s.db.QueryRowContext(ctx,
		`SELECT id, email_verified_at FROM accounts WHERE email = ?`, address,
	).Scan(&accountID, &verifiedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return ResendResult{Delivery: DeliverySent}, nil
	}
	if err != nil {
		return ResendResult{}, fmt.Errorf("read resend account: %w", err)
	}
	if verifiedAt.Valid {
		return ResendResult{Delivery: DeliverySent}, nil
	}

	nowText := timestamp(now)
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return ResendResult{}, fmt.Errorf("begin resend: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	// Take the write lock before re-reading so concurrent resends serialize
	// instead of failing a read-to-write upgrade under WAL.
	if _, err := tx.ExecContext(ctx,
		`UPDATE accounts SET updated_at = ? WHERE id = ?`, nowText, accountID,
	); err != nil {
		return ResendResult{}, fmt.Errorf("lock resend account: %w", err)
	}
	verifiedAt = sql.NullString{}
	if err := tx.QueryRowContext(ctx,
		`SELECT email_verified_at FROM accounts WHERE id = ?`, accountID,
	).Scan(&verifiedAt); err != nil {
		return ResendResult{}, fmt.Errorf("re-read resend account: %w", err)
	}
	if verifiedAt.Valid {
		return ResendResult{Delivery: DeliverySent}, nil
	}

	token, err := s.issueVerificationToken(ctx, tx, accountID, now)
	if err != nil {
		return ResendResult{}, err
	}
	if err := tx.Commit(); err != nil {
		return ResendResult{}, fmt.Errorf("commit resend: %w", err)
	}

	return ResendResult{
		Delivery: s.deliver(ctx, accountID, verificationMessage(s.publicURL, address, token)),
	}, nil
}

// RequestPasswordReset issues a single-use reset token for a registered
// address. Unknown addresses return the same accepted result and no message, so
// the caller cannot learn whether an account exists. Issuing a fresh token
// invalidates every older unused reset token for the account.
func (s *Service) RequestPasswordReset(ctx context.Context, request ResetRequest) (ResetResult, error) {
	now := s.clock.Now()
	if ok, retryAfter := s.resetIP.Allow(ipKey(request.ClientIP)); !ok {
		return ResetResult{}, &RateLimitError{RetryAfter: retryAfter}
	}

	address := NormalizeEmail(request.Email)
	if err := validateEmail(address); err != nil {
		return ResetResult{}, err
	}
	if ok, retryAfter := s.resetEmail.Allow("email:" + address); !ok {
		return ResetResult{}, &RateLimitError{RetryAfter: retryAfter}
	}

	var accountID int64
	err := s.db.QueryRowContext(ctx,
		`SELECT id FROM accounts WHERE email = ?`, address,
	).Scan(&accountID)
	if errors.Is(err, sql.ErrNoRows) {
		return ResetResult{Delivery: DeliverySent}, nil
	}
	if err != nil {
		return ResetResult{}, fmt.Errorf("read reset account: %w", err)
	}

	nowText := timestamp(now)
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return ResetResult{}, fmt.Errorf("begin reset request: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	// Take the write lock before issuing the token so concurrent requests for
	// the same account serialize instead of racing to invalidate each other.
	if _, err := tx.ExecContext(ctx,
		`UPDATE accounts SET updated_at = ? WHERE id = ?`, nowText, accountID,
	); err != nil {
		return ResetResult{}, fmt.Errorf("lock reset account: %w", err)
	}

	token, err := s.issueResetToken(ctx, tx, accountID, now)
	if err != nil {
		return ResetResult{}, err
	}
	if err := tx.Commit(); err != nil {
		return ResetResult{}, fmt.Errorf("commit reset request: %w", err)
	}

	return ResetResult{
		Delivery: s.deliver(ctx, accountID, resetMessage(address, token)),
	}, nil
}

// CompletePasswordReset consumes a reset token and replaces the account
// password. Unknown, expired, and already-used tokens all return
// ErrInvalidResetToken without changing anything. A successful reset revokes
// every existing session for the account, plus any unused game handoff tokens,
// so a stolen session cannot survive the password change.
func (s *Service) CompletePasswordReset(ctx context.Context, request CompleteResetRequest) error {
	now := s.clock.Now()
	if ok, retryAfter := s.resetDoneIP.Allow(ipKey(request.ClientIP)); !ok {
		return &RateLimitError{RetryAfter: retryAfter}
	}

	token := strings.TrimSpace(request.Token)
	if token == "" {
		return ErrInvalidResetToken
	}
	if err := password.Validate(request.Password); err != nil {
		return err
	}

	var (
		tokenID   int64
		accountID int64
		usedAt    sql.NullString
		expiresAt string
	)
	err := s.db.QueryRowContext(ctx, `
		SELECT id, account_id, used_at, expires_at
		FROM email_tokens
		WHERE token_hash = ? AND kind = 'reset_password'`,
		hashToken(token),
	).Scan(&tokenID, &accountID, &usedAt, &expiresAt)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrInvalidResetToken
	}
	if err != nil {
		return fmt.Errorf("read reset token: %w", err)
	}

	if ok, retryAfter := s.resetDoneAcct.Allow(accountKey(accountID)); !ok {
		return &RateLimitError{RetryAfter: retryAfter}
	}

	nowText := timestamp(now)
	if usedAt.Valid || expiresAt <= nowText {
		return ErrInvalidResetToken
	}

	encodedHash, err := s.hasher.Hash(request.Password)
	if err != nil {
		return fmt.Errorf("hash reset password: %w", err)
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin password reset: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	// Conditional consumption makes the token single-use even when two
	// requests race: SQLite serializes the write and only the first update
	// affects a row.
	result, err := tx.ExecContext(ctx, `
		UPDATE email_tokens
		SET used_at = ?
		WHERE id = ? AND used_at IS NULL AND expires_at > ?`,
		nowText, tokenID, nowText,
	)
	if err != nil {
		return fmt.Errorf("consume reset token: %w", err)
	}
	consumed, err := result.RowsAffected()
	if err != nil {
		return fmt.Errorf("consume reset token: %w", err)
	}
	if consumed != 1 {
		return ErrInvalidResetToken
	}

	if _, err := tx.ExecContext(ctx, `
		UPDATE accounts
		SET password_hash = ?, updated_at = ?
		WHERE id = ?`,
		encodedHash, nowText, accountID,
	); err != nil {
		return fmt.Errorf("replace account password: %w", err)
	}

	if _, err := tx.ExecContext(ctx, `
		UPDATE sessions
		SET revoked_at = COALESCE(revoked_at, ?)
		WHERE account_id = ? AND revoked_at IS NULL`,
		nowText, accountID,
	); err != nil {
		return fmt.Errorf("revoke reset account sessions: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `
		UPDATE game_handoff_tokens
		SET revoked_at = ?
		WHERE account_id = ? AND used_at IS NULL AND revoked_at IS NULL`,
		nowText, accountID,
	); err != nil {
		return fmt.Errorf("revoke reset account game tokens: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return fmt.Errorf("commit password reset: %w", err)
	}
	return nil
}

// Login verifies credentials and creates the account's one active session.
//
// Unknown emails, wrong passwords, and unverified accounts all return
// ErrInvalidCredentials. Unknown emails still verify against a throwaway hash so
// the work factor does not disclose whether an account exists. A correct login
// for an account that already has an unexpired session returns ErrSessionActive
// without creating another session.
func (s *Service) Login(ctx context.Context, request LoginRequest) (LoginResult, error) {
	if ok, retryAfter := s.loginIP.Allow(ipKey(request.ClientIP)); !ok {
		return LoginResult{}, &RateLimitError{RetryAfter: retryAfter}
	}

	address := NormalizeEmail(request.Email)
	if ok, retryAfter := s.loginAccount.Allow("login:" + address); !ok {
		return LoginResult{}, &RateLimitError{RetryAfter: retryAfter}
	}

	var (
		principal  Principal
		encoded    string
		verifiedAt sql.NullString
	)
	err := s.db.QueryRowContext(ctx, `
		SELECT id, email, password_hash, email_verified_at
		FROM accounts
		WHERE email = ?`,
		address,
	).Scan(&principal.AccountID, &principal.Email, &encoded, &verifiedAt)
	unknown := errors.Is(err, sql.ErrNoRows)
	if err != nil && !unknown {
		return LoginResult{}, fmt.Errorf("read login account: %w", err)
	}
	if unknown {
		encoded = s.dummyHash
	}

	matches, err := s.hasher.Verify(encoded, request.Password)
	if err != nil {
		return LoginResult{}, fmt.Errorf("verify login password: %w", err)
	}
	if unknown || !matches || !verifiedAt.Valid {
		return LoginResult{}, ErrInvalidCredentials
	}

	// Use the clock after password verification so a session that expires
	// during the expensive hash is treated as expired, not active.
	token, sessionID, expiresAt, err := s.issueSession(ctx, principal.AccountID, s.clock.Now())
	if err != nil {
		return LoginResult{}, err
	}
	principal.SessionID = sessionID
	return LoginResult{
		Token:     token,
		ExpiresAt: expiresAt,
		Principal: principal,
	}, nil
}

// Logout revokes the presented session and its outstanding unused game tokens.
// Unknown, expired, and already-revoked session tokens are a successful no-op so
// the caller cannot learn whether a token was valid. Session expiry deliberately
// does not revoke game tokens; only explicit logout does.
func (s *Service) Logout(ctx context.Context, token string) error {
	token = strings.TrimSpace(token)
	if token == "" {
		return nil
	}

	nowText := timestamp(s.clock.Now())
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin logout: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	var sessionID int64
	err = tx.QueryRowContext(ctx,
		`SELECT id FROM sessions WHERE token_hash = ?`, hashToken(token),
	).Scan(&sessionID)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("read logout session: %w", err)
	}

	if _, err := tx.ExecContext(ctx, `
		UPDATE sessions
		SET revoked_at = COALESCE(revoked_at, ?)
		WHERE id = ?`,
		nowText, sessionID,
	); err != nil {
		return fmt.Errorf("revoke session: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `
		UPDATE game_handoff_tokens
		SET revoked_at = ?
		WHERE session_id = ? AND used_at IS NULL AND revoked_at IS NULL`,
		nowText, sessionID,
	); err != nil {
		return fmt.Errorf("revoke session game tokens: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return fmt.Errorf("commit logout: %w", err)
	}
	return nil
}

// ValidateSession resolves a session token to its verified principal and
// absolute expiry. It rejects unknown, revoked, expired, and unverified
// accounts.
func (s *Service) ValidateSession(ctx context.Context, token string) (SessionInfo, error) {
	token = strings.TrimSpace(token)
	if token == "" {
		return SessionInfo{}, ErrInvalidSession
	}

	var (
		info       SessionInfo
		verifiedAt sql.NullString
		expiresAt  string
	)
	err := s.db.QueryRowContext(ctx, `
		SELECT s.id, s.account_id, a.email, a.email_verified_at, s.expires_at
		FROM sessions AS s
		JOIN accounts AS a ON a.id = s.account_id
		WHERE s.token_hash = ? AND s.revoked_at IS NULL AND s.expires_at > ?`,
		hashToken(token), timestamp(s.clock.Now()),
	).Scan(&info.SessionID, &info.AccountID, &info.Email, &verifiedAt, &expiresAt)
	if errors.Is(err, sql.ErrNoRows) {
		return SessionInfo{}, ErrInvalidSession
	}
	if err != nil {
		return SessionInfo{}, fmt.Errorf("read session: %w", err)
	}
	if !verifiedAt.Valid {
		return SessionInfo{}, ErrEmailUnverified
	}

	expiry, err := parseTimestamp(expiresAt)
	if err != nil {
		return SessionInfo{}, fmt.Errorf("parse session expiry: %w", err)
	}
	info.ExpiresAt = expiry
	return info, nil
}

// Authenticate resolves a session token to a verified principal. It is the
// reusable gate for character HTTP operations and the game handshake.
func (s *Service) Authenticate(ctx context.Context, token string) (Principal, error) {
	info, err := s.ValidateSession(ctx, token)
	if err != nil {
		return Principal{}, err
	}
	return info.Principal, nil
}

// IssueSession creates a session for a verified account. The character API in a
// later ticket must call Authenticate before every character operation; this is
// the issuance half of that gate.
func (s *Service) IssueSession(ctx context.Context, accountID int64) (string, error) {
	now := s.clock.Now()

	var verifiedAt sql.NullString
	err := s.db.QueryRowContext(ctx,
		`SELECT email_verified_at FROM accounts WHERE id = ?`, accountID,
	).Scan(&verifiedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return "", ErrAccountNotFound
	}
	if err != nil {
		return "", fmt.Errorf("read session account: %w", err)
	}
	if !verifiedAt.Valid {
		return "", ErrEmailUnverified
	}

	token, _, _, err := s.issueSession(ctx, accountID, now)
	return token, err
}

// IssueGameToken exchanges a valid session for a short-lived, single-use game
// handoff token. Only the hash is stored. The token is intentionally not tied to
// the session's continued validity when consumed, so an already-connected game
// survives its account session expiring.
func (s *Service) IssueGameToken(ctx context.Context, sessionToken string) (GameToken, error) {
	info, err := s.ValidateSession(ctx, sessionToken)
	if err != nil {
		return GameToken{}, err
	}

	now := s.clock.Now()
	rawToken, err := newToken()
	if err != nil {
		return GameToken{}, err
	}
	expiresAt := now.Add(GameTokenTTL)

	// Insert only while the session is still unrevoked and unexpired. This
	// closes the race where an explicit logout between validation and insert
	// could otherwise leave a fresh unused token. SQLite serializes the write:
	// either logout sees and revokes this token, or this insert observes the
	// revoked session and creates nothing.
	result, err := s.db.ExecContext(ctx, `
		INSERT INTO game_handoff_tokens
			(account_id, session_id, token_hash, created_at, expires_at)
		SELECT s.account_id, s.id, ?, ?, ?
		FROM sessions AS s
		JOIN accounts AS a ON a.id = s.account_id
		WHERE s.id = ? AND s.account_id = ?
		  AND s.revoked_at IS NULL AND s.expires_at > ?
		  AND a.email_verified_at IS NOT NULL`,
		hashToken(rawToken), timestamp(now), timestamp(expiresAt),
		info.SessionID, info.AccountID, timestamp(now),
	)
	if err != nil {
		return GameToken{}, fmt.Errorf("create game token: %w", err)
	}
	created, err := result.RowsAffected()
	if err != nil {
		return GameToken{}, fmt.Errorf("create game token: %w", err)
	}
	if created != 1 {
		return GameToken{}, ErrInvalidSession
	}

	return GameToken{Token: rawToken, ExpiresAt: expiresAt.UTC()}, nil
}

// ConsumeGameToken atomically validates and consumes a game handoff token. A
// second use, an expired token, an explicitly revoked token, or an unknown token
// returns ErrInvalidGameToken. The account session is deliberately not
// re-checked: an active game keeps its already-issued handoff after the 24-hour
// session expires. Explicit logout revokes unused tokens separately.
func (s *Service) ConsumeGameToken(ctx context.Context, token string) (Principal, error) {
	token = strings.TrimSpace(token)
	if token == "" {
		return Principal{}, ErrInvalidGameToken
	}

	nowText := timestamp(s.clock.Now())
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return Principal{}, fmt.Errorf("begin game token consumption: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	result, err := tx.ExecContext(ctx, `
		UPDATE game_handoff_tokens
		SET used_at = ?
		WHERE token_hash = ? AND used_at IS NULL AND revoked_at IS NULL AND expires_at > ?`,
		nowText, hashToken(token), nowText,
	)
	if err != nil {
		return Principal{}, fmt.Errorf("consume game token: %w", err)
	}
	consumed, err := result.RowsAffected()
	if err != nil {
		return Principal{}, fmt.Errorf("consume game token: %w", err)
	}
	if consumed != 1 {
		return Principal{}, ErrInvalidGameToken
	}

	var principal Principal
	err = tx.QueryRowContext(ctx, `
		SELECT g.account_id, a.email, g.session_id
		FROM game_handoff_tokens AS g
		JOIN accounts AS a ON a.id = g.account_id
		WHERE g.token_hash = ?`,
		hashToken(token),
	).Scan(&principal.AccountID, &principal.Email, &principal.SessionID)
	if err != nil {
		return Principal{}, fmt.Errorf("read consumed game token: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return Principal{}, fmt.Errorf("commit game token consumption: %w", err)
	}
	return principal, nil
}

func (s *Service) issueSession(ctx context.Context, accountID int64, now time.Time) (string, int64, time.Time, error) {
	nowText := timestamp(now)

	var existingID int64
	err := s.db.QueryRowContext(ctx, `
		SELECT id FROM sessions
		WHERE account_id = ? AND revoked_at IS NULL AND expires_at > ?
		LIMIT 1`,
		accountID, nowText,
	).Scan(&existingID)
	if err == nil {
		return "", 0, time.Time{}, ErrSessionActive
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return "", 0, time.Time{}, fmt.Errorf("read active session: %w", err)
	}

	// Retire an aged-out session explicitly using the injected clock. The
	// schema trigger uses SQLite's wall clock as a backstop, but the service
	// must not depend on those clocks agreeing.
	if _, err := s.db.ExecContext(ctx, `
		UPDATE sessions
		SET revoked_at = ?
		WHERE account_id = ? AND revoked_at IS NULL AND expires_at <= ?`,
		nowText, accountID, nowText,
	); err != nil {
		return "", 0, time.Time{}, fmt.Errorf("revoke expired session: %w", err)
	}

	rawToken, err := newToken()
	if err != nil {
		return "", 0, time.Time{}, err
	}
	expiresAt := now.Add(SessionTTL)

	result, err := s.db.ExecContext(ctx, `
		INSERT INTO sessions (account_id, token_hash, created_at, expires_at)
		VALUES (?, ?, ?, ?)`,
		accountID, hashToken(rawToken), nowText, timestamp(expiresAt),
	)
	if err != nil {
		// The partial unique index is the final race guard for one session per
		// account. Map the constraint to the same friendly error as the query.
		if strings.Contains(err.Error(), "UNIQUE constraint failed") {
			return "", 0, time.Time{}, ErrSessionActive
		}
		return "", 0, time.Time{}, fmt.Errorf("create session: %w", err)
	}
	sessionID, err := result.LastInsertId()
	if err != nil {
		return "", 0, time.Time{}, fmt.Errorf("read session id: %w", err)
	}
	return rawToken, sessionID, expiresAt.UTC(), nil
}

func (s *Service) checkJoinCode(provided string) error {
	if !s.requireJoinCode {
		return nil
	}

	given := []byte(strings.TrimSpace(provided))
	expected := []byte(s.joinCode)
	if len(given) != len(expected) {
		// Keep the rejection path free of an early length-dependent return.
		_ = subtle.ConstantTimeCompare(expected, expected)
		return ErrInvalidJoinCode
	}
	if subtle.ConstantTimeCompare(given, expected) != 1 {
		return ErrInvalidJoinCode
	}
	return nil
}

func (s *Service) issueVerificationToken(ctx context.Context, tx *sql.Tx, accountID int64, now time.Time) (string, error) {
	rawToken, err := newToken()
	if err != nil {
		return "", err
	}

	nowText := timestamp(now)
	expiresAt := timestamp(now.Add(VerificationTokenTTL))

	// Resend policy: a fresh token invalidates every older unused verification
	// token for the account. Only the newest email can be used.
	if _, err := tx.ExecContext(ctx, `
		UPDATE email_tokens
		SET used_at = ?
		WHERE account_id = ? AND kind = 'verify_email' AND used_at IS NULL`,
		nowText, accountID,
	); err != nil {
		return "", fmt.Errorf("invalidate older verification tokens: %w", err)
	}

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO email_tokens (account_id, kind, token_hash, created_at, expires_at)
		VALUES (?, 'verify_email', ?, ?, ?)`,
		accountID, hashToken(rawToken), nowText, expiresAt,
	); err != nil {
		return "", fmt.Errorf("insert verification token: %w", err)
	}
	return rawToken, nil
}

func (s *Service) issueResetToken(ctx context.Context, tx *sql.Tx, accountID int64, now time.Time) (string, error) {
	rawToken, err := newToken()
	if err != nil {
		return "", err
	}

	nowText := timestamp(now)
	expiresAt := timestamp(now.Add(ResetTokenTTL))

	// A fresh reset request invalidates every older unused reset token for the
	// account. Only the newest email can be used.
	if _, err := tx.ExecContext(ctx, `
		UPDATE email_tokens
		SET used_at = ?
		WHERE account_id = ? AND kind = 'reset_password' AND used_at IS NULL`,
		nowText, accountID,
	); err != nil {
		return "", fmt.Errorf("invalidate older reset tokens: %w", err)
	}

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO email_tokens (account_id, kind, token_hash, created_at, expires_at)
		VALUES (?, 'reset_password', ?, ?, ?)`,
		accountID, hashToken(rawToken), nowText, expiresAt,
	); err != nil {
		return "", fmt.Errorf("insert reset token: %w", err)
	}
	return rawToken, nil
}

func (s *Service) deliver(ctx context.Context, accountID int64, message email.Message) Delivery {
	if err := s.mail.Send(ctx, message); err != nil {
		// Never include the address, token, password, or join code in the log.
		s.logger.Warn("transactional email delivery failed",
			"account_id", accountID,
			"error", err,
		)
		return DeliveryDelayed
	}
	return DeliverySent
}

func verificationMessage(publicURL, address, token string) email.Message {
	text := "A registration was requested for this address.\n\n"
	if publicURL != "" {
		text += "Verify by opening this link:\n" +
			publicURL + "/verify?token=" + url.QueryEscape(token) + "\n\n"
	}
	text += "Verification code: " + token + "\n\n"
	return email.Message{
		To:      address,
		Subject: "Verify your RPG Godot account",
		Text: text +
			"The link and code expire in 24 hours and can be used once. " +
			"If you did not request it, ignore this message.\n",
	}
}

func resetMessage(address, token string) email.Message {
	return email.Message{
		To:      address,
		Subject: "Reset your RPG Godot password",
		Text: "A password reset was requested for this address.\n\n" +
			"Reset code: " + token + "\n\n" +
			"The code expires in one hour and can be used once. " +
			"If you did not request it, ignore this message.\n",
	}
}

func existingAccountMessage(address string) email.Message {
	return email.Message{
		To:      address,
		Subject: "Your RPG Godot account already exists",
		Text: "An account is already registered for this address.\n\n" +
			"If you requested registration, sign in with your existing password " +
			"or use the password-reset flow when it is available. " +
			"If you did not request this, ignore this message.\n",
	}
}

// NormalizeEmail trims surrounding whitespace and lowercases the address. The
// schema is NOCASE as well; normalizing here makes lookups and tests explicit.
func NormalizeEmail(address string) string {
	return strings.ToLower(strings.TrimSpace(address))
}

func validateEmail(address string) error {
	if address == "" || len(address) > 254 {
		return ErrInvalidEmail
	}
	if strings.ContainsAny(address, " \t\r\n<>") {
		return ErrInvalidEmail
	}
	parsed, err := mail.ParseAddress(address)
	if err != nil || parsed.Address != address {
		return ErrInvalidEmail
	}
	return nil
}

func newToken() (string, error) {
	raw := make([]byte, tokenBytes)
	if _, err := rand.Read(raw); err != nil {
		return "", fmt.Errorf("generate token: %w", err)
	}
	return base64.RawURLEncoding.EncodeToString(raw), nil
}

func hashToken(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:])
}

func timestamp(t time.Time) string {
	return t.UTC().Format(timestampLayout)
}

func parseTimestamp(value string) (time.Time, error) {
	// Service-written rows use timestampLayout. Accept the standard layouts too
	// so hand-maintained rows and older fixtures remain readable.
	for _, layout := range []string{timestampLayout, time.RFC3339Nano, time.RFC3339} {
		if parsed, err := time.Parse(layout, value); err == nil {
			return parsed, nil
		}
	}
	return time.Time{}, fmt.Errorf("unrecognized timestamp %q", value)
}

func ipKey(clientIP string) string {
	clientIP = strings.TrimSpace(clientIP)
	if clientIP == "" {
		clientIP = "unknown"
	}
	return "ip:" + clientIP
}

func accountKey(accountID int64) string {
	return fmt.Sprintf("account:%d", accountID)
}
