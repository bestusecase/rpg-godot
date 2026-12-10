package api_test

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/services/auth/internal/api"
)

func TestVerifyPageConsumesTheEmailedTokenOnce(t *testing.T) {
	f := newFixture(t)
	f.post(t, "/api/v1/register", map[string]string{
		"email":    "player@example.com",
		"password": "correct horse battery staple",
	}, nil)
	code := verificationCode(t, f.mail.Messages()[0])

	server := httptest.NewServer(api.VerifyPage(f.service, nil))
	t.Cleanup(server.Close)

	response := getPage(t, server.URL+"/verify?token="+code)
	body := readBody(t, response)
	if response.StatusCode != http.StatusOK {
		t.Fatalf("status = %d, want 200 (body %s)", response.StatusCode, body)
	}
	if !strings.Contains(body, "Email verified") {
		t.Fatalf("success page does not confirm verification: %s", body)
	}
	if got := response.Header.Get("Referrer-Policy"); got != "no-referrer" {
		t.Fatalf("Referrer-Policy = %q, want no-referrer", got)
	}
	if got := response.Header.Get("Cache-Control"); got != "no-store" {
		t.Fatalf("Cache-Control = %q, want no-store", got)
	}

	var verifiedAt *string
	if err := f.db.QueryRow(`SELECT email_verified_at FROM accounts`).Scan(&verifiedAt); err != nil {
		t.Fatalf("read account: %v", err)
	}
	if verifiedAt == nil || *verifiedAt == "" {
		t.Fatal("account is not marked verified")
	}

	response = getPage(t, server.URL+"/verify?token="+code)
	body = readBody(t, response)
	if response.StatusCode != http.StatusBadRequest {
		t.Fatalf("replay status = %d, want 400 (body %s)", response.StatusCode, body)
	}
	if !strings.Contains(body, "invalid, expired, or was already used") {
		t.Fatalf("replay page does not explain the failure: %s", body)
	}
}

func TestVerifyPageRejectsMissingTokenAndWrongMethod(t *testing.T) {
	f := newFixture(t)
	server := httptest.NewServer(api.VerifyPage(f.service, nil))
	t.Cleanup(server.Close)

	response := getPage(t, server.URL+"/verify")
	body := readBody(t, response)
	if response.StatusCode != http.StatusBadRequest {
		t.Fatalf("missing token status = %d, want 400 (body %s)", response.StatusCode, body)
	}
	if !strings.Contains(body, "missing its verification code") {
		t.Fatalf("missing token page is unclear: %s", body)
	}

	request, err := http.NewRequest(http.MethodPost, server.URL+"/verify?token=abc", nil)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	response, err = server.Client().Do(request)
	if err != nil {
		t.Fatalf("POST /verify: %v", err)
	}
	body = readBody(t, response)
	if response.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("POST status = %d, want 405 (body %s)", response.StatusCode, body)
	}
	if got := response.Header.Get("Allow"); got != "GET, HEAD" {
		t.Fatalf("Allow = %q, want GET, HEAD", got)
	}
}

func getPage(t *testing.T, url string) *http.Response {
	t.Helper()
	response, err := http.Get(url)
	if err != nil {
		t.Fatalf("GET %s: %v", url, err)
	}
	return response
}

func readBody(t *testing.T, response *http.Response) string {
	t.Helper()
	defer response.Body.Close()
	body, err := io.ReadAll(response.Body)
	if err != nil {
		t.Fatalf("read body: %v", err)
	}
	return string(body)
}
