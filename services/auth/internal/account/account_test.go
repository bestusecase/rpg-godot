package account_test

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/account"
	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
	"github.com/bestusecase/rpg-godot/services/auth/internal/email"
	"github.com/bestusecase/rpg-godot/services/auth/internal/password"
)

const joinCode = "correct-horse-join"

var baseTime = time.Date(2026, time.March, 1, 10, 0, 0, 0, time.UTC)

type fixture struct {
	db      *database.DB
	clock   *clock.Fake
	mail    *email.Fake
	hasher  *password.Hasher
	service *account.Service
}

func newFixture(t *testing.T, mutate ...func(*account.Options)) *fixture {
	t.Helper()

	db, err := database.Open(context.Background(), filepath.Join(t.TempDir(), "auth.db"))
	if err != nil {
		t.Fatalf("database.Open() error = %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if _, err := db.Migrate(context.Background()); err != nil {
		t.Fatalf("Migrate() error = %v", err)
	}

	hasher, err := password.NewWithIterations(1000)
	if err != nil {
		t.Fatalf("password.NewWithIterations() error = %v", err)
	}
	fakeClock := clock.NewFake(baseTime)
	mail := email.NewFake()
	options := account.Options{
		DB:       db,
		Mail:     mail,
		Clock:    fakeClock,
		Hasher:   hasher,
		JoinCode: joinCode,
	}
	for _, fn := range mutate {
		fn(&options)
	}

	service, err := account.New(options)
	if err != nil {
		t.Fatalf("account.New() error = %v", err)
	}
	return &fixture{db: db, clock: fakeClock, mail: mail, hasher: hasher, service: service}
}

func (f *fixture) register(t *testing.T, emailAddress, plaintext, clientIP string) account.RegisterResult {
	t.Helper()
	result, err := f.service.Register(context.Background(), account.RegisterRequest{
		Email:    emailAddress,
		Password: plaintext,
		ClientIP: clientIP,
	})
	if err != nil {
		t.Fatalf("Register(%q) error = %v", emailAddress, err)
	}
	return result
}

func verificationCode(t *testing.T, message email.Message) string {
	t.Helper()
	for _, line := range strings.Split(message.Text, "\n") {
		if code, ok := strings.CutPrefix(line, "Verification code: "); ok {
			return strings.TrimSpace(code)
		}
	}
	t.Fatalf("message has no verification code:\n%s", message.Text)
	return ""
}

func accountCount(t *testing.T, db *database.DB) int {
	t.Helper()
	var count int
	if err := db.QueryRow(`SELECT COUNT(*) FROM accounts`).Scan(&count); err != nil {
		t.Fatalf("count accounts: %v", err)
	}
	return count
}

func TestRegisterCreatesUnverifiedAccountWithHashedPasswordAndToken(t *testing.T) {
	f := newFixture(t)

	result := f.register(t, " Player@Example.COM ", "correct horse battery staple", "203.0.113.10")
	if result.Delivery != account.DeliverySent {
		t.Fatalf("delivery = %q, want %q", result.Delivery, account.DeliverySent)
	}
	if got := accountCount(t, f.db); got != 1 {
		t.Fatalf("account count = %d, want 1", got)
	}

	var storedEmail, storedHash string
	var verifiedAt *string
	var accountID int64
	err := f.db.QueryRow(
		`SELECT id, email, password_hash, email_verified_at FROM accounts`,
	).Scan(&accountID, &storedEmail, &storedHash, &verifiedAt)
	if err != nil {
		t.Fatalf("read account: %v", err)
	}
	if storedEmail != "player@example.com" {
		t.Fatalf("stored email = %q, want normalized player@example.com", storedEmail)
	}
	if verifiedAt != nil {
		t.Fatal("new account was already verified")
	}
	if storedHash == "correct horse battery staple" || strings.Contains(storedHash, "correct horse") {
		t.Fatal("password was stored in plaintext")
	}
	if !strings.HasPrefix(storedHash, "pbkdf2-sha256$1000$") {
		t.Fatalf("stored hash = %q, want encoded PBKDF2 output", storedHash)
	}
	if ok, err := f.hasher.Verify(storedHash, "correct horse battery staple"); err != nil || !ok {
		t.Fatalf("stored hash does not verify the password (ok=%v err=%v)", ok, err)
	}

	messages := f.mail.Messages()
	if len(messages) != 1 {
		t.Fatalf("sent messages = %d, want 1", len(messages))
	}
	if messages[0].To != "player@example.com" {
		t.Fatalf("message recipient = %q", messages[0].To)
	}
	code := verificationCode(t, messages[0])

	var tokenHash, kind, expiresAt, createdAt string
	var usedAt *string
	err = f.db.QueryRow(
		`SELECT token_hash, kind, expires_at, created_at, used_at FROM email_tokens WHERE account_id = ?`,
		accountID,
	).Scan(&tokenHash, &kind, &expiresAt, &createdAt, &usedAt)
	if err != nil {
		t.Fatalf("read email token: %v", err)
	}
	if kind != "verify_email" {
		t.Fatalf("token kind = %q, want verify_email", kind)
	}
	if usedAt != nil {
		t.Fatal("new token is already used")
	}
	if tokenHash == code {
		t.Fatal("raw verification token was stored")
	}
	sum := sha256.Sum256([]byte(code))
	if tokenHash != hex.EncodeToString(sum[:]) {
		t.Fatal("stored token is not the SHA-256 hash of the delivered token")
	}
	wantExpiry := baseTime.Add(account.VerificationTokenTTL).Format("2006-01-02T15:04:05.000Z")
	if expiresAt != wantExpiry {
		t.Fatalf("expires_at = %q, want %q", expiresAt, wantExpiry)
	}
	if createdAt != baseTime.Format("2006-01-02T15:04:05.000Z") {
		t.Fatalf("created_at = %q, want fake clock time", createdAt)
	}
}

func TestRegisterDoesNotDiscloseWhetherEmailExists(t *testing.T) {
	f := newFixture(t)

	first := f.register(t, "player@example.com", "correct horse battery staple", "203.0.113.10")
	second := f.register(t, "PLAYER@example.com", "a completely different password", "203.0.113.11")

	if first != second {
		t.Fatalf("registration results differ: new=%+v existing=%+v", first, second)
	}
	if got := accountCount(t, f.db); got != 1 {
		t.Fatalf("account count = %d, want 1 for a case-insensitive duplicate", got)
	}

	var storedHash string
	if err := f.db.QueryRow(`SELECT password_hash FROM accounts`).Scan(&storedHash); err != nil {
		t.Fatalf("read password hash: %v", err)
	}
	if ok, _ := f.hasher.Verify(storedHash, "a completely different password"); ok {
		t.Fatal("a duplicate registration changed the account password")
	}
	if ok, _ := f.hasher.Verify(storedHash, "correct horse battery staple"); !ok {
		t.Fatal("the original password stopped verifying")
	}

	if got := len(f.mail.Messages()); got != 2 {
		t.Fatalf("sent messages = %d, want a verification attempt for both requests", got)
	}
}

func TestRegisterExistingVerifiedAccountSendsNoticeWithoutChangingPassword(t *testing.T) {
	f := newFixture(t)

	f.register(t, "player@example.com", "correct horse battery staple", "203.0.113.10")
	code := verificationCode(t, f.mail.Messages()[0])
	if err := f.service.Verify(context.Background(), code, "203.0.113.10"); err != nil {
		t.Fatalf("Verify() error = %v", err)
	}

	result := f.register(t, "player@example.com", "replacement password", "203.0.113.10")
	if result.Delivery != account.DeliverySent {
		t.Fatalf("delivery = %q, want sent", result.Delivery)
	}

	messages := f.mail.Messages()
	if len(messages) != 2 {
		t.Fatalf("sent messages = %d, want 2", len(messages))
	}
	if !strings.Contains(strings.ToLower(messages[1].Subject), "already") {
		t.Fatalf("second subject = %q, want an existing-account notice", messages[1].Subject)
	}

	var storedHash string
	if err := f.db.QueryRow(`SELECT password_hash FROM accounts`).Scan(&storedHash); err != nil {
		t.Fatalf("read password hash: %v", err)
	}
	if ok, _ := f.hasher.Verify(storedHash, "replacement password"); ok {
		t.Fatal("registration replaced the password of a verified account")
	}

	var unused int
	if err := f.db.QueryRow(
		`SELECT COUNT(*) FROM email_tokens WHERE used_at IS NULL`,
	).Scan(&unused); err != nil {
		t.Fatalf("count unused tokens: %v", err)
	}
	if unused != 0 {
		t.Fatalf("unused tokens = %d, want 0 for a verified account", unused)
	}
}

func TestRegisterRequiresConfiguredJoinCode(t *testing.T) {
	f := newFixture(t, func(options *account.Options) {
		options.RequireJoinCode = true
		options.JoinCode = joinCode
	})

	for _, code := range []string{"", "wrong-join-code"} {
		_, err := f.service.Register(context.Background(), account.RegisterRequest{
			Email:    "player@example.com",
			Password: "correct horse battery staple",
			JoinCode: code,
			ClientIP: "203.0.113.10",
		})
		if !errors.Is(err, account.ErrInvalidJoinCode) {
			t.Fatalf("Register(join code %q) error = %v, want ErrInvalidJoinCode", code, err)
		}
	}
	if got := accountCount(t, f.db); got != 0 {
		t.Fatalf("account count = %d after rejected join codes, want 0", got)
	}
	if got := len(f.mail.Messages()); got != 0 {
		t.Fatalf("messages = %d after rejected join codes, want 0", got)
	}

	_, err := f.service.Register(context.Background(), account.RegisterRequest{
		Email:    "player@example.com",
		Password: "correct horse battery staple",
		JoinCode: joinCode,
		ClientIP: "203.0.113.10",
	})
	if err != nil {
		t.Fatalf("Register(correct join code) error = %v", err)
	}
}

func TestOfflineRegistrationMayOmitTheJoinCode(t *testing.T) {
	f := newFixture(t, func(options *account.Options) {
		options.RequireJoinCode = false
		options.JoinCode = ""
	})

	f.register(t, "local@example.com", "correct horse battery staple", "127.0.0.1")
	if got := accountCount(t, f.db); got != 1 {
		t.Fatalf("account count = %d, want 1", got)
	}
}

func TestRegisterValidatesEmailAndPassword(t *testing.T) {
	f := newFixture(t)

	cases := []struct {
		name     string
		email    string
		password string
	}{
		{"short password", "player@example.com", "1234567"},
		{"long password", "player@example.com", strings.Repeat("a", 257)},
		{"invalid email", "not-an-email", "correct horse battery staple"},
		{"empty email", "", "correct horse battery staple"},
		{"email with spaces", "player @example.com", "correct horse battery staple"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := f.service.Register(context.Background(), account.RegisterRequest{
				Email:    tc.email,
				Password: tc.password,
				ClientIP: "203.0.113.10",
			})
			if err == nil {
				t.Fatal("Register() accepted invalid input")
			}
		})
	}
	if got := accountCount(t, f.db); got != 0 {
		t.Fatalf("account count = %d, want 0", got)
	}

	f.register(t, "player@example.com", strings.Repeat("a", 256), "203.0.113.11")
}

func TestVerifyConsumesTokenOnceAndMarksAccountVerified(t *testing.T) {
	f := newFixture(t)
	f.register(t, "player@example.com", "correct horse battery staple", "203.0.113.10")
	code := verificationCode(t, f.mail.Messages()[0])

	if err := f.service.Verify(context.Background(), code, "203.0.113.10"); err != nil {
		t.Fatalf("Verify() error = %v", err)
	}

	var verifiedAt *string
	if err := f.db.QueryRow(`SELECT email_verified_at FROM accounts`).Scan(&verifiedAt); err != nil {
		t.Fatalf("read email_verified_at: %v", err)
	}
	if verifiedAt == nil || *verifiedAt != baseTime.Format("2006-01-02T15:04:05.000Z") {
		t.Fatalf("email_verified_at = %v, want fake clock time", verifiedAt)
	}

	var usedAt *string
	if err := f.db.QueryRow(`SELECT used_at FROM email_tokens`).Scan(&usedAt); err != nil {
		t.Fatalf("read used_at: %v", err)
	}
	if usedAt == nil {
		t.Fatal("verification token was not marked used")
	}

	if err := f.service.Verify(context.Background(), code, "203.0.113.10"); !errors.Is(err, account.ErrInvalidToken) {
		t.Fatalf("second Verify() error = %v, want ErrInvalidToken", err)
	}
}

func TestVerifyRejectsExpiredToken(t *testing.T) {
	f := newFixture(t)
	f.register(t, "player@example.com", "correct horse battery staple", "203.0.113.10")
	code := verificationCode(t, f.mail.Messages()[0])

	f.clock.Advance(account.VerificationTokenTTL + time.Second)
	if err := f.service.Verify(context.Background(), code, "203.0.113.10"); !errors.Is(err, account.ErrInvalidToken) {
		t.Fatalf("Verify(expired) error = %v, want ErrInvalidToken", err)
	}

	var verifiedAt *string
	if err := f.db.QueryRow(`SELECT email_verified_at FROM accounts`).Scan(&verifiedAt); err != nil {
		t.Fatalf("read email_verified_at: %v", err)
	}
	if verifiedAt != nil {
		t.Fatal("expired token verified the account")
	}
}

func TestResendInvalidatesOlderTokensAndIssuesAFreshOne(t *testing.T) {
	f := newFixture(t)
	f.register(t, "player@example.com", "correct horse battery staple", "203.0.113.10")
	oldCode := verificationCode(t, f.mail.Messages()[0])

	result, err := f.service.Resend(context.Background(), account.ResendRequest{
		Email:    "PLAYER@example.com",
		ClientIP: "203.0.113.10",
	})
	if err != nil {
		t.Fatalf("Resend() error = %v", err)
	}
	if result.Delivery != account.DeliverySent {
		t.Fatalf("delivery = %q, want sent", result.Delivery)
	}

	messages := f.mail.Messages()
	if len(messages) != 2 {
		t.Fatalf("messages = %d, want 2", len(messages))
	}
	newCode := verificationCode(t, messages[1])
	if oldCode == newCode {
		t.Fatal("resend reused the old verification token")
	}

	if err := f.service.Verify(context.Background(), oldCode, "203.0.113.10"); !errors.Is(err, account.ErrInvalidToken) {
		t.Fatalf("Verify(oldCode) error = %v, want ErrInvalidToken", err)
	}
	if err := f.service.Verify(context.Background(), newCode, "203.0.113.10"); err != nil {
		t.Fatalf("Verify(newCode) error = %v", err)
	}
}

func TestResendDoesNotDiscloseRegistrationStatus(t *testing.T) {
	f := newFixture(t)
	f.register(t, "known@example.com", "correct horse battery staple", "203.0.113.10")

	known, err := f.service.Resend(context.Background(), account.ResendRequest{
		Email:    "known@example.com",
		ClientIP: "203.0.113.10",
	})
	if err != nil {
		t.Fatalf("Resend(known) error = %v", err)
	}
	unknown, err := f.service.Resend(context.Background(), account.ResendRequest{
		Email:    "unknown@example.com",
		ClientIP: "203.0.113.11",
	})
	if err != nil {
		t.Fatalf("Resend(unknown) error = %v", err)
	}
	if known != unknown {
		t.Fatalf("resend results differ: known=%+v unknown=%+v", known, unknown)
	}

	if got := len(f.mail.Messages()); got != 2 {
		t.Fatalf("messages = %d, want 2 (registration plus one resend)", got)
	}
}

func TestRegistrationIsRateLimitedPerIPAndEmail(t *testing.T) {
	f := newFixture(t)
	register := func(t *testing.T, address, clientIP string) error {
		_, err := f.service.Register(context.Background(), account.RegisterRequest{
			Email:    address,
			Password: "correct horse battery staple",
			ClientIP: clientIP,
		})
		return err
	}

	for i := 0; i < account.DefaultLimits().RegistrationPerEmail; i++ {
		if err := register(t, "player@example.com", "203.0.113.10"); err != nil {
			t.Fatalf("registration %d error = %v", i+1, err)
		}
	}
	err := register(t, "player@example.com", "203.0.113.99")
	var limitErr *account.RateLimitError
	if !errors.As(err, &limitErr) {
		t.Fatalf("per-email limit error = %v, want RateLimitError", err)
	}
	if !errors.Is(err, account.ErrRateLimited) {
		t.Fatalf("rate limit error does not wrap ErrRateLimited: %v", err)
	}
	if limitErr.RetryAfter <= 0 {
		t.Fatalf("retry after = %v, want positive", limitErr.RetryAfter)
	}

	// A different address from the same IP still has per-IP budget, but the
	// per-email counter is independent. Three attempts are already spent.
	for i := 0; i < account.DefaultLimits().RegistrationPerIP-account.DefaultLimits().RegistrationPerEmail; i++ {
		address := "other" + string(rune('a'+i)) + "@example.com"
		if err := register(t, address, "203.0.113.10"); err != nil {
			t.Fatalf("distinct registration %d error = %v", i+1, err)
		}
	}
	err = register(t, "another@example.com", "203.0.113.10")
	if !errors.Is(err, account.ErrRateLimited) {
		t.Fatalf("per-IP limit error = %v, want ErrRateLimited", err)
	}

	f.clock.Advance(account.DefaultLimits().RegistrationWindow)
	if err := register(t, "player@example.com", "203.0.113.10"); err != nil {
		t.Fatalf("registration after window error = %v", err)
	}
}

func TestVerificationIsRateLimitedPerIPAndAccount(t *testing.T) {
	f := newFixture(t)
	f.register(t, "player@example.com", "correct horse battery staple", "203.0.113.10")
	code := verificationCode(t, f.mail.Messages()[0])

	if err := f.service.Verify(context.Background(), code, "203.0.113.10"); err != nil {
		t.Fatalf("first Verify() error = %v", err)
	}
	for i := 0; i < account.DefaultLimits().VerificationPerAccount-1; i++ {
		_ = f.service.Verify(context.Background(), code, "203.0.113.10")
	}
	err := f.service.Verify(context.Background(), code, "203.0.113.10")
	if !errors.Is(err, account.ErrRateLimited) {
		t.Fatalf("per-account verification error = %v, want ErrRateLimited", err)
	}

	f.clock.Advance(account.DefaultLimits().VerificationWindow)

	for i := 0; i < account.DefaultLimits().VerificationPerIP; i++ {
		_ = f.service.Verify(context.Background(), "junk-token", "203.0.113.40")
	}
	err = f.service.Verify(context.Background(), "junk-token", "203.0.113.40")
	if !errors.Is(err, account.ErrRateLimited) {
		t.Fatalf("per-IP verification error = %v, want ErrRateLimited", err)
	}
}

func TestResendIsRateLimitedPerIPAndEmail(t *testing.T) {
	f := newFixture(t)
	f.register(t, "player@example.com", "correct horse battery staple", "203.0.113.10")

	resend := func(t *testing.T, address, clientIP string) error {
		_, err := f.service.Resend(context.Background(), account.ResendRequest{
			Email:    address,
			ClientIP: clientIP,
		})
		return err
	}

	for i := 0; i < account.DefaultLimits().ResendPerEmail; i++ {
		if err := resend(t, "player@example.com", "203.0.113.10"); err != nil {
			t.Fatalf("resend %d error = %v", i+1, err)
		}
	}
	if err := resend(t, "player@example.com", "203.0.113.99"); !errors.Is(err, account.ErrRateLimited) {
		t.Fatalf("per-email resend error = %v, want ErrRateLimited", err)
	}

	f.clock.Advance(account.DefaultLimits().ResendWindow)

	for i := 0; i < account.DefaultLimits().ResendPerIP; i++ {
		address := "other" + string(rune('a'+i)) + "@example.com"
		if err := resend(t, address, "203.0.113.20"); err != nil {
			t.Fatalf("distinct resend %d error = %v", i+1, err)
		}
	}
	if err := resend(t, "another@example.com", "203.0.113.20"); !errors.Is(err, account.ErrRateLimited) {
		t.Fatalf("per-IP resend error = %v, want ErrRateLimited", err)
	}
}

func TestSessionIssuanceRequiresAVerifiedEmail(t *testing.T) {
	f := newFixture(t)
	f.register(t, "player@example.com", "correct horse battery staple", "203.0.113.10")
	code := verificationCode(t, f.mail.Messages()[0])

	var accountID int64
	if err := f.db.QueryRow(`SELECT id FROM accounts`).Scan(&accountID); err != nil {
		t.Fatalf("read account id: %v", err)
	}

	if _, err := f.service.IssueSession(context.Background(), accountID); !errors.Is(err, account.ErrEmailUnverified) {
		t.Fatalf("IssueSession(unverified) error = %v, want ErrEmailUnverified", err)
	}

	// The schema alone cannot stop a stray insert, so prove the gate rejects an
	// unverified account even when a session row exists.
	rawUnverified := "unverified-session-token-for-testing"
	sum := sha256.Sum256([]byte(rawUnverified))
	now := f.clock.Now().Format("2006-01-02T15:04:05.000Z")
	expires := f.clock.Now().Add(account.SessionTTL).Format("2006-01-02T15:04:05.000Z")
	if _, err := f.db.Exec(
		`INSERT INTO sessions (account_id, token_hash, created_at, expires_at) VALUES (?, ?, ?, ?)`,
		accountID, hex.EncodeToString(sum[:]), now, expires,
	); err != nil {
		t.Fatalf("insert unverified session: %v", err)
	}
	if _, err := f.service.Authenticate(context.Background(), rawUnverified); !errors.Is(err, account.ErrEmailUnverified) {
		t.Fatalf("Authenticate(unverified) error = %v, want ErrEmailUnverified", err)
	}
	// Retire the deliberately out-of-band row so the normal issuance path is
	// exercised next.
	if _, err := f.db.Exec(
		`UPDATE sessions SET revoked_at = ? WHERE token_hash = ?`,
		now, hex.EncodeToString(sum[:]),
	); err != nil {
		t.Fatalf("revoke unverified session: %v", err)
	}

	if err := f.service.Verify(context.Background(), code, "203.0.113.10"); err != nil {
		t.Fatalf("Verify() error = %v", err)
	}

	rawSession, err := f.service.IssueSession(context.Background(), accountID)
	if err != nil {
		t.Fatalf("IssueSession(verified) error = %v", err)
	}
	principal, err := f.service.Authenticate(context.Background(), rawSession)
	if err != nil {
		t.Fatalf("Authenticate() error = %v", err)
	}
	if principal.AccountID != accountID || principal.Email != "player@example.com" {
		t.Fatalf("principal = %+v", principal)
	}

	var stored string
	if err := f.db.QueryRow(`SELECT token_hash FROM sessions WHERE revoked_at IS NULL`).Scan(&stored); err != nil {
		t.Fatalf("read session token hash: %v", err)
	}
	if stored == rawSession {
		t.Fatal("raw session token was stored")
	}

	if _, err := f.service.IssueSession(context.Background(), accountID); !errors.Is(err, account.ErrSessionActive) {
		t.Fatalf("second IssueSession() error = %v, want ErrSessionActive", err)
	}

	f.clock.Advance(account.SessionTTL + time.Second)
	if _, err := f.service.Authenticate(context.Background(), rawSession); !errors.Is(err, account.ErrInvalidSession) {
		t.Fatalf("Authenticate(expired) error = %v, want ErrInvalidSession", err)
	}
}

func TestRegistrationReportsDelayedEmailButKeepsTheAccount(t *testing.T) {
	f := newFixture(t)
	deliveryErr := errors.New("smtp unavailable")
	f.mail.Fail(deliveryErr)

	result := f.register(t, "player@example.com", "correct horse battery staple", "203.0.113.10")
	if result.Delivery != account.DeliveryDelayed {
		t.Fatalf("delivery = %q, want %q", result.Delivery, account.DeliveryDelayed)
	}
	if got := accountCount(t, f.db); got != 1 {
		t.Fatalf("account count = %d, want 1", got)
	}

	f.mail.Fail(nil)
	resend, err := f.service.Resend(context.Background(), account.ResendRequest{
		Email:    "player@example.com",
		ClientIP: "203.0.113.10",
	})
	if err != nil {
		t.Fatalf("Resend() error = %v", err)
	}
	if resend.Delivery != account.DeliverySent {
		t.Fatalf("resend delivery = %q, want sent", resend.Delivery)
	}
	newCode := verificationCode(t, f.mail.Messages()[0])
	if err := f.service.Verify(context.Background(), newCode, "203.0.113.10"); err != nil {
		t.Fatalf("Verify() after delayed delivery error = %v", err)
	}
}

func TestRegisterAndResendRejectInvalidEmail(t *testing.T) {
	f := newFixture(t)
	if _, err := f.service.Register(context.Background(), account.RegisterRequest{
		Email:    "invalid",
		Password: "correct horse battery staple",
		ClientIP: "203.0.113.10",
	}); !errors.Is(err, account.ErrInvalidEmail) {
		t.Fatalf("Register(invalid email) error = %v, want ErrInvalidEmail", err)
	}
	if _, err := f.service.Resend(context.Background(), account.ResendRequest{
		Email:    "invalid",
		ClientIP: "203.0.113.10",
	}); !errors.Is(err, account.ErrInvalidEmail) {
		t.Fatalf("Resend(invalid email) error = %v, want ErrInvalidEmail", err)
	}
}

func TestVerificationMessageIncludesClickableLink(t *testing.T) {
	f := newFixture(t, func(options *account.Options) {
		options.PublicURL = "https://portal.example.test/"
	})

	f.register(t, "player@example.com", "correct horse battery staple", "203.0.113.10")
	if len(f.mail.Messages()) != 1 {
		t.Fatalf("verification messages = %d, want 1", len(f.mail.Messages()))
	}
	message := f.mail.Messages()[0]
	code := verificationCode(t, message)
	want := "https://portal.example.test/verify?token=" + code
	if !strings.Contains(message.Text, want) {
		t.Fatalf("verification message has no link %q:\n%s", want, message.Text)
	}
}

func TestVerificationMessageOmitsLinkWithoutPublicURL(t *testing.T) {
	f := newFixture(t)

	f.register(t, "player@example.com", "correct horse battery staple", "203.0.113.10")
	message := f.mail.Messages()[0]
	if strings.Contains(message.Text, "/verify?token=") {
		t.Fatalf("verification message has an unexpected link:\n%s", message.Text)
	}
	if code := verificationCode(t, message); code == "" {
		t.Fatalf("verification message has no code:\n%s", message.Text)
	}
}

func TestNewRejectsInvalidPublicURL(t *testing.T) {
	for _, value := range []string{
		"portal.example.test",
		"ftp://portal.example.test",
		"https://portal.example.test/base",
		"https://portal.example.test/?x=1",
	} {
		value := value
		t.Run(value, func(t *testing.T) {
			newFixtureRejectingOptions(t, func(options *account.Options) {
				options.PublicURL = value
			})
		})
	}
}

func newFixtureRejectingOptions(t *testing.T, mutate func(*account.Options)) {
	t.Helper()

	db, err := database.Open(context.Background(), filepath.Join(t.TempDir(), "auth.db"))
	if err != nil {
		t.Fatalf("database.Open() error = %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if _, err := db.Migrate(context.Background()); err != nil {
		t.Fatalf("Migrate() error = %v", err)
	}
	options := account.Options{
		DB:       db,
		Mail:     email.NewFake(),
		Clock:    clock.NewFake(baseTime),
		JoinCode: joinCode,
	}
	mutate(&options)
	if _, err := account.New(options); err == nil {
		t.Fatal("account.New() error = nil, want invalid public URL error")
	}
}
