package app

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func runCLI(t *testing.T, stdin string, args ...string) (int, string, string) {
	t.Helper()
	var stdout, stderr bytes.Buffer
	code := MainWithIO(nil, args, strings.NewReader(stdin), &stdout, &stderr)
	return code, stdout.String(), stderr.String()
}

func TestRegisterCommandReportsSuccessWithoutLeakingSecrets(t *testing.T) {
	var received map[string]string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/register" {
			t.Errorf("path = %q", r.URL.Path)
		}
		if err := json.NewDecoder(r.Body).Decode(&received); err != nil {
			t.Errorf("decode: %v", err)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"status":"accepted","delivery":"sent","message":"check mail"}`)
	}))
	t.Cleanup(server.Close)

	password := "correct horse battery staple"
	code, stdout, stderr := runCLI(t, password+"\n",
		"register",
		"--auth-url", server.URL,
		"--email", "player@example.com",
		"--join-code", "correct-horse-join",
	)
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout, stderr)
	}
	if !strings.Contains(stdout, "Registration accepted") || !strings.Contains(stdout, "sent") {
		t.Fatalf("stdout = %q", stdout)
	}
	if received["email"] != "player@example.com" ||
		received["password"] != password ||
		received["join_code"] != "correct-horse-join" {
		t.Fatalf("request body = %v", received)
	}
	combined := stdout + stderr
	if strings.Contains(combined, password) || strings.Contains(combined, "correct-horse-join") {
		t.Fatalf("CLI output leaks a password or join code:\n%s", combined)
	}
	if strings.Contains(combined, "token=") || strings.Contains(combined, "password=") {
		t.Fatalf("CLI output contains credential-shaped text:\n%s", combined)
	}
}

func TestRegisterCommandReportsDelayedEmail(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"status":"accepted","delivery":"delayed","message":"try later"}`)
	}))
	t.Cleanup(server.Close)

	code, stdout, stderr := runCLI(t, "correct horse battery staple\n",
		"register", "--auth-url", server.URL, "--email", "player@example.com")
	if code != ExitOK {
		t.Fatalf("exit = %d, stderr = %s", code, stderr)
	}
	if !strings.Contains(stdout, "delayed") {
		t.Fatalf("stdout = %q, want a delayed-email state", stdout)
	}
	if !strings.Contains(stdout, "player-launcher resend") {
		t.Fatalf("stdout = %q, want a resend hint", stdout)
	}
}

func TestRegisterCommandReportsFailure(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusForbidden)
		_, _ = io.WriteString(w, `{"status":"rejected","error":"invalid join code"}`)
	}))
	t.Cleanup(server.Close)

	code, stdout, stderr := runCLI(t, "correct horse battery staple\n",
		"register", "--auth-url", server.URL, "--email", "player@example.com")
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if strings.Contains(stdout, "Registration accepted") {
		t.Fatalf("stdout reports success on failure: %q", stdout)
	}
	if !strings.Contains(stderr, "Registration failed") || !strings.Contains(stderr, "invalid join code") {
		t.Fatalf("stderr = %q", stderr)
	}
}

func TestRegisterCommandReportsRateLimit(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Retry-After", "60")
		w.WriteHeader(http.StatusTooManyRequests)
		_, _ = io.WriteString(w, `{"status":"rate_limited","error":"too many attempts; try again later"}`)
	}))
	t.Cleanup(server.Close)

	code, _, stderr := runCLI(t, "correct horse battery staple\n",
		"register", "--auth-url", server.URL, "--email", "player@example.com")
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if !strings.Contains(stderr, "rate limited") || !strings.Contains(stderr, "try again in 1m") {
		t.Fatalf("stderr = %q", stderr)
	}
}

func TestVerifyCommand(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]string
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Errorf("decode: %v", err)
		}
		if body["token"] != "verification-token" {
			t.Errorf("token = %q", body["token"])
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"status":"verified","message":"done"}`)
	}))
	t.Cleanup(server.Close)

	code, stdout, stderr := runCLI(t, "",
		"verify", "--auth-url", server.URL, "--token", "verification-token")
	if code != ExitOK {
		t.Fatalf("exit = %d, stderr = %s", code, stderr)
	}
	if !strings.Contains(stdout, "Email verified") {
		t.Fatalf("stdout = %q", stdout)
	}
}

func TestVerifyCommandReportsFailure(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusBadRequest)
		_, _ = io.WriteString(w, `{"status":"rejected","error":"verification code is invalid or expired"}`)
	}))
	t.Cleanup(server.Close)

	code, _, stderr := runCLI(t, "",
		"verify", "--auth-url", server.URL, "--token", "bad-token")
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if !strings.Contains(stderr, "Verification failed") || !strings.Contains(stderr, "invalid or expired") {
		t.Fatalf("stderr = %q", stderr)
	}
}

func TestResendCommandReportsSuccessAndDelayed(t *testing.T) {
	delayed := false
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]string
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Errorf("decode: %v", err)
		}
		if body["email"] != "player@example.com" {
			t.Errorf("email = %q", body["email"])
		}
		w.Header().Set("Content-Type", "application/json")
		if delayed {
			_, _ = io.WriteString(w, `{"status":"accepted","delivery":"delayed","message":"try later"}`)
			return
		}
		_, _ = io.WriteString(w, `{"status":"accepted","delivery":"sent","message":"sent"}`)
	}))
	t.Cleanup(server.Close)

	code, stdout, stderr := runCLI(t, "",
		"resend", "--auth-url", server.URL, "--email", "player@example.com")
	if code != ExitOK {
		t.Fatalf("exit = %d, stderr = %s", code, stderr)
	}
	if !strings.Contains(stdout, "Resend accepted") {
		t.Fatalf("stdout = %q", stdout)
	}

	delayed = true
	code, stdout, stderr = runCLI(t, "",
		"resend", "--auth-url", server.URL, "--email", "player@example.com")
	if code != ExitOK {
		t.Fatalf("delayed exit = %d, stderr = %s", code, stderr)
	}
	if !strings.Contains(stdout, "delayed") {
		t.Fatalf("delayed stdout = %q", stdout)
	}
}

func TestAuthCommandsValidateInputBeforeCallingTheService(t *testing.T) {
	calls := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		w.WriteHeader(http.StatusAccepted)
	}))
	t.Cleanup(server.Close)

	cases := [][]string{
		{"register", "--auth-url", server.URL, "--email", "player@example.com"}, // no password
		{"register", "--auth-url", server.URL, "--email", ""},                   // no email
		{"register", "--auth-url", "not-a-url", "--email", "player@example.com"},
		{"verify", "--auth-url", server.URL},
		{"resend", "--auth-url", server.URL},
		{"login", "--auth-url", server.URL, "--email", "player@example.com"}, // no password on stdin
		{"login", "--auth-url", server.URL, "--email", ""},                   // no email
		{"login", "--auth-url", server.URL, "--email", "player@example.com", "--password", "not-accepted"},
	}
	for _, args := range cases {
		code, _, _ := runCLI(t, "\n", args...)
		if code != ExitUsage {
			t.Errorf("%v exit = %d, want %d", args, code, ExitUsage)
		}
	}
	if calls != 0 {
		t.Fatalf("service calls = %d, want 0", calls)
	}
}
