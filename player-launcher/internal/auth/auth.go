// Package auth is the player launcher's client for the auth/portal account API.
//
// The client sends passwords only in the request body over the configured
// auth URL, never in a query string or URL. It does not follow redirects, which
// prevents credentials from being replayed to a different host, and it returns
// typed errors so the CLI can distinguish validation, join-code, rate-limit, and
// transport failures. Request and response bodies are never logged here.
package auth

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const (
	requestTimeout = 15 * time.Second
	maxBodyBytes   = 64 << 10
)

// Delivery reports the state of the transactional email.
type Delivery string

const (
	// DeliverySent means the service handed the message to its provider.
	DeliverySent Delivery = "sent"
	// DeliveryDelayed means the account operation succeeded but email could
	// not be sent yet.
	DeliveryDelayed Delivery = "delayed"
)

// RegisterRequest is one registration call.
type RegisterRequest struct {
	Email    string
	Password string
	JoinCode string
}

// Result is the accepted response for registration and resend.
type Result struct {
	Status   string
	Delivery Delivery
	Message  string
}

// Delayed reports whether the account operation succeeded but email delivery
// is delayed.
func (r Result) Delayed() bool {
	return r.Delivery == DeliveryDelayed
}

// VerifyResult is the successful response for token verification.
type VerifyResult struct {
	Status  string
	Message string
}

// APIError is a non-2xx response. Status is the service's stable status string
// such as "rejected" or "rate_limited".
type APIError struct {
	StatusCode int
	Status     string
	Message    string
	// RetryAfter is the server's advised wait for a rate-limited response.
	RetryAfter time.Duration
}

// Error implements error.
func (e *APIError) Error() string {
	message := strings.TrimSpace(e.Message)
	if message == "" {
		message = http.StatusText(e.StatusCode)
	}
	return fmt.Sprintf("server returned %d: %s", e.StatusCode, message)
}

// Client calls the auth/portal account endpoints.
type Client struct {
	baseURL string
	http    *http.Client
}

// New validates the base URL and returns a client. HTTP is allowed because the
// offline service is loopback-only; online deployments pass an HTTPS URL.
func New(baseURL string) (*Client, error) {
	trimmed := strings.TrimRight(strings.TrimSpace(baseURL), "/")
	if trimmed == "" {
		return nil, errors.New("auth URL is required")
	}
	parsed, err := url.Parse(trimmed)
	if err != nil {
		return nil, fmt.Errorf("invalid auth URL: %w", err)
	}
	if parsed.Scheme != "http" && parsed.Scheme != "https" {
		return nil, fmt.Errorf("invalid auth URL %q: want http or https", baseURL)
	}
	if parsed.Host == "" {
		return nil, fmt.Errorf("invalid auth URL %q: missing host", baseURL)
	}
	if parsed.User != nil {
		return nil, errors.New("invalid auth URL: credentials are not allowed in the URL")
	}
	if parsed.RawQuery != "" || parsed.Fragment != "" {
		return nil, errors.New("invalid auth URL: query strings and fragments are not supported")
	}

	return &Client{
		baseURL: trimmed,
		http: &http.Client{
			Timeout: requestTimeout,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
	}, nil
}

// Register asks the service to create or re-send verification for an address.
func (c *Client) Register(ctx context.Context, request RegisterRequest) (Result, error) {
	payload := struct {
		Email    string `json:"email"`
		Password string `json:"password"`
		JoinCode string `json:"join_code,omitempty"`
	}{
		Email:    request.Email,
		Password: request.Password,
		JoinCode: request.JoinCode,
	}

	var result Result
	wire := struct {
		Status   string `json:"status"`
		Delivery string `json:"delivery"`
		Message  string `json:"message"`
	}{}
	if err := c.post(ctx, "/api/v1/register", payload, &wire); err != nil {
		return Result{}, err
	}
	result.Status = wire.Status
	result.Delivery = Delivery(wire.Delivery)
	result.Message = wire.Message
	return result, nil
}

// Verify consumes a verification token.
func (c *Client) Verify(ctx context.Context, token string) (VerifyResult, error) {
	var result VerifyResult
	wire := struct {
		Status  string `json:"status"`
		Message string `json:"message"`
	}{}
	if err := c.post(ctx, "/api/v1/verify", struct {
		Token string `json:"token"`
	}{Token: token}, &wire); err != nil {
		return VerifyResult{}, err
	}
	result.Status = wire.Status
	result.Message = wire.Message
	return result, nil
}

// Resend asks for a fresh verification email.
func (c *Client) Resend(ctx context.Context, emailAddress string) (Result, error) {
	var result Result
	wire := struct {
		Status   string `json:"status"`
		Delivery string `json:"delivery"`
		Message  string `json:"message"`
	}{}
	if err := c.post(ctx, "/api/v1/resend", struct {
		Email string `json:"email"`
	}{Email: emailAddress}, &wire); err != nil {
		return Result{}, err
	}
	result.Status = wire.Status
	result.Delivery = Delivery(wire.Delivery)
	result.Message = wire.Message
	return result, nil
}

func (c *Client) post(ctx context.Context, path string, payload, destination any) error {
	encoded, err := json.Marshal(payload)
	if err != nil {
		return fmt.Errorf("encode auth request: %w", err)
	}

	request, err := http.NewRequestWithContext(ctx, http.MethodPost, c.baseURL+path, bytes.NewReader(encoded))
	if err != nil {
		return fmt.Errorf("build auth request: %w", err)
	}
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Accept", "application/json")

	response, err := c.http.Do(request)
	if err != nil {
		return fmt.Errorf("auth service request failed: %w", err)
	}
	defer response.Body.Close()

	body, err := io.ReadAll(io.LimitReader(response.Body, maxBodyBytes))
	if err != nil {
		return fmt.Errorf("read auth response: %w", err)
	}

	if response.StatusCode < 200 || response.StatusCode > 299 {
		var wire struct {
			Status string `json:"status"`
			Error  string `json:"error"`
		}
		_ = json.Unmarshal(body, &wire)
		var retryAfter time.Duration
		if seconds, err := strconv.Atoi(response.Header.Get("Retry-After")); err == nil && seconds > 0 {
			retryAfter = time.Duration(seconds) * time.Second
		}
		return &APIError{
			StatusCode: response.StatusCode,
			Status:     wire.Status,
			Message:    wire.Error,
			RetryAfter: retryAfter,
		}
	}

	if err := json.Unmarshal(body, destination); err != nil {
		return fmt.Errorf("decode auth response: %w", err)
	}
	return nil
}
