package logging_test

import (
	"bytes"
	"encoding/json"
	"errors"
	"log/slog"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/services/observability/logging"
)

func TestJSONLineShapeIncludesServiceEventAndLevel(t *testing.T) {
	var output bytes.Buffer
	logger := logging.New("rpg-godot-auth", &output, slog.LevelInfo)
	logger.Info("server_started", "port", 8081, "correlation_id", "req-7")

	line := strings.TrimSpace(output.String())
	if strings.Contains(line, "\n") {
		t.Fatalf("log emitted more than one line: %q", line)
	}
	var record map[string]any
	if err := json.Unmarshal([]byte(line), &record); err != nil {
		t.Fatalf("decode log line: %v (%s)", err, line)
	}
	for _, key := range []string{"time", "level", "service", "event"} {
		if _, ok := record[key]; !ok {
			t.Errorf("record is missing %q: %s", key, line)
		}
	}
	if record["service"] != "rpg-godot-auth" {
		t.Errorf("service = %v", record["service"])
	}
	if record["event"] != "server_started" {
		t.Errorf("event = %v", record["event"])
	}
	if timestamp, _ := record["time"].(string); !strings.HasSuffix(timestamp, "Z") {
		t.Errorf("time = %v, want UTC", record["time"])
	}
	if record["level"] != "INFO" {
		t.Errorf("level = %v", record["level"])
	}
	if record["correlation_id"] != "req-7" {
		t.Errorf("correlation_id = %v", record["correlation_id"])
	}
}

func TestSecretsNeverAppearInStructuredLogs(t *testing.T) {
	var output bytes.Buffer
	logger := logging.New("rpg-godot-auth", &output, slog.LevelDebug)

	logger.Warn("login_failed",
		"password", "correct-horse-battery-staple",
		"session_token", "session-token-value",
		"game_token", "game-token-value",
		"reconnect_token", "reconnect-token-value",
		"join_code", "join-code-value",
		"authorization", "Bearer authorization-value",
		"cookie", "session=cookie-value",
		"api_key", "api-key-value",
	)
	logger.Error("request_failed", "error",
		errors.New("dial postgres://admin:db-password@127.0.0.1/db password=query-password Authorization: Bearer header-token"),
	)
	logger.Info("raw", "message", "join_code=JOIN-SECRET&token=URL-TOKEN")

	text := output.String()
	for _, secret := range []string{
		"correct-horse-battery-staple",
		"session-token-value",
		"game-token-value",
		"reconnect-token-value",
		"join-code-value",
		"authorization-value",
		"cookie-value",
		"api-key-value",
		"db-password",
		"query-password",
		"header-token",
		"JOIN-SECRET",
		"URL-TOKEN",
	} {
		if strings.Contains(text, secret) {
			t.Errorf("log leaked %q:\n%s", secret, text)
		}
	}
	if !strings.Contains(text, "[REDACTED]") {
		t.Errorf("log did not record a redaction marker:\n%s", text)
	}
}

func TestRedactKeepsOperationalIdentity(t *testing.T) {
	input := "service=auth key_id=0123456789abcdef status=ok"
	if got := logging.Redact(input); got != input {
		t.Fatalf("Redact() = %q, want %q", got, input)
	}
}

func TestRedactMapRecursesThroughNestedValues(t *testing.T) {
	redacted := logging.RedactMap(map[string]any{
		"ok":       "visible",
		"password": "secret",
		"nested": map[string]any{
			"token": "abc",
			"note":  "Bearer xyz",
		},
		"list": []any{"join_code=join", "plain"},
	})
	raw := logging.StringValue(redacted)
	for _, secret := range []string{"secret", "abc", "xyz", "join_code=join"} {
		if strings.Contains(raw, secret) {
			t.Errorf("RedactMap leaked %q: %s", secret, raw)
		}
	}
	if !strings.Contains(raw, "visible") {
		t.Errorf("RedactMap removed a safe value: %s", raw)
	}
}
