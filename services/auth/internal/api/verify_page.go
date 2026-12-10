package api

import (
	"errors"
	"html/template"
	"log/slog"
	"net/http"
	"strings"

	"github.com/bestusecase/rpg-godot/services/auth/internal/account"
)

// VerifyPage returns the browser-facing handler for a verification link.
//
// Mount it at /verify on the portal mux. A GET consumes the single-use token
// and renders a small HTML result page; the launcher still uses the JSON
// POST /api/v1/verify endpoint with the emailed code. The token travels only in
// the URL, so the page sends no referrer and loads no external resources.
func VerifyPage(service *account.Service, logger *slog.Logger) http.Handler {
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}
	return &verifyPage{service: service, logger: logger}
}

type verifyPage struct {
	service *account.Service
	logger  *slog.Logger
}

type pageView struct {
	Title   string
	Heading string
	Message string
}

var verifyTemplate = template.Must(template.New("verify").Parse(`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>{{.Title}} · RPG Godot</title>
<style>
:root { color-scheme: dark; }
body { margin: 0; min-height: 100vh; display: grid; place-items: center;
  background: #14121a; color: #ece7f5;
  font: 16px/1.55 system-ui, -apple-system, "Segoe UI", sans-serif; }
main { width: min(34rem, calc(100% - 2rem)); padding: 2rem;
  border: 1px solid #343040; border-radius: 12px; background: #1c1924; }
h1 { margin: 0 0 .75rem; font-size: 1.35rem; }
p { margin: 0; color: #c9c2d8; }
</style>
</head>
<body>
<main>
<h1>{{.Heading}}</h1>
<p>{{.Message}}</p>
</main>
</body>
</html>
`))

func (p *verifyPage) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'")

	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		p.render(w, http.StatusMethodNotAllowed, pageView{
			Title:   "Method not allowed",
			Heading: "Method not allowed",
			Message: "Open the verification link from your email to verify this account.",
		})
		return
	}

	token := strings.TrimSpace(r.URL.Query().Get("token"))
	if token == "" {
		p.render(w, http.StatusBadRequest, pageView{
			Title:   "Verification failed",
			Heading: "Verification failed",
			Message: "This link is missing its verification code. Use the code from your email or request a new one.",
		})
		return
	}

	if err := p.service.Verify(r.Context(), token, clientIP(r)); err != nil {
		switch {
		case errors.Is(err, account.ErrRateLimited):
			p.render(w, http.StatusTooManyRequests, pageView{
				Title:   "Too many attempts",
				Heading: "Too many attempts",
				Message: "Wait a few minutes, then open the link again or request a new verification email.",
			})
		case errors.Is(err, account.ErrInvalidToken):
			p.render(w, http.StatusBadRequest, pageView{
				Title:   "Verification failed",
				Heading: "Verification failed",
				Message: "This link is invalid, expired, or was already used. Request a new verification email from the launcher.",
			})
		default:
			p.logger.Error("render verification page failed", "error", err)
			p.render(w, http.StatusInternalServerError, pageView{
				Title:   "Verification failed",
				Heading: "Verification failed",
				Message: "Something went wrong while verifying this account. Try again later or request a new verification email.",
			})
		}
		return
	}

	p.render(w, http.StatusOK, pageView{
		Title:   "Email verified",
		Heading: "Email verified",
		Message: "Your account is ready. Return to the launcher and sign in to pick a character.",
	})
}

func (p *verifyPage) render(w http.ResponseWriter, status int, view pageView) {
	w.WriteHeader(status)
	if err := verifyTemplate.Execute(w, view); err != nil {
		p.logger.Error("write verification page", "error", err)
	}
}
