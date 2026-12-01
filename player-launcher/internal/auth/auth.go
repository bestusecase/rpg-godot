// Package auth is the player launcher's client for the auth/portal account API.
//
// The client sends passwords only in the request body over the configured
// auth URL, never in a query string or URL. Session and game tokens use the
// Authorization header. It does not follow redirects, which prevents credentials
// from being replayed to a different host, and it returns typed errors so the
// CLI can distinguish validation, join-code, rate-limit, already-online, and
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

// PasswordResetResult is the generic response to a reset request. It
// deliberately carries no account-existence flag.
type PasswordResetResult struct {
	Status  string
	Message string
}

// PasswordResetCompleteResult is the successful response to completing a reset.
type PasswordResetCompleteResult struct {
	Status  string
	Message string
}

// LoginRequest is one login call. The password is carried only in the JSON
// request body.
type LoginRequest struct {
	Email    string
	Password string
}

// LoginResult is a freshly created session.
type LoginResult struct {
	Token     string
	ExpiresAt time.Time
	AccountID int64
	Email     string
}

// SessionInfo is a validated session and its absolute expiry.
type SessionInfo struct {
	AccountID int64
	Email     string
	SessionID int64
	ExpiresAt time.Time
}

// GameToken is a short-lived, single-use game handoff token.
type GameToken struct {
	Token     string
	ExpiresAt time.Time
}

// Character is one living character in the account roster.
type Character struct {
	ID        int64
	Name      string
	BodyColor string
	CreatedAt time.Time
}

// CharacterList is an account's roster and saved selection.
type CharacterList struct {
	Characters []Character
	SelectedID int64
	Limit      int
}

// CharacterDeleteResult is the successful response to a deletion.
type CharacterDeleteResult struct {
	Name       string
	SelectedID int64
	Message    string
}

// DeadCharacter is one public dead-archive record. The archive exposes only a
// display name and death time.
type DeadCharacter struct {
	Name   string
	DiedAt time.Time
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

// RequestPasswordReset asks the service to send a reset code to the address.
// The response is generic whether or not the address is registered.
func (c *Client) RequestPasswordReset(ctx context.Context, emailAddress string) (PasswordResetResult, error) {
	var result PasswordResetResult
	wire := struct {
		Status  string `json:"status"`
		Message string `json:"message"`
	}{}
	if err := c.post(ctx, "/api/v1/reset-request", struct {
		Email string `json:"email"`
	}{Email: emailAddress}, &wire); err != nil {
		return PasswordResetResult{}, err
	}
	result.Status = wire.Status
	result.Message = wire.Message
	return result, nil
}

// CompletePasswordReset consumes a reset code and sets a new password. The
// password travels only in the request body.
func (c *Client) CompletePasswordReset(ctx context.Context, token, plaintext string) (PasswordResetCompleteResult, error) {
	var result PasswordResetCompleteResult
	wire := struct {
		Status  string `json:"status"`
		Message string `json:"message"`
	}{}
	if err := c.post(ctx, "/api/v1/reset-complete", struct {
		Token    string `json:"token"`
		Password string `json:"password"`
	}{Token: token, Password: plaintext}, &wire); err != nil {
		return PasswordResetCompleteResult{}, err
	}
	result.Status = wire.Status
	result.Message = wire.Message
	return result, nil
}

// Login verifies credentials and stores the resulting session in the launcher.
func (c *Client) Login(ctx context.Context, request LoginRequest) (LoginResult, error) {
	var wire struct {
		Status    string `json:"status"`
		Token     string `json:"token"`
		ExpiresAt string `json:"expires_at"`
		AccountID int64  `json:"account_id"`
		Email     string `json:"email"`
	}
	if err := c.post(ctx, "/api/v1/login", struct {
		Email    string `json:"email"`
		Password string `json:"password"`
	}{Email: request.Email, Password: request.Password}, &wire); err != nil {
		return LoginResult{}, err
	}
	if strings.TrimSpace(wire.Token) == "" {
		return LoginResult{}, errors.New("login response is missing the session token")
	}
	expiresAt, err := parseTimestamp(wire.ExpiresAt)
	if err != nil {
		return LoginResult{}, fmt.Errorf("decode login expiry: %w", err)
	}
	return LoginResult{
		Token:     wire.Token,
		ExpiresAt: expiresAt,
		AccountID: wire.AccountID,
		Email:     wire.Email,
	}, nil
}

// Logout revokes the session token. The service treats unknown tokens as a
// successful no-op.
func (c *Client) Logout(ctx context.Context, token string) error {
	return c.postAuthed(ctx, "/api/v1/logout", token, struct{}{}, &struct{}{})
}

// Session validates the saved session and returns its principal and expiry.
func (c *Client) Session(ctx context.Context, token string) (SessionInfo, error) {
	var wire struct {
		Status    string `json:"status"`
		AccountID int64  `json:"account_id"`
		Email     string `json:"email"`
		SessionID int64  `json:"session_id"`
		ExpiresAt string `json:"expires_at"`
	}
	if err := c.postAuthed(ctx, "/api/v1/session", token, struct{}{}, &wire); err != nil {
		return SessionInfo{}, err
	}
	expiresAt, err := parseTimestamp(wire.ExpiresAt)
	if err != nil {
		return SessionInfo{}, fmt.Errorf("decode session expiry: %w", err)
	}
	return SessionInfo{
		AccountID: wire.AccountID,
		Email:     wire.Email,
		SessionID: wire.SessionID,
		ExpiresAt: expiresAt,
	}, nil
}

// GameToken exchanges a valid session for a short-lived, single-use handoff
// token. The caller writes it only to the private handoff descriptor.
func (c *Client) GameToken(ctx context.Context, token string) (GameToken, error) {
	var wire struct {
		Status    string `json:"status"`
		Token     string `json:"token"`
		ExpiresAt string `json:"expires_at"`
	}
	if err := c.postAuthed(ctx, "/api/v1/game-token", token, struct{}{}, &wire); err != nil {
		return GameToken{}, err
	}
	if strings.TrimSpace(wire.Token) == "" {
		return GameToken{}, errors.New("game token response is missing the token")
	}
	expiresAt, err := parseTimestamp(wire.ExpiresAt)
	if err != nil {
		return GameToken{}, fmt.Errorf("decode game token expiry: %w", err)
	}
	return GameToken{Token: wire.Token, ExpiresAt: expiresAt}, nil
}

// ListCharacters returns the account's living characters and saved selection.
func (c *Client) ListCharacters(ctx context.Context, token string) (CharacterList, error) {
	var wire struct {
		Status     string          `json:"status"`
		Characters []characterWire `json:"characters"`
		SelectedID int64           `json:"selected_id"`
		Limit      int             `json:"limit"`
	}
	if err := c.postAuthed(ctx, "/api/v1/characters/list", token, struct{}{}, &wire); err != nil {
		return CharacterList{}, err
	}
	list := CharacterList{
		Characters: make([]Character, 0, len(wire.Characters)),
		SelectedID: wire.SelectedID,
		Limit:      wire.Limit,
	}
	for _, item := range wire.Characters {
		character, err := item.decode()
		if err != nil {
			return CharacterList{}, err
		}
		list.Characters = append(list.Characters, character)
	}
	return list, nil
}

// Archive returns the public dead archive, newest death first. The endpoint
// needs no session because it exposes only names and death times.
func (c *Client) Archive(ctx context.Context) ([]DeadCharacter, error) {
	var wire struct {
		Status     string              `json:"status"`
		Characters []deadCharacterWire `json:"characters"`
		Limit      int                 `json:"limit"`
	}
	if err := c.post(ctx, "/api/v1/archive/list", struct{}{}, &wire); err != nil {
		return nil, err
	}
	archive := make([]DeadCharacter, 0, len(wire.Characters))
	for _, item := range wire.Characters {
		diedAt, err := parseTimestamp(item.DiedAt)
		if err != nil {
			return nil, fmt.Errorf("decode character death time: %w", err)
		}
		archive = append(archive, DeadCharacter{Name: item.Name, DiedAt: diedAt})
	}
	return archive, nil
}

// CreateCharacter adds a living character with the given display name and body
// colour. The service validates both values and returns a stable error status.
func (c *Client) CreateCharacter(ctx context.Context, token, name, bodyColor string) (Character, error) {
	var wire struct {
		Status    string        `json:"status"`
		Character characterWire `json:"character"`
	}
	if err := c.postAuthed(ctx, "/api/v1/characters/create", token, struct {
		Name      string `json:"name"`
		BodyColor string `json:"body_color"`
	}{Name: name, BodyColor: bodyColor}, &wire); err != nil {
		return Character{}, err
	}
	return wire.Character.decode()
}

// SelectCharacter saves the account's chosen character.
func (c *Client) SelectCharacter(ctx context.Context, token string, characterID int64) (Character, error) {
	var wire struct {
		Status    string        `json:"status"`
		Character characterWire `json:"character"`
	}
	if err := c.postAuthed(ctx, "/api/v1/characters/select", token, struct {
		CharacterID int64 `json:"character_id"`
	}{CharacterID: characterID}, &wire); err != nil {
		return Character{}, err
	}
	return wire.Character.decode()
}

// DeleteCharacter removes a living character after the caller types its name.
// The service checks the name again; a mismatch returns an APIError with the
// stable status "name_mismatch".
func (c *Client) DeleteCharacter(ctx context.Context, token string, characterID int64, typedName string) (CharacterDeleteResult, error) {
	var wire struct {
		Status     string `json:"status"`
		Name       string `json:"name"`
		SelectedID int64  `json:"selected_id"`
		Message    string `json:"message"`
	}
	if err := c.postAuthed(ctx, "/api/v1/characters/delete", token, struct {
		CharacterID int64  `json:"character_id"`
		Name        string `json:"name"`
	}{CharacterID: characterID, Name: typedName}, &wire); err != nil {
		return CharacterDeleteResult{}, err
	}
	return CharacterDeleteResult{
		Name:       wire.Name,
		SelectedID: wire.SelectedID,
		Message:    wire.Message,
	}, nil
}

type characterWire struct {
	ID        int64  `json:"id"`
	Name      string `json:"name"`
	BodyColor string `json:"body_color"`
	CreatedAt string `json:"created_at"`
}

type deadCharacterWire struct {
	Name   string `json:"name"`
	DiedAt string `json:"died_at"`
}

func (w characterWire) decode() (Character, error) {
	createdAt, err := parseTimestamp(w.CreatedAt)
	if err != nil {
		return Character{}, fmt.Errorf("decode character creation time: %w", err)
	}
	return Character{
		ID:        w.ID,
		Name:      w.Name,
		BodyColor: w.BodyColor,
		CreatedAt: createdAt,
	}, nil
}

func parseTimestamp(value string) (time.Time, error) {
	if parsed, err := time.Parse(time.RFC3339, value); err == nil {
		return parsed, nil
	}
	return time.Parse(time.RFC3339Nano, value)
}

func (c *Client) post(ctx context.Context, path string, payload, destination any) error {
	return c.doPost(ctx, "", path, payload, destination)
}

func (c *Client) postAuthed(ctx context.Context, path, token string, payload, destination any) error {
	return c.doPost(ctx, token, path, payload, destination)
}

func (c *Client) doPost(ctx context.Context, token, path string, payload, destination any) error {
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
	if token = strings.TrimSpace(token); token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}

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
