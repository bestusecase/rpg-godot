// Package status collects the operator-facing service report.
//
// One report is a snapshot of four independent surfaces:
//
//   - the auth/portal HTTP health contract,
//   - the game server's loopback-only admin socket,
//   - a read-only view of the auth SQLite database,
//   - the data-deploy state document.
//
// The game server admin socket is the only source of the authoritative
// connected-player count. If that socket cannot be reached, or its document
// omits the count, the report says so explicitly and the process exits
// non-zero. A missing count is never rendered as zero.
package status

import "time"

// CurrentSchemaVersion is the JSON report shape.
const CurrentSchemaVersion = 1

// Overall values.
const (
	OverallOK       = "ok"
	OverallDegraded = "degraded"
	OverallFailed   = "failed"
)

// Exit codes. The unknown-player case has its own non-zero code so deployment
// scripts can fail closed without treating every degraded surface the same.
const (
	ExitOK             = 0
	ExitDegraded       = 1
	ExitUnknownPlayers = 2
	ExitUsage          = 3
	ExitControlFailed  = 4
)

// Report is the stable `status --json` contract.
type Report struct {
	SchemaVersion         int                      `json:"schema_version"`
	GeneratedAt           time.Time                `json:"generated_at"`
	Overall               string                   `json:"overall"`
	ExitCode              int                      `json:"exit_code"`
	Liveness              string                   `json:"liveness"`
	Readiness             ReadinessReport          `json:"readiness"`
	ConnectedPlayers      *int                     `json:"connected_players"`
	ConnectedPlayersKnown bool                     `json:"connected_players_known"`
	Auth                  AuthReport               `json:"auth"`
	GameServer            GameReport               `json:"game_server"`
	Worker                WorkerReport             `json:"worker"`
	Database              DatabaseReport           `json:"database"`
	Migrations            MigrationsReport         `json:"migrations"`
	Autosave              AutosaveReport           `json:"autosave"`
	Content               ContentReport            `json:"content"`
	Deploy                DeployReport             `json:"deploy"`
	Services              map[string]ServiceReport `json:"services"`
	Errors                []string                 `json:"errors"`
}

// ReadinessReport is the explicit fail-closed dependency verdict. Liveness is
// the ops process itself; readiness combines the auth, game, database, and
// worker surfaces that must be usable before an operator trusts the stack.
type ReadinessReport struct {
	Status string            `json:"status"`
	Checks map[string]string `json:"checks"`
}

// SchemaReport is the applied/embedded migration comparison. Either version
// is null when the source cannot report it.
type SchemaReport struct {
	Status         string `json:"status"`
	CurrentVersion *int   `json:"current_version"`
	LatestVersion  *int   `json:"latest_version"`
}

// AuthReport is the auth/portal health surface.
type AuthReport struct {
	Status   string       `json:"status"`
	URL      string       `json:"url"`
	Version  string       `json:"version,omitempty"`
	Database string       `json:"database,omitempty"`
	Schema   SchemaReport `json:"schema"`
	Error    string       `json:"error,omitempty"`
}

// ContentVersion is one content-version observation.
type ContentVersion struct {
	Status        string `json:"status"`
	Version       string `json:"version,omitempty"`
	SchemaVersion *int   `json:"schema_version,omitempty"`
	SourceCommit  string `json:"source_commit,omitempty"`
	Error         string `json:"error,omitempty"`
}

// GameAutosave is the dedicated server's durable-write telemetry.
type GameAutosave struct {
	Status                   string     `json:"status"`
	CharacterIntervalSeconds float64    `json:"character_interval_seconds"`
	CharacterLastSavedAt     *time.Time `json:"character_last_saved_at"`
	CharacterAgeSeconds      *float64   `json:"character_age_seconds"`
	CharacterSaves           int        `json:"character_saves"`
	TownIntervalSeconds      float64    `json:"town_interval_seconds"`
	TownLastSavedAt          *time.Time `json:"town_last_saved_at"`
	TownAgeSeconds           *float64   `json:"town_age_seconds"`
	TownSaves                int        `json:"town_saves"`
	TownPending              bool       `json:"town_pending"`
	TownInFlight             bool       `json:"town_in_flight"`
}

// GameReport is the authoritative game server surface.
type GameReport struct {
	Status                string            `json:"status"`
	AdminAddress          string            `json:"admin_address"`
	ConnectedPlayers      *int              `json:"connected_players"`
	ConnectedPlayersKnown bool              `json:"connected_players_known"`
	MaxPlayers            *int              `json:"max_players"`
	Connections           *int              `json:"connections"`
	Build                 string            `json:"build,omitempty"`
	Protocol              *int              `json:"protocol"`
	ServerID              string            `json:"server_id,omitempty"`
	Liveness              string            `json:"liveness,omitempty"`
	Readiness             string            `json:"readiness,omitempty"`
	HealthChecks          map[string]string `json:"health_checks,omitempty"`
	PID                   *int              `json:"pid"`
	UptimeSeconds         *float64          `json:"uptime_seconds"`
	TownRestored          *bool             `json:"town_restored"`
	Content               ContentVersion    `json:"content"`
	Autosave              GameAutosave      `json:"autosave"`
	Error                 string            `json:"error,omitempty"`
}

// WorkerReport is the data-deploy poll surface.
type WorkerReport struct {
	Status            string     `json:"status"`
	LastPollAt        *time.Time `json:"last_poll_at"`
	PollAgeSeconds    *float64   `json:"poll_age_seconds"`
	StaleAfterSeconds float64    `json:"stale_after_seconds"`
	LastError         string     `json:"last_error,omitempty"`
	Error             string     `json:"error,omitempty"`
}

// DatabaseContent is the `content_versions` active row, when populated.
type DatabaseContent struct {
	Status        string     `json:"status"`
	ActiveVersion *string    `json:"active_version"`
	ManifestHash  *string    `json:"manifest_hash,omitempty"`
	SourceCommit  *string    `json:"source_commit,omitempty"`
	ActivatedAt   *time.Time `json:"activated_at,omitempty"`
}

// DatabaseAutosave is the durable state the database can prove.
type DatabaseAutosave struct {
	LastCharacterSaveAt *time.Time `json:"last_character_save_at"`
	LastTownSaveAt      *time.Time `json:"last_town_save_at"`
	ActiveLeases        int        `json:"active_leases"`
	LivingCharacters    int        `json:"living_characters"`
}

// DatabaseReport is the read-only auth database surface.
type DatabaseReport struct {
	Status   string           `json:"status"`
	Path     string           `json:"path,omitempty"`
	Schema   SchemaReport     `json:"schema"`
	Content  DatabaseContent  `json:"content"`
	Autosave DatabaseAutosave `json:"autosave"`
	Error    string           `json:"error,omitempty"`
}

// MigrationsReport is the combined migration verdict.
type MigrationsReport struct {
	Status         string `json:"status"`
	CurrentVersion *int   `json:"current_version"`
	LatestVersion  *int   `json:"latest_version"`
}

// AutosaveChannel is one channel in the combined autosave summary.
type AutosaveChannel struct {
	Status          string     `json:"status"`
	IntervalSeconds float64    `json:"interval_seconds"`
	LastSavedAt     *time.Time `json:"last_saved_at"`
	AgeSeconds      *float64   `json:"age_seconds"`
	Writes          int        `json:"writes"`
}

// AutosaveReport is the combined durable-write verdict.
type AutosaveReport struct {
	Status    string          `json:"status"`
	Source    string          `json:"source"`
	Character AutosaveChannel `json:"character"`
	Town      AutosaveChannel `json:"town"`
}

// ContentReport is the combined active-content-version verdict.
type ContentReport struct {
	Status            string  `json:"status"`
	ActiveVersion     *string `json:"active_version"`
	Source            string  `json:"source"`
	GameServerVersion *string `json:"game_server_version,omitempty"`
	DeployVersion     *string `json:"deploy_version,omitempty"`
	DatabaseVersion   *string `json:"database_version,omitempty"`
}

// DeployPack mirrors data-deploy's state.Report pack shape.
type DeployPack struct {
	Branch      string     `json:"branch,omitempty"`
	Version     string     `json:"version,omitempty"`
	Commit      string     `json:"commit,omitempty"`
	Path        string     `json:"path,omitempty"`
	Valid       bool       `json:"valid"`
	Errors      []string   `json:"errors,omitempty"`
	StagedAt    *time.Time `json:"staged_at,omitempty"`
	ActivatedAt *time.Time `json:"activated_at,omitempty"`
}

// DeployReport mirrors the documented data-deploy v1 status contract.
type DeployReport struct {
	Status      string       `json:"status"`
	DataDir     string       `json:"data_dir,omitempty"`
	Sequence    uint64       `json:"sequence"`
	Active      *DeployPack  `json:"active"`
	Previous    *DeployPack  `json:"previous"`
	Staged      []DeployPack `json:"staged"`
	Main        *DeployPack  `json:"main"`
	MainOutcome string       `json:"main_outcome,omitempty"`
	LastPollAt  *time.Time   `json:"last_poll_at"`
	LastError   string       `json:"last_error,omitempty"`
	Error       string       `json:"error,omitempty"`
}

// ServiceReport is local PID-file liveness for a supervised service.
type ServiceReport struct {
	Configured bool   `json:"configured"`
	PID        *int   `json:"pid"`
	Running    bool   `json:"running"`
	PIDFile    string `json:"pid_file,omitempty"`
	Error      string `json:"error,omitempty"`
}
