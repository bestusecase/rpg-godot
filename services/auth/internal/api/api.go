// Package api exposes the public auth/portal account HTTP operations.
//
// Handlers are thin: they parse JSON, call account.Service, and map errors to
// stable status codes and generic messages. They never log request bodies,
// passwords, join codes, verification tokens, or email addresses.
package api

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"math"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/account"
	"github.com/bestusecase/rpg-godot/services/auth/internal/password"
)

const maxBodyBytes = 16 << 10

const (
	registerAcceptedMessage = "Registration accepted. If the address can be registered, a verification email is on its way."
	registerDelayedMessage  = "Registration accepted, but the verification email could not be sent yet. Try resend later."
	resendAcceptedMessage   = "If that address belongs to an unverified account, a verification email is on its way."
	resendDelayedMessage    = "The request was accepted, but email delivery is delayed. Try resend later."
	resetRequestMessage     = "If that address belongs to an account, a password-reset email is on its way."
)

type handler struct {
	service *account.Service
	logger  *slog.Logger
}

// New returns the account API mux. Mount it at /api/v1/ on the portal mux.
func New(service *account.Service, logger *slog.Logger) http.Handler {
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}
	h := &handler{service: service, logger: logger}

	mux := http.NewServeMux()
	mux.HandleFunc("/api/v1/register", h.register)
	mux.HandleFunc("/api/v1/verify", h.verify)
	mux.HandleFunc("/api/v1/resend", h.resend)
	mux.HandleFunc("/api/v1/reset-request", h.resetRequest)
	mux.HandleFunc("/api/v1/reset-complete", h.resetComplete)
	mux.HandleFunc("/api/v1/login", h.login)
	mux.HandleFunc("/api/v1/logout", h.logout)
	mux.HandleFunc("/api/v1/session", h.session)
	mux.HandleFunc("/api/v1/session/validate", h.session)
	mux.HandleFunc("/api/v1/game-token", h.issueGameToken)
	mux.HandleFunc("/api/v1/game-token/consume", h.consumeGameToken)
	return mux
}

type registerRequest struct {
	Email    string `json:"email"`
	Password string `json:"password"`
	JoinCode string `json:"join_code"`
}

type registerResponse struct {
	Status   string `json:"status"`
	Delivery string `json:"delivery"`
	Message  string `json:"message"`
}

type verifyRequest struct {
	Token string `json:"token"`
}

type verifyResponse struct {
	Status  string `json:"status"`
	Message string `json:"message"`
}

type resendRequest struct {
	Email string `json:"email"`
}

type resendResponse struct {
	Status   string `json:"status"`
	Delivery string `json:"delivery"`
	Message  string `json:"message"`
}

type resetRequest struct {
	Email string `json:"email"`
}

type resetRequestResponse struct {
	Status  string `json:"status"`
	Message string `json:"message"`
}

type resetCompleteRequest struct {
	Token    string `json:"token"`
	Password string `json:"password"`
}

type resetCompleteResponse struct {
	Status  string `json:"status"`
	Message string `json:"message"`
}

type loginRequest struct {
	Email    string `json:"email"`
	Password string `json:"password"`
}

type loginResponse struct {
	Status    string `json:"status"`
	Token     string `json:"token"`
	ExpiresAt string `json:"expires_at"`
	AccountID int64  `json:"account_id"`
	Email     string `json:"email"`
	SessionID int64  `json:"session_id"`
}

type logoutResponse struct {
	Status  string `json:"status"`
	Message string `json:"message"`
}

type sessionResponse struct {
	Status    string `json:"status"`
	AccountID int64  `json:"account_id"`
	Email     string `json:"email"`
	SessionID int64  `json:"session_id"`
	ExpiresAt string `json:"expires_at"`
}

type gameTokenResponse struct {
	Status    string `json:"status"`
	Token     string `json:"token"`
	ExpiresAt string `json:"expires_at"`
}

type gamePrincipalResponse struct {
	Status    string `json:"status"`
	AccountID int64  `json:"account_id"`
	Email     string `json:"email"`
	SessionID int64  `json:"session_id"`
}

type errorResponse struct {
	Status string `json:"status"`
	Error  string `json:"error"`
}

func (h *handler) register(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	var request registerRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	result, err := h.service.Register(r.Context(), account.RegisterRequest{
		Email:    request.Email,
		Password: request.Password,
		JoinCode: request.JoinCode,
		ClientIP: clientIP(r),
	})
	if err != nil {
		h.writeError(w, r, "register", err)
		return
	}

	message := registerAcceptedMessage
	if result.Delivery == account.DeliveryDelayed {
		message = registerDelayedMessage
	}
	writeJSON(w, http.StatusAccepted, registerResponse{
		Status:   "accepted",
		Delivery: string(result.Delivery),
		Message:  message,
	})
}

func (h *handler) verify(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	var request verifyRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	if err := h.service.Verify(r.Context(), request.Token, clientIP(r)); err != nil {
		h.writeError(w, r, "verify", err)
		return
	}
	writeJSON(w, http.StatusOK, verifyResponse{
		Status:  "verified",
		Message: "Email verified. You can continue to character selection.",
	})
}

func (h *handler) resend(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	var request resendRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	result, err := h.service.Resend(r.Context(), account.ResendRequest{
		Email:    request.Email,
		ClientIP: clientIP(r),
	})
	if err != nil {
		h.writeError(w, r, "resend", err)
		return
	}

	message := resendAcceptedMessage
	if result.Delivery == account.DeliveryDelayed {
		message = resendDelayedMessage
	}
	writeJSON(w, http.StatusAccepted, resendResponse{
		Status:   "accepted",
		Delivery: string(result.Delivery),
		Message:  message,
	})
}

func (h *handler) resetRequest(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	var request resetRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	// The service sends a message only for a registered address, but the
	// response is identical either way. Delivery state is deliberately not
	// exposed here because it would distinguish a known account from an unknown
	// one when the provider is unavailable.
	if _, err := h.service.RequestPasswordReset(r.Context(), account.ResetRequest{
		Email:    request.Email,
		ClientIP: clientIP(r),
	}); err != nil {
		h.writeError(w, r, "reset-request", err)
		return
	}

	writeJSON(w, http.StatusAccepted, resetRequestResponse{
		Status:  "accepted",
		Message: resetRequestMessage,
	})
}

func (h *handler) resetComplete(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	var request resetCompleteRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	if err := h.service.CompletePasswordReset(r.Context(), account.CompleteResetRequest{
		Token:    request.Token,
		Password: request.Password,
		ClientIP: clientIP(r),
	}); err != nil {
		h.writeError(w, r, "reset-complete", err)
		return
	}
	writeJSON(w, http.StatusOK, resetCompleteResponse{
		Status:  "password_reset",
		Message: "Password updated. Sign in with the new password.",
	})
}

func (h *handler) login(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	var request loginRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	result, err := h.service.Login(r.Context(), account.LoginRequest{
		Email:    request.Email,
		Password: request.Password,
		ClientIP: clientIP(r),
	})
	if err != nil {
		h.writeError(w, r, "login", err)
		return
	}

	writeJSON(w, http.StatusOK, loginResponse{
		Status:    "authenticated",
		Token:     result.Token,
		ExpiresAt: formatTime(result.ExpiresAt),
		AccountID: result.Principal.AccountID,
		Email:     result.Principal.Email,
		SessionID: result.Principal.SessionID,
	})
}

func (h *handler) logout(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	// Logout is deliberately idempotent and non-disclosing: an absent,
	// unknown, expired, or already-revoked token all receive the same success.
	if err := h.service.Logout(r.Context(), presentedToken(w, r)); err != nil {
		h.writeError(w, r, "logout", err)
		return
	}
	writeJSON(w, http.StatusOK, logoutResponse{
		Status:  "logged_out",
		Message: "The session has been revoked.",
	})
}

func (h *handler) session(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	info, err := h.service.ValidateSession(r.Context(), presentedToken(w, r))
	if err != nil {
		h.writeError(w, r, "session", err)
		return
	}
	writeJSON(w, http.StatusOK, sessionResponse{
		Status:    "valid",
		AccountID: info.AccountID,
		Email:     info.Email,
		SessionID: info.SessionID,
		ExpiresAt: formatTime(info.ExpiresAt),
	})
}

func (h *handler) issueGameToken(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	token, err := h.service.IssueGameToken(r.Context(), presentedToken(w, r))
	if err != nil {
		h.writeError(w, r, "game-token", err)
		return
	}
	writeJSON(w, http.StatusOK, gameTokenResponse{
		Status:    "issued",
		Token:     token.Token,
		ExpiresAt: formatTime(token.ExpiresAt),
	})
}

func (h *handler) consumeGameToken(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	principal, err := h.service.ConsumeGameToken(r.Context(), presentedToken(w, r))
	if err != nil {
		h.writeError(w, r, "game-token-consume", err)
		return
	}
	writeJSON(w, http.StatusOK, gamePrincipalResponse{
		Status:    "accepted",
		AccountID: principal.AccountID,
		Email:     principal.Email,
		SessionID: principal.SessionID,
	})
}

func (h *handler) writeError(w http.ResponseWriter, r *http.Request, operation string, err error) {
	var rateErr *account.RateLimitError
	switch {
	case errors.As(err, &rateErr):
		retryAfter := rateErr.RetryAfter
		seconds := int(math.Ceil(retryAfter.Seconds()))
		if seconds < 1 {
			seconds = 1
		}
		w.Header().Set("Retry-After", strconv.Itoa(seconds))
		writeJSON(w, http.StatusTooManyRequests, errorResponse{
			Status: "rate_limited",
			Error:  "too many attempts; try again later",
		})
	case errors.Is(err, account.ErrInvalidJoinCode):
		writeJSON(w, http.StatusForbidden, errorResponse{
			Status: "rejected",
			Error:  "invalid join code",
		})
	case errors.Is(err, account.ErrInvalidEmail):
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "rejected",
			Error:  "invalid email address",
		})
	case errors.Is(err, password.ErrTooShort), errors.Is(err, password.ErrTooLong):
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "rejected",
			Error:  err.Error(),
		})
	case errors.Is(err, account.ErrInvalidToken):
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "rejected",
			Error:  "verification code is invalid or expired",
		})
	case errors.Is(err, account.ErrInvalidResetToken):
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "rejected",
			Error:  "password reset code is invalid or expired",
		})
	case errors.Is(err, account.ErrInvalidCredentials):
		writeJSON(w, http.StatusUnauthorized, errorResponse{
			Status: "invalid_credentials",
			Error:  "email or password is incorrect",
		})
	case errors.Is(err, account.ErrSessionActive):
		writeJSON(w, http.StatusConflict, errorResponse{
			Status: "already_online",
			Error:  "this account already has an active session; log out from the other launcher first",
		})
	case errors.Is(err, account.ErrInvalidSession), errors.Is(err, account.ErrEmailUnverified):
		writeJSON(w, http.StatusUnauthorized, errorResponse{
			Status: "invalid_session",
			Error:  "session is invalid or expired",
		})
	case errors.Is(err, account.ErrInvalidGameToken):
		writeJSON(w, http.StatusUnauthorized, errorResponse{
			Status: "invalid_game_token",
			Error:  "game token is invalid or expired",
		})
	default:
		// Log the cause without request input. The client gets no storage,
		// account, or token details.
		h.logger.Error("account request failed", "operation", operation, "error", err)
		writeJSON(w, http.StatusInternalServerError, errorResponse{
			Status: "error",
			Error:  "request could not be completed",
		})
	}
}

func requirePost(w http.ResponseWriter, r *http.Request) bool {
	if r.Method == http.MethodPost {
		return true
	}
	w.Header().Set("Allow", "POST")
	writeJSON(w, http.StatusMethodNotAllowed, errorResponse{
		Status: "error",
		Error:  "method not allowed",
	})
	return false
}

func decodeJSON(w http.ResponseWriter, r *http.Request, destination any) bool {
	r.Body = http.MaxBytesReader(w, r.Body, maxBodyBytes)
	decoder := json.NewDecoder(r.Body)
	if err := decoder.Decode(destination); err != nil {
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "error",
			Error:  "invalid JSON request body",
		})
		return false
	}
	if err := decoder.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "error",
			Error:  "invalid JSON request body",
		})
		return false
	}
	return true
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func formatTime(t time.Time) string {
	return t.UTC().Format(time.RFC3339)
}

// bearerToken reads an Authorization: Bearer credential. Tokens are never
// accepted from URLs or query strings.
func bearerToken(r *http.Request) string {
	scheme, token, found := strings.Cut(strings.TrimSpace(r.Header.Get("Authorization")), " ")
	if !found || !strings.EqualFold(scheme, "Bearer") {
		return ""
	}
	return strings.TrimSpace(token)
}

// presentedToken accepts a bearer credential or, as a compatibility fallback,
// a JSON body containing {"token":"..."}. Query strings and URLs never carry
// tokens. The body is restored after inspection so handlers can use it again.
func presentedToken(w http.ResponseWriter, r *http.Request) string {
	if token := bearerToken(r); token != "" {
		return token
	}
	if r.Body == nil {
		return ""
	}

	r.Body = http.MaxBytesReader(w, r.Body, maxBodyBytes)
	raw, err := io.ReadAll(r.Body)
	r.Body = io.NopCloser(bytes.NewReader(raw))
	if err != nil {
		return ""
	}
	var body struct {
		Token string `json:"token"`
	}
	if err := json.Unmarshal(raw, &body); err != nil || strings.TrimSpace(string(raw)) == "" {
		return ""
	}
	return strings.TrimSpace(body.Token)
}

// clientIP uses the direct peer for ordinary requests. Because the backend is
// loopback-only behind Caddy, a loopback peer is trusted to supply the original
// client address in X-Forwarded-For. Any other peer cannot spoof it.
func clientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	host = strings.TrimSpace(host)

	ip := net.ParseIP(host)
	if ip != nil && ip.IsLoopback() {
		if forwarded := r.Header.Get("X-Forwarded-For"); forwarded != "" {
			first, _, _ := strings.Cut(forwarded, ",")
			if candidate := net.ParseIP(strings.TrimSpace(first)); candidate != nil {
				return candidate.String()
			}
		}
	}
	return host
}
