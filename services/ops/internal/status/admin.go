package status

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"strings"
	"time"
)

const (
	adminResponsePrefix = "RPG_GODOT_ADMIN "
	maxAdminResponse    = 2 * 1024 * 1024
	maxAdminRequest     = 1024
)

// adminEnvelope is the framed response the game server admin socket returns.
type adminEnvelope struct {
	OK      bool            `json:"ok"`
	Command string          `json:"command"`
	Status  json.RawMessage `json:"status"`
	Error   string          `json:"error"`
}

// gameStatusPayload is the subset of GameServer.describe() the ops CLI needs.
// Every numeric identity is a pointer so a missing field can be distinguished
// from a real zero. In particular, `players` must be present for the report to
// claim a known connected-player count.
type gameStatusPayload struct {
	Bind         string `json:"bind"`
	Port         int    `json:"port"`
	PID          *int   `json:"pid"`
	StartedAtMS  *int64 `json:"started_at_ms"`
	UptimeMS     *int64 `json:"uptime_ms"`
	Players      *int   `json:"players"`
	Connections  *int   `json:"connections"`
	MaxPlayers   *int   `json:"max_players"`
	Build        string `json:"build"`
	Protocol     *int   `json:"protocol"`
	ServerID     string `json:"server_id"`
	TownRestored *bool  `json:"town_restored"`
	Health       struct {
		Liveness  string            `json:"liveness"`
		Readiness string            `json:"readiness"`
		Checks    map[string]string `json:"checks"`
	} `json:"health"`
	Content struct {
		Status        string `json:"status"`
		Version       string `json:"version"`
		SchemaVersion *int   `json:"schema_version"`
		SourceCommit  string `json:"source_commit"`
		Error         string `json:"error"`
	} `json:"content"`
	Autosave struct {
		CharacterIntervalMS   int64  `json:"character_interval_ms"`
		TownIntervalMS        int64  `json:"town_interval_ms"`
		LastCharacterSaveAtMS *int64 `json:"last_character_save_at_ms"`
		LastTownSaveAtMS      *int64 `json:"last_town_save_at_ms"`
		CharacterSaves        int    `json:"character_saves"`
		TownSaves             int    `json:"town_saves"`
		TownPending           bool   `json:"town_pending"`
		TownInFlight          bool   `json:"town_in_flight"`
	} `json:"autosave"`
}

// adminStatus performs one request/response exchange with the loopback admin
// socket. There is deliberately no retry: an operator needs the truth about
// this probe, not a stale success from a previous attempt.
func adminStatus(ctx context.Context, address string, timeout time.Duration) (gameStatusPayload, error) {
	if strings.TrimSpace(address) == "" {
		return gameStatusPayload{}, fmt.Errorf("game admin address is not configured")
	}
	dialer := net.Dialer{Timeout: timeout}
	conn, err := dialer.DialContext(ctx, "tcp", address)
	if err != nil {
		return gameStatusPayload{}, fmt.Errorf("connect to game admin %s: %w", address, err)
	}
	defer conn.Close()

	deadline := time.Now().Add(timeout)
	_ = conn.SetDeadline(deadline)
	if _, err := io.WriteString(conn, "{\"command\":\"status\"}\n"); err != nil {
		return gameStatusPayload{}, fmt.Errorf("write game admin request: %w", err)
	}

	reader := bufio.NewReader(io.LimitReader(conn, maxAdminResponse))
	line, err := reader.ReadString('\n')
	if err != nil && line == "" {
		return gameStatusPayload{}, fmt.Errorf("read game admin response: %w", err)
	}
	line = strings.TrimSpace(line)
	if !strings.HasPrefix(line, adminResponsePrefix) {
		return gameStatusPayload{}, fmt.Errorf(
			"game admin response is not %q", adminResponsePrefix,
		)
	}
	body := strings.TrimPrefix(line, adminResponsePrefix)

	var envelope adminEnvelope
	if err := json.Unmarshal([]byte(body), &envelope); err != nil {
		return gameStatusPayload{}, fmt.Errorf("decode game admin response: %w", err)
	}
	if !envelope.OK {
		return gameStatusPayload{}, fmt.Errorf(
			"game admin refused request: %s", envelope.Error,
		)
	}
	if envelope.Command != "status" {
		return gameStatusPayload{}, fmt.Errorf(
			"game admin answered command %q, want status", envelope.Command,
		)
	}

	var payload gameStatusPayload
	if err := json.Unmarshal(envelope.Status, &payload); err != nil {
		return gameStatusPayload{}, fmt.Errorf("decode game status document: %w", err)
	}
	return payload, nil
}

// ProbeGame performs one exchange with the loopback game admin socket and
// returns the same game report the status command publishes. It is exported so
// the code-deploy orchestrator can reuse the single fail-closed player probe.
func ProbeGame(ctx context.Context, address string, timeout time.Duration, now time.Time) GameReport {
	return gameReport(ctx, address, timeout, now)
}

func gameReport(ctx context.Context, address string, timeout time.Duration, now time.Time) GameReport {
	report := GameReport{
		Status:       "unavailable",
		AdminAddress: address,
		Content:      ContentVersion{Status: "unavailable"},
		Autosave:     GameAutosave{Status: "unknown"},
	}
	payload, err := adminStatus(ctx, address, timeout)
	if err != nil {
		report.Error = err.Error()
		return report
	}

	report.Status = "ok"
	report.MaxPlayers = payload.MaxPlayers
	report.Connections = payload.Connections
	report.Build = payload.Build
	report.Protocol = payload.Protocol
	report.ServerID = payload.ServerID
	report.PID = payload.PID
	report.TownRestored = payload.TownRestored
	report.Liveness = payload.Health.Liveness
	report.Readiness = payload.Health.Readiness
	report.HealthChecks = payload.Health.Checks
	if report.Readiness != "" && report.Readiness != "ok" {
		report.Status = "degraded"
		report.Error = "game server readiness is " + report.Readiness
	}
	if payload.UptimeMS != nil {
		seconds := float64(*payload.UptimeMS) / 1000.0
		report.UptimeSeconds = &seconds
	}

	report.Content = ContentVersion{
		Status:        payload.Content.Status,
		Version:       payload.Content.Version,
		SchemaVersion: payload.Content.SchemaVersion,
		SourceCommit:  payload.Content.SourceCommit,
		Error:         payload.Content.Error,
	}
	if report.Content.Status == "" {
		report.Content.Status = "unavailable"
	}

	// The connected-player count is the one field that must be present. A
	// successful admin exchange with no count is still an unknown count.
	if payload.Players != nil {
		players := *payload.Players
		report.ConnectedPlayers = &players
		report.ConnectedPlayersKnown = true
	} else {
		// The exchange worked, but the document is incomplete. Treat the
		// surface as degraded so the missing count is visible twice: once as
		// the game server's own state and once as the fail-closed exit.
		report.Status = "degraded"
		report.Error = "game admin status document has no players field"
	}

	report.Autosave = gameAutosave(payload, now)
	return report
}

func gameAutosave(payload gameStatusPayload, now time.Time) GameAutosave {
	autosave := GameAutosave{
		Status:                   "unknown",
		CharacterIntervalSeconds: float64(payload.Autosave.CharacterIntervalMS) / 1000.0,
		TownIntervalSeconds:      float64(payload.Autosave.TownIntervalMS) / 1000.0,
		CharacterSaves:           payload.Autosave.CharacterSaves,
		TownSaves:                payload.Autosave.TownSaves,
		TownPending:              payload.Autosave.TownPending,
		TownInFlight:             payload.Autosave.TownInFlight,
	}
	if payload.Autosave.LastCharacterSaveAtMS != nil && *payload.Autosave.LastCharacterSaveAtMS > 0 {
		saved := time.UnixMilli(*payload.Autosave.LastCharacterSaveAtMS).UTC()
		autosave.CharacterLastSavedAt = &saved
		age := nonNegativeSeconds(now.Sub(saved))
		autosave.CharacterAgeSeconds = &age
	}
	if payload.Autosave.LastTownSaveAtMS != nil && *payload.Autosave.LastTownSaveAtMS > 0 {
		saved := time.UnixMilli(*payload.Autosave.LastTownSaveAtMS).UTC()
		autosave.TownLastSavedAt = &saved
		age := nonNegativeSeconds(now.Sub(saved))
		autosave.TownAgeSeconds = &age
	}
	return autosave
}

func nonNegativeSeconds(duration time.Duration) float64 {
	seconds := duration.Seconds()
	if seconds < 0 {
		return 0
	}
	return seconds
}
