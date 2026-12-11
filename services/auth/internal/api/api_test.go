package api_test

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/account"
	"github.com/bestusecase/rpg-godot/services/auth/internal/api"
	"github.com/bestusecase/rpg-godot/services/auth/internal/character"
	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
	"github.com/bestusecase/rpg-godot/services/auth/internal/email"
	"github.com/bestusecase/rpg-godot/services/auth/internal/gamesession"
	"github.com/bestusecase/rpg-godot/services/auth/internal/password"
	"github.com/bestusecase/rpg-godot/services/auth/internal/townstate"
)

var baseTime = time.Date(2026, time.March, 1, 10, 0, 0, 0, time.UTC)

type fixture struct {
	server  *httptest.Server
	db      *database.DB
	mail    *email.Fake
	clock   *clock.Fake
	service *account.Service
}

func newFixture(t *testing.T, mutate ...func(*account.Options)) *fixture {
	t.Helper()
	return newFixtureWithReporter(t, nil, mutate...)
}

// newTLSFixture runs the same handler stack behind a real TLS listener. The
// HTTP client returned by httptest trusts the generated certificate, so tests
// exercise the public HTTPS API without weakening verification.
func newTLSFixture(t *testing.T, mutate ...func(*account.Options)) *fixture {
	t.Helper()
	return newFixtureMode(t, nil, true, mutate...)
}

func newFixtureWithReporter(t *testing.T, reporter api.ErrorReporter, mutate ...func(*account.Options)) *fixture {
	t.Helper()
	return newFixtureMode(t, reporter, false, mutate...)
}

func newFixtureMode(t *testing.T, reporter api.ErrorReporter, useTLS bool, mutate ...func(*account.Options)) *fixture {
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
		JoinCode: "correct-horse-join",
	}
	for _, fn := range mutate {
		fn(&options)
	}
	service, err := account.New(options)
	if err != nil {
		t.Fatalf("account.New() error = %v", err)
	}

	characters, err := character.New(character.Options{DB: db, Clock: fakeClock})
	if err != nil {
		t.Fatalf("character.New() error = %v", err)
	}

	games, err := gamesession.New(gamesession.Options{DB: db, Clock: fakeClock})
	if err != nil {
		t.Fatalf("gamesession.New() error = %v", err)
	}

	towns, err := townstate.New(townstate.Options{DB: db, Clock: fakeClock})
	if err != nil {
		t.Fatalf("townstate.New() error = %v", err)
	}

	handler := api.New(service, characters, games, towns, fakeClock, nil, reporter)
	var server *httptest.Server
	if useTLS {
		server = httptest.NewTLSServer(handler)
	} else {
		server = httptest.NewServer(handler)
	}
	t.Cleanup(server.Close)
	return &fixture{server: server, db: db, mail: mail, clock: fakeClock, service: service}
}

type recordingReporter struct {
	operations []string
	errs       []error
}

func (r *recordingReporter) Report(_ context.Context, operation string, err error) {
	r.operations = append(r.operations, operation)
	r.errs = append(r.errs, err)
}

func (f *fixture) post(t *testing.T, path string, payload any, headers map[string]string) (int, http.Header, []byte) {
	t.Helper()

	var body io.Reader
	switch value := payload.(type) {
	case string:
		body = strings.NewReader(value)
	case nil:
		body = nil
	default:
		encoded, err := json.Marshal(value)
		if err != nil {
			t.Fatalf("marshal request: %v", err)
		}
		body = bytes.NewReader(encoded)
	}

	request, err := http.NewRequest(http.MethodPost, f.server.URL+path, body)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	request.Header.Set("Content-Type", "application/json")
	for key, value := range headers {
		request.Header.Set(key, value)
	}

	response, err := f.server.Client().Do(request)
	if err != nil {
		t.Fatalf("POST %s: %v", path, err)
	}
	defer response.Body.Close()
	responseBody, err := io.ReadAll(response.Body)
	if err != nil {
		t.Fatalf("read response: %v", err)
	}
	return response.StatusCode, response.Header, responseBody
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

func TestRegisterReturnsAcceptedAndSendsVerification(t *testing.T) {
	f := newFixture(t)

	status, headers, body := f.post(t, "/api/v1/register", map[string]string{
		"email":    " Player@Example.com ",
		"password": "correct horse battery staple",
	}, map[string]string{"X-Forwarded-For": "203.0.113.10"})
	if status != http.StatusAccepted {
		t.Fatalf("status = %d, want %d (body %s)", status, http.StatusAccepted, body)
	}
	if got := headers.Get("Cache-Control"); got != "no-store" {
		t.Fatalf("Cache-Control = %q, want no-store", got)
	}
	if got := headers.Get("Content-Type"); got != "application/json" {
		t.Fatalf("Content-Type = %q", got)
	}

	var decoded map[string]any
	if err := json.Unmarshal(body, &decoded); err != nil {
		t.Fatalf("decode response: %v", err)
	}
	if decoded["status"] != "accepted" || decoded["delivery"] != "sent" {
		t.Fatalf("response = %v", decoded)
	}
	if _, ok := decoded["account_id"]; ok {
		t.Fatal("response exposes an account id")
	}

	if got := accountCount(t, f.db); got != 1 {
		t.Fatalf("account count = %d, want 1", got)
	}
	if got := len(f.mail.Messages()); got != 1 {
		t.Fatalf("messages = %d, want 1", got)
	}
	if f.mail.Messages()[0].To != "player@example.com" {
		t.Fatalf("recipient = %q, want the normalized address", f.mail.Messages()[0].To)
	}
}

func TestRegisterResponseDoesNotDiscloseAnExistingEmail(t *testing.T) {
	f := newFixture(t)

	firstStatus, firstHeaders, firstBody := f.post(t, "/api/v1/register", map[string]string{
		"email":    "player@example.com",
		"password": "correct horse battery staple",
	}, map[string]string{"X-Forwarded-For": "203.0.113.10"})
	secondStatus, secondHeaders, secondBody := f.post(t, "/api/v1/register", map[string]string{
		"email":    "PLAYER@example.com",
		"password": "different password entirely",
	}, map[string]string{"X-Forwarded-For": "203.0.113.11"})

	if firstStatus != secondStatus {
		t.Fatalf("status differs: %d vs %d", firstStatus, secondStatus)
	}
	if !bytes.Equal(firstBody, secondBody) {
		t.Fatalf("body differs:\nfirst:  %s\nsecond: %s", firstBody, secondBody)
	}
	if firstHeaders.Get("Content-Type") != secondHeaders.Get("Content-Type") {
		t.Fatal("Content-Type differs")
	}
	if got := accountCount(t, f.db); got != 1 {
		t.Fatalf("account count = %d, want 1", got)
	}
}

func TestVerifyConsumesTheEmailedTokenOnce(t *testing.T) {
	f := newFixture(t)
	f.post(t, "/api/v1/register", map[string]string{
		"email":    "player@example.com",
		"password": "correct horse battery staple",
	}, nil)
	code := verificationCode(t, f.mail.Messages()[0])

	status, _, body := f.post(t, "/api/v1/verify", map[string]string{"token": code}, nil)
	if status != http.StatusOK {
		t.Fatalf("status = %d, want 200 (body %s)", status, body)
	}

	status, _, body = f.post(t, "/api/v1/verify", map[string]string{"token": code}, nil)
	if status != http.StatusBadRequest {
		t.Fatalf("replay status = %d, want 400 (body %s)", status, body)
	}
	if strings.Contains(strings.ToLower(string(body)), "already") {
		t.Fatalf("replay error discloses token state: %s", body)
	}
}

func TestRegisterRequiresTheJoinCodeOverHTTP(t *testing.T) {
	f := newFixture(t, func(options *account.Options) {
		options.RequireJoinCode = true
	})

	status, _, body := f.post(t, "/api/v1/register", map[string]string{
		"email":    "player@example.com",
		"password": "correct horse battery staple",
	}, nil)
	if status != http.StatusForbidden {
		t.Fatalf("missing join code status = %d, want 403 (body %s)", status, body)
	}
	if got := accountCount(t, f.db); got != 0 {
		t.Fatalf("account count = %d after rejected join code", got)
	}

	status, _, body = f.post(t, "/api/v1/register", map[string]string{
		"email":     "player@example.com",
		"password":  "correct horse battery staple",
		"join_code": "correct-horse-join",
	}, nil)
	if status != http.StatusAccepted {
		t.Fatalf("correct join code status = %d, want 202 (body %s)", status, body)
	}
}

func TestRegisterValidatesInputLengths(t *testing.T) {
	f := newFixture(t)

	status, _, body := f.post(t, "/api/v1/register", map[string]string{
		"email":    "player@example.com",
		"password": "1234567",
	}, nil)
	if status != http.StatusBadRequest {
		t.Fatalf("short password status = %d, want 400 (body %s)", status, body)
	}

	status, _, body = f.post(t, "/api/v1/register", map[string]string{
		"email":    "not-an-email",
		"password": "correct horse battery staple",
	}, nil)
	if status != http.StatusBadRequest {
		t.Fatalf("invalid email status = %d, want 400 (body %s)", status, body)
	}

	if got := accountCount(t, f.db); got != 0 {
		t.Fatalf("account count = %d, want 0", got)
	}
}

func TestMalformedJSONIsRejected(t *testing.T) {
	f := newFixture(t)
	for _, body := range []string{"", "{", `{"email": 42}`, `{"email":"a@b.com","password":"x"} trailing`} {
		status, _, response := f.post(t, "/api/v1/register", body, nil)
		if status != http.StatusBadRequest {
			t.Fatalf("payload %q status = %d, want 400 (body %s)", body, status, response)
		}
	}
}

func TestResendIsNonDisclosingAndEmailsOnlyKnownUnverifiedAccounts(t *testing.T) {
	f := newFixture(t)
	f.post(t, "/api/v1/register", map[string]string{
		"email":    "known@example.com",
		"password": "correct horse battery staple",
	}, nil)

	knownStatus, knownHeaders, knownBody := f.post(t, "/api/v1/resend", map[string]string{
		"email": "known@example.com",
	}, map[string]string{"X-Forwarded-For": "203.0.113.10"})
	if knownStatus != http.StatusAccepted {
		t.Fatalf("known resend status = %d (body %s)", knownStatus, knownBody)
	}

	unknownStatus, unknownHeaders, unknownBody := f.post(t, "/api/v1/resend", map[string]string{
		"email": "unknown@example.com",
	}, map[string]string{"X-Forwarded-For": "203.0.113.11"})
	if unknownStatus != knownStatus || !bytes.Equal(unknownBody, knownBody) {
		t.Fatalf("resend responses differ: known %d %s, unknown %d %s",
			knownStatus, knownBody, unknownStatus, unknownBody)
	}
	if unknownHeaders.Get("Content-Type") != knownHeaders.Get("Content-Type") {
		t.Fatal("resend Content-Type differs")
	}
	if got := len(f.mail.Messages()); got != 2 {
		t.Fatalf("messages = %d, want registration plus one resend", got)
	}
}

func TestRegisterReportsDelayedEmailWithoutFailingTheAccount(t *testing.T) {
	f := newFixture(t)
	f.mail.Fail(email.ErrNotConfigured)

	status, _, body := f.post(t, "/api/v1/register", map[string]string{
		"email":    "player@example.com",
		"password": "correct horse battery staple",
	}, nil)
	if status != http.StatusAccepted {
		t.Fatalf("status = %d, want 202 (body %s)", status, body)
	}
	var decoded struct {
		Delivery string `json:"delivery"`
	}
	if err := json.Unmarshal(body, &decoded); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if decoded.Delivery != "delayed" {
		t.Fatalf("delivery = %q, want delayed", decoded.Delivery)
	}
	if got := accountCount(t, f.db); got != 1 {
		t.Fatalf("account count = %d, want 1", got)
	}
}

func TestRegisterIsRateLimitedWithRetryAfter(t *testing.T) {
	f := newFixture(t)

	payload := map[string]string{
		"email":    "player@example.com",
		"password": "correct horse battery staple",
	}
	for i := 0; i < account.DefaultLimits().RegistrationPerEmail; i++ {
		status, _, body := f.post(t, "/api/v1/register", payload, nil)
		if status != http.StatusAccepted {
			t.Fatalf("request %d status = %d (body %s)", i+1, status, body)
		}
	}

	status, headers, body := f.post(t, "/api/v1/register", payload, nil)
	if status != http.StatusTooManyRequests {
		t.Fatalf("status = %d, want 429 (body %s)", status, body)
	}
	if headers.Get("Retry-After") == "" {
		t.Fatal("429 response has no Retry-After header")
	}
}

func TestRegisterRateLimitAppliesPerEmailAcrossIPs(t *testing.T) {
	f := newFixture(t)
	payload := map[string]string{
		"email":    "player@example.com",
		"password": "correct horse battery staple",
	}

	for i := 0; i < account.DefaultLimits().RegistrationPerEmail; i++ {
		status, _, _ := f.post(t, "/api/v1/register", payload, map[string]string{
			"X-Forwarded-For": "203.0.113.10",
		})
		if status != http.StatusAccepted {
			t.Fatalf("request %d status = %d", i+1, status)
		}
	}

	status, _, _ := f.post(t, "/api/v1/register", payload, map[string]string{
		"X-Forwarded-For": "203.0.113.11",
	})
	if status != http.StatusTooManyRequests {
		t.Fatalf("per-email limit from another IP = %d, want 429", status)
	}

	other := map[string]string{
		"email":    "other@example.com",
		"password": "correct horse battery staple",
	}
	status, _, _ = f.post(t, "/api/v1/register", other, map[string]string{
		"X-Forwarded-For": "203.0.113.11",
	})
	if status != http.StatusAccepted {
		t.Fatalf("different email from another IP = %d, want 202", status)
	}

	f.clock.Advance(account.DefaultLimits().RegistrationWindow)
	status, _, _ = f.post(t, "/api/v1/register", payload, map[string]string{
		"X-Forwarded-For": "203.0.113.10",
	})
	if status != http.StatusAccepted {
		t.Fatalf("request after window = %d, want 202", status)
	}
}

func TestRegisterPerIPLimitUsesTheForwardedAddress(t *testing.T) {
	f := newFixture(t)

	for i := 0; i < account.DefaultLimits().RegistrationPerIP; i++ {
		payload := map[string]string{
			"email":    "player" + string(rune('a'+i)) + "@example.com",
			"password": "correct horse battery staple",
		}
		status, _, body := f.post(t, "/api/v1/register", payload, map[string]string{
			"X-Forwarded-For": "203.0.113.50",
		})
		if status != http.StatusAccepted {
			t.Fatalf("request %d status = %d (body %s)", i+1, status, body)
		}
	}

	status, headers, body := f.post(t, "/api/v1/register", map[string]string{
		"email":    "another@example.com",
		"password": "correct horse battery staple",
	}, map[string]string{"X-Forwarded-For": "203.0.113.50"})
	if status != http.StatusTooManyRequests {
		t.Fatalf("per-IP status = %d, want 429 (body %s)", status, body)
	}
	if headers.Get("Retry-After") == "" {
		t.Fatal("429 response has no Retry-After header")
	}
}

func TestWrongMethodAndUnknownRoute(t *testing.T) {
	f := newFixture(t)

	request, err := http.NewRequest(http.MethodGet, f.server.URL+"/api/v1/register", nil)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	response, err := f.server.Client().Do(request)
	if err != nil {
		t.Fatalf("GET: %v", err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("GET register status = %d, want 405", response.StatusCode)
	}
	if allow := response.Header.Get("Allow"); allow != "POST" {
		t.Fatalf("Allow = %q, want POST", allow)
	}

	status, _, _ := f.post(t, "/api/v1/unknown", map[string]string{}, nil)
	if status != http.StatusNotFound {
		t.Fatalf("unknown route status = %d, want 404", status)
	}
}

func TestSessionGateIsUsableAfterVerificationAndRejectsUnverifiedAccounts(t *testing.T) {
	f := newFixture(t)
	f.post(t, "/api/v1/register", map[string]string{
		"email":    "player@example.com",
		"password": "correct horse battery staple",
	}, nil)
	code := verificationCode(t, f.mail.Messages()[0])

	var accountID int64
	if err := f.db.QueryRow(`SELECT id FROM accounts`).Scan(&accountID); err != nil {
		t.Fatalf("read account id: %v", err)
	}
	if _, err := f.service.IssueSession(context.Background(), accountID); err == nil {
		t.Fatal("session was issued before verification")
	}

	if status, _, body := f.post(t, "/api/v1/verify", map[string]string{"token": code}, nil); status != http.StatusOK {
		t.Fatalf("verify status = %d (body %s)", status, body)
	}

	token, err := f.service.IssueSession(context.Background(), accountID)
	if err != nil {
		t.Fatalf("IssueSession() after verification error = %v", err)
	}
	principal, err := f.service.Authenticate(context.Background(), token)
	if err != nil {
		t.Fatalf("Authenticate() error = %v", err)
	}
	if principal.AccountID != accountID {
		t.Fatalf("principal account = %d, want %d", principal.AccountID, accountID)
	}
}

func TestInternalHandlerFailureNotifiesReporter(t *testing.T) {
	reporter := &recordingReporter{}
	f := newFixtureWithReporter(t, reporter)
	if err := f.db.Close(); err != nil {
		t.Fatal(err)
	}

	status, _, body := f.post(t, "/api/v1/login", map[string]string{
		"email":    "player@example.com",
		"password": "password123",
	}, nil)
	if status != http.StatusInternalServerError {
		t.Fatalf("status = %d, body = %s", status, body)
	}
	if len(reporter.operations) != 1 || reporter.operations[0] != "login" {
		t.Fatalf("reporter operations = %v", reporter.operations)
	}
	if len(reporter.errs) != 1 || reporter.errs[0] == nil {
		t.Fatalf("reporter errors = %v", reporter.errs)
	}
}
