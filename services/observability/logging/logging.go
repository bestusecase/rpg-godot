// Package logging provides the one JSON-line log shape used by the RPG Godot
// services.
//
// Every record carries a UTC timestamp, level, service, and event. Callers may
// add correlation identifiers (for example correlation_id or request_id) and
// ordinary diagnostic fields. Secrets are removed before a record reaches the
// writer: password, session/game/reconnect/run token, join code, API key,
// Authorization header, and cookie values never appear in logs.
package logging

import (
	"fmt"
	"io"
	"log/slog"
	"os"
	"regexp"
	"strings"
	"time"
)

const (
	// LevelEnv selects debug, info, warn, or error. Unknown values fall back to
	// info so a typo cannot silently disable operational logs.
	LevelEnv = "RPG_LOG_LEVEL"

	redacted = "[REDACTED]"
)

var (
	assignmentSecret = regexp.MustCompile(`(?i)(password|passwd|pwd|secret|token|join[_ -]?code|api[_ -]?key|access[_ -]?key|private[_ -]?key|authorization|cookie|session[_ -]?token|game[_ -]?token|reconnect[_ -]?token|run[_ -]?token)\s*[:=]\s*("[^"]*"|'[^']*'|[^\s,;&]+)`)
	jsonSecret       = regexp.MustCompile(`(?i)("?(password|passwd|secret|token|join[_ -]?code|api[_ -]?key|access[_ -]?key|authorization|cookie)"?\s*:\s*)("[^"]*"|'[^']*')`)
	bearerSecret     = regexp.MustCompile(`(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=:-]+`)
	urlCredentials   = regexp.MustCompile(`([A-Za-z][A-Za-z0-9+.-]*://)[^/@\s]+@`)
)

// LevelFromEnv resolves RPG_LOG_LEVEL.
func LevelFromEnv() slog.Level {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(LevelEnv))) {
	case "debug":
		return slog.LevelDebug
	case "warn", "warning":
		return slog.LevelWarn
	case "error":
		return slog.LevelError
	default:
		return slog.LevelInfo
	}
}

// New returns a JSON logger whose message key is renamed to event and whose
// every attribute is passed through Redact. A nil writer uses stderr, which is
// journald under systemd.
func New(service string, writer io.Writer, level slog.Level) *slog.Logger {
	if writer == nil {
		writer = os.Stderr
	}
	handler := slog.NewJSONHandler(writer, &slog.HandlerOptions{
		Level: level,
		ReplaceAttr: func(_ []string, attr slog.Attr) slog.Attr {
			if attr.Key == slog.TimeKey {
				if value, ok := attr.Value.Any().(time.Time); ok {
					return slog.Time(slog.TimeKey, value.UTC())
				}
				return attr
			}
			if attr.Key == slog.MessageKey {
				return slog.String("event", Redact(attr.Value.String()))
			}
			return RedactAttr(attr)
		},
	})
	return slog.New(handler).With("service", service)
}

// IsSecretKey reports whether a field name carries a credential. Key
// fingerprints and public keys are deliberately not secret: operators need
// them to identify a backup or release without exposing key material.
func IsSecretKey(key string) bool {
	normalized := strings.ToLower(strings.TrimSpace(key))
	normalized = strings.NewReplacer("-", "_", " ", "_").Replace(normalized)
	switch normalized {
	case "key_id", "key_fingerprint", "public_key", "fingerprint":
		return false
	}
	for _, fragment := range []string{
		"password", "passwd", "secret", "token", "authorization", "cookie",
		"join_code", "credential", "private_key", "access_key", "api_key",
		"session_id",
	} {
		if strings.Contains(normalized, fragment) {
			return true
		}
	}
	return false
}

// RedactAttr returns attr with a secret key or secret-looking string value
// replaced by a stable marker. Groups are preserved so structured diagnostics
// keep their shape; their children are visited by the handler.
func RedactAttr(attr slog.Attr) slog.Attr {
	if attr.Key == slog.TimeKey || attr.Key == slog.LevelKey {
		return attr
	}
	if IsSecretKey(attr.Key) {
		return slog.String(attr.Key, redacted)
	}

	value := attr.Value.Resolve()
	switch value.Kind() {
	case slog.KindString:
		return slog.String(attr.Key, Redact(value.String()))
	case slog.KindAny:
		if err, ok := value.Any().(error); ok {
			return slog.String(attr.Key, Redact(err.Error()))
		}
	}
	return attr
}

// Redact removes credentials from free-form text. It is intentionally
// conservative: an entire matched value is replaced rather than trying to keep
// a prefix that might still identify a token.
func Redact(text string) string {
	if text == "" {
		return text
	}
	clean := bearerSecret.ReplaceAllString(text, "$1 "+redacted)
	clean = urlCredentials.ReplaceAllString(clean, "$1"+redacted+"@")
	clean = jsonSecret.ReplaceAllString(clean, "$1"+`"`+redacted+`"`)
	clean = assignmentSecret.ReplaceAllString(clean, "$1="+redacted)
	return clean
}

// Correlation adds a correlation identifier to a logger when the caller has
// one. An empty identifier is ignored so request-scoped loggers stay cheap.
func Correlation(logger *slog.Logger, id string) *slog.Logger {
	if logger == nil || strings.TrimSpace(id) == "" {
		return logger
	}
	return logger.With("correlation_id", id)
}

// RedactMap returns a copy with secret keys and values removed. It recurses
// through nested maps and slices so structured payloads are safe to attach to
// an alert email.
func RedactMap(input map[string]any) map[string]any {
	if input == nil {
		return nil
	}
	output := make(map[string]any, len(input))
	for key, value := range input {
		if IsSecretKey(key) {
			output[key] = redacted
			continue
		}
		output[key] = RedactValue(value)
	}
	return output
}

// RedactValue is the recursive helper behind RedactMap.
func RedactValue(value any) any {
	switch typed := value.(type) {
	case string:
		return Redact(typed)
	case map[string]string:
		output := make(map[string]string, len(typed))
		for key, item := range typed {
			if IsSecretKey(key) {
				output[key] = redacted
				continue
			}
			output[key] = Redact(item)
		}
		return output
	case map[string]any:
		return RedactMap(typed)
	case []string:
		output := make([]string, len(typed))
		for index, item := range typed {
			output[index] = Redact(item)
		}
		return output
	case []any:
		output := make([]any, len(typed))
		for index, item := range typed {
			output[index] = RedactValue(item)
		}
		return output
	case error:
		return Redact(typed.Error())
	default:
		return value
	}
}

// StringValue is a small helper for callers that want to log a redacted value
// with an explicit format.
func StringValue(value any) string {
	return Redact(fmt.Sprint(value))
}
