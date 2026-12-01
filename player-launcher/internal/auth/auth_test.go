package auth_test

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
)

func TestRegisterSendsCredentialsAndReportsDelivery(t *testing.T) {
	var received map[string]string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/api/v1/register" {
			t.Errorf("request = %s %s", r.Method, r.URL.Path)
		}
		if contentType := r.Header.Get("Content-Type"); contentType != "application/json" {
			t.Errorf("Content-Type = %q", contentType)
		}
		if err := json.NewDecoder(r.Body).Decode(&received); err != nil {
			t.Errorf("decode request: %v", err)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"status":"accepted","delivery":"sent","message":"check your mail"}`)
	}))
	t.Cleanup(server.Close)

	client, err := auth.New(server.URL)
	if err != nil {
		t.Fatalf("auth.New() error = %v", err)
	}
	result, err := client.Register(context.Background(), auth.RegisterRequest{
		Email:    "player@example.com",
		Password: "correct horse battery staple",
		JoinCode: "correct-horse-join",
	})
	if err != nil {
		t.Fatalf("Register() error = %v", err)
	}
	if result.Status != "accepted" || result.Delivery != auth.DeliverySent {
		t.Fatalf("result = %+v", result)
	}
	if result.Delayed() {
		t.Fatal("sent result reported delayed")
	}
	if received["email"] != "player@example.com" ||
		received["password"] != "correct horse battery staple" ||
		received["join_code"] != "correct-horse-join" {
		t.Fatalf("request body = %v", received)
	}
}

func TestRegisterReportsDelayedEmail(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"status":"accepted","delivery":"delayed","message":"try later"}`)
	}))
	t.Cleanup(server.Close)

	client, err := auth.New(server.URL)
	if err != nil {
		t.Fatalf("auth.New() error = %v", err)
	}
	result, err := client.Register(context.Background(), auth.RegisterRequest{
		Email:    "player@example.com",
		Password: "correct horse battery staple",
	})
	if err != nil {
		t.Fatalf("Register() error = %v", err)
	}
	if !result.Delayed() {
		t.Fatalf("result = %+v, want delayed", result)
	}
}

func TestVerifyAndResend(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/v1/verify":
			_, _ = io.WriteString(w, `{"status":"verified","message":"done"}`)
		case "/api/v1/resend":
			_, _ = io.WriteString(w, `{"status":"accepted","delivery":"sent","message":"sent"}`)
		default:
			t.Errorf("unexpected path %q", r.URL.Path)
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(server.Close)

	client, err := auth.New(server.URL)
	if err != nil {
		t.Fatalf("auth.New() error = %v", err)
	}

	verified, err := client.Verify(context.Background(), "verification-token")
	if err != nil {
		t.Fatalf("Verify() error = %v", err)
	}
	if verified.Status != "verified" {
		t.Fatalf("verify result = %+v", verified)
	}

	resend, err := client.Resend(context.Background(), "player@example.com")
	if err != nil {
		t.Fatalf("Resend() error = %v", err)
	}
	if resend.Delivery != auth.DeliverySent {
		t.Fatalf("resend result = %+v", resend)
	}
}

func TestAPIErrorsAreTypedAndReadable(t *testing.T) {
	cases := []struct {
		status     int
		body       string
		want       string
		retryAfter string
	}{
		{http.StatusBadRequest, `{"status":"rejected","error":"invalid email address"}`, "invalid email address", ""},
		{http.StatusForbidden, `{"status":"rejected","error":"invalid join code"}`, "invalid join code", ""},
		{http.StatusTooManyRequests, `{"status":"rate_limited","error":"too many attempts; try again later"}`, "too many attempts", "45"},
		{http.StatusInternalServerError, `not json`, "server returned 500", ""},
	}
	for _, tc := range cases {
		t.Run(http.StatusText(tc.status), func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if tc.retryAfter != "" {
					w.Header().Set("Retry-After", tc.retryAfter)
				}
				w.WriteHeader(tc.status)
				_, _ = io.WriteString(w, tc.body)
			}))
			t.Cleanup(server.Close)

			client, err := auth.New(server.URL)
			if err != nil {
				t.Fatalf("auth.New() error = %v", err)
			}
			_, err = client.Register(context.Background(), auth.RegisterRequest{
				Email:    "player@example.com",
				Password: "correct horse battery staple",
			})
			if err == nil {
				t.Fatal("Register() accepted an error response")
			}
			var apiErr *auth.APIError
			if !errors.As(err, &apiErr) {
				t.Fatalf("error = %T, want *auth.APIError", err)
			}
			if apiErr.StatusCode != tc.status {
				t.Fatalf("status = %d, want %d", apiErr.StatusCode, tc.status)
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("error = %q, want it to contain %q", err, tc.want)
			}
			if tc.retryAfter != "" && apiErr.RetryAfter != 45*time.Second {
				t.Fatalf("RetryAfter = %v, want 45s", apiErr.RetryAfter)
			}
		})
	}
}

func TestNewRejectsInvalidBaseURLs(t *testing.T) {
	for _, value := range []string{"", "localhost:8091", "ftp://example.com", "http://"} {
		if _, err := auth.New(value); err == nil {
			t.Errorf("auth.New(%q) was accepted", value)
		}
	}
}

func TestClientDoesNotFollowRedirectsWithCredentials(t *testing.T) {
	var redirected bool
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		redirected = true
	}))
	t.Cleanup(target.Close)

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, target.URL, http.StatusTemporaryRedirect)
	}))
	t.Cleanup(server.Close)

	client, err := auth.New(server.URL)
	if err != nil {
		t.Fatalf("auth.New() error = %v", err)
	}
	if _, err := client.Register(context.Background(), auth.RegisterRequest{
		Email:    "player@example.com",
		Password: "correct horse battery staple",
	}); err == nil {
		t.Fatal("Register() accepted a redirect response")
	}
	if redirected {
		t.Fatal("client followed a redirect and forwarded credentials")
	}
}
