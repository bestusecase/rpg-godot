// Package account implements registration, email verification, resend, and
// the verified-account session gate for the auth/portal service.
//
// The package owns account policy; HTTP handlers only parse transport input and
// map errors. Every operation that can be abused is rate-limited through the
// injected clock, and observable responses never disclose whether an email is
// registered.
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
	// SessionTTL is the absolute lifetime of an authenticated session.
	SessionTTL = 24 * time.Hour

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
	// ErrEmailUnverified blocks session issuance and authentication.
	ErrEmailUnverified = errors.New("email address is not verified")
	// ErrSessionActive means the account already has an unexpired session.
	ErrSessionActive = errors.New("account already has an active session")
	// ErrInvalidSession covers unknown, revoked, and expired sessions.
	ErrInvalidSession = errors.New("session is invalid or expired")
	// ErrAccountNotFound is returned when a session is requested for no account.
	ErrAccountNotFound = errors.New("account not found")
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
}

// DefaultLimits returns the initial production policy. Windows and thresholds
// are operational tunables; they are constants rather than request input.
func DefaultLimits() Limits {
	return Limits{
		RegistrationWindow:     15 * time.Minute,
		RegistrationPerIP:      10,
		RegistrationPerEmail:   3,
		VerificationWindow:     15 * time.Minute,
		VerificationPerIP:      30,
		VerificationPerAccount: 5,
		ResendWindow:           15 * time.Minute,
		ResendPerIP:            5,
		ResendPerEmail:         3,
	}
}

// Options constructs a Service.
type Options struct {
	DB       *database.DB
	Mail     email.Provider
	Clock    clock.Clock
	Hasher   *password.Hasher
	Logger   *slog.Logger
	JoinCode string
	// RequireJoinCode makes registration demand JoinCode. Online mode always
	// sets this; offline mode sets it only when an operator configured a code.
	RequireJoinCode bool
	Limits          Limits
}

// Service implements the account operations. It is safe for concurrent use.
type Service struct {
	db              *database.DB
	mail            email.Provider
	clock           clock.Clock
	hasher          *password.Hasher
	logger          *slog.Logger
	joinCode        string
	requireJoinCode bool

	registerIP    *ratelimit.Limiter
	registerEmail *ratelimit.Limiter
	verifyIP      *ratelimit.Limiter
	verifyAccount *ratelimit.Limiter
	resendIP      *ratelimit.Limiter
	resendEmail   *ratelimit.Limiter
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

// Principal is the authenticated account attached to a session.
type Principal struct {
	AccountID int64
	Email     string
	SessionID int64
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

	return &Service{
		db:              options.DB,
		mail:            options.Mail,
		clock:           options.Clock,
		hasher:          hasher,
		logger:          logger,
		joinCode:        joinCode,
		requireJoinCode: options.RequireJoinCode,
		registerIP:      ratelimit.New(options.Clock, limits.RegistrationPerIP, limits.RegistrationWindow),
		registerEmail:   ratelimit.New(options.Clock, limits.RegistrationPerEmail, limits.RegistrationWindow),
		verifyIP:        ratelimit.New(options.Clock, limits.VerificationPerIP, limits.VerificationWindow),
		verifyAccount:   ratelimit.New(options.Clock, limits.VerificationPerAccount, limits.VerificationWindow),
		resendIP:        ratelimit.New(options.Clock, limits.ResendPerIP, limits.ResendWindow),
		resendEmail:     ratelimit.New(options.Clock, limits.ResendPerEmail, limits.ResendWindow),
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
	}
	for _, item := range positive {
		if item.value < 1 {
			return fmt.Errorf("%s limit must be positive", item.name)
		}
	}
	if limits.RegistrationWindow <= 0 || limits.VerificationWindow <= 0 || limits.ResendWindow <= 0 {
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
		message = verificationMessage(address, token)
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
		Delivery: s.deliver(ctx, accountID, verificationMessage(address, token)),
	}, nil
}

// IssueSession creates a session for a verified account. The character API in a
// later ticket must call Authenticate before every character operation; this is
// the issuance half of that gate.
func (s *Service) IssueSession(ctx context.Context, accountID int64) (string, error) {
	now := s.clock.Now()
	nowText := timestamp(now)

	var (
		address    string
		verifiedAt sql.NullString
	)
	err := s.db.QueryRowContext(ctx,
		`SELECT email, email_verified_at FROM accounts WHERE id = ?`, accountID,
	).Scan(&address, &verifiedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return "", ErrAccountNotFound
	}
	if err != nil {
		return "", fmt.Errorf("read session account: %w", err)
	}
	if !verifiedAt.Valid {
		return "", ErrEmailUnverified
	}

	var sessionID int64
	err = s.db.QueryRowContext(ctx, `
		SELECT id FROM sessions
		WHERE account_id = ? AND revoked_at IS NULL AND expires_at > ?`,
		accountID, nowText,
	).Scan(&sessionID)
	if err == nil {
		return "", ErrSessionActive
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return "", fmt.Errorf("read active session: %w", err)
	}

	rawToken, err := newToken()
	if err != nil {
		return "", err
	}
	expiresAt := timestamp(now.Add(SessionTTL))

	_, err = s.db.ExecContext(ctx, `
		INSERT INTO sessions (account_id, token_hash, created_at, expires_at)
		VALUES (?, ?, ?, ?)`,
		accountID, hashToken(rawToken), nowText, expiresAt,
	)
	if err != nil {
		// The partial unique index is the final race guard for one session per
		// account. Map the constraint to the same friendly error as the query.
		if strings.Contains(err.Error(), "UNIQUE constraint failed") {
			return "", ErrSessionActive
		}
		return "", fmt.Errorf("create session: %w", err)
	}
	return rawToken, nil
}

// Authenticate resolves a session token to a verified principal. It is the
// reusable gate for the future character HTTP operations and the game handshake.
func (s *Service) Authenticate(ctx context.Context, token string) (Principal, error) {
	token = strings.TrimSpace(token)
	if token == "" {
		return Principal{}, ErrInvalidSession
	}

	var (
		principal  Principal
		verifiedAt sql.NullString
	)
	err := s.db.QueryRowContext(ctx, `
		SELECT s.id, s.account_id, a.email, a.email_verified_at
		FROM sessions AS s
		JOIN accounts AS a ON a.id = s.account_id
		WHERE s.token_hash = ? AND s.revoked_at IS NULL AND s.expires_at > ?`,
		hashToken(token), timestamp(s.clock.Now()),
	).Scan(&principal.SessionID, &principal.AccountID, &principal.Email, &verifiedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return Principal{}, ErrInvalidSession
	}
	if err != nil {
		return Principal{}, fmt.Errorf("read session: %w", err)
	}
	if !verifiedAt.Valid {
		return Principal{}, ErrEmailUnverified
	}
	return principal, nil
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

func verificationMessage(address, token string) email.Message {
	return email.Message{
		To:      address,
		Subject: "Verify your RPG Godot account",
		Text: "A registration was requested for this address.\n\n" +
			"Verification code: " + token + "\n\n" +
			"The code expires in 24 hours and can be used once. " +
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
