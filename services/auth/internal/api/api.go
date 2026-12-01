// Package api exposes the public auth/portal account HTTP operations.
//
// Handlers are thin: they parse JSON, call account.Service, and map errors to
// stable status codes and generic messages. They never log request bodies,
// passwords, join codes, verification tokens, or email addresses.
package api

import (
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"math"
	"net"
	"net/http"
	"strconv"
	"strings"

	"github.com/bestusecase/rpg-godot/services/auth/internal/account"
	"github.com/bestusecase/rpg-godot/services/auth/internal/password"
)

const maxBodyBytes = 16 << 10

const (
	registerAcceptedMessage = "Registration accepted. If the address can be registered, a verification email is on its way."
	registerDelayedMessage  = "Registration accepted, but the verification email could not be sent yet. Try resend later."
	resendAcceptedMessage   = "If that address belongs to an unverified account, a verification email is on its way."
	resendDelayedMessage    = "The request was accepted, but email delivery is delayed. Try resend later."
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
