package status

import (
	"context"
	"errors"
	"fmt"
	"os"
	"time"

	"github.com/bestusecase/rpg-godot/services/ops/internal/config"
	"github.com/bestusecase/rpg-godot/services/ops/internal/proc"
)

// Options describes one status collection.
type Options struct {
	Status   config.Status
	Services map[string]config.Service
	// Now is injectable for deterministic tests.
	Now func() time.Time
}

// Collect probes every surface and returns the stable report. The second
// return value is the process exit code.
func Collect(ctx context.Context, opts Options) (Report, int) {
	now := time.Now
	if opts.Now != nil {
		now = opts.Now
	}
	generatedAt := now().UTC()
	staleBudget := opts.Status.AutosaveStaleBudget()

	report := Report{
		SchemaVersion: CurrentSchemaVersion,
		GeneratedAt:   generatedAt,
		Liveness:      "ok",
		Services:      map[string]ServiceReport{},
		Errors:        []string{},
	}

	report.Auth = probeAuth(ctx, opts.Status.AuthURL, opts.Status.AuthProbeTimeout())
	report.GameServer = gameReport(
		ctx, opts.Status.GameAdmin, opts.Status.GameProbeTimeout(), generatedAt,
	)
	report.Database = probeDatabase(
		ctx, opts.Status.DatabasePath, opts.Status.DatabaseProbeTimeout(),
	)
	report.Deploy = readDeployReport(opts.Status.DeployDataDir)
	report.ConnectedPlayers = report.GameServer.ConnectedPlayers
	report.ConnectedPlayersKnown = report.GameServer.ConnectedPlayersKnown

	if report.Auth.Status != "ok" {
		appendError(&report, fmt.Sprintf(
			"auth health is %s: %s", report.Auth.Status, report.Auth.Error,
		))
	}
	if report.GameServer.Status != "ok" {
		appendError(&report, fmt.Sprintf(
			"game server status is %s: %s",
			report.GameServer.Status, report.GameServer.Error,
		))
	}
	if !report.GameServer.ConnectedPlayersKnown {
		appendError(&report, "connected player count is unknown; refusing to report zero")
	}
	if report.GameServer.TownRestored != nil && !*report.GameServer.TownRestored {
		appendError(&report, "game server has not restored the durable town timeline")
	}
	if report.GameServer.Content.Status != "ok" && report.GameServer.Content.Error != "" {
		appendError(&report, fmt.Sprintf(
			"game server content is %s: %s",
			report.GameServer.Content.Status, report.GameServer.Content.Error,
		))
	}

	report.Worker = workerReport(report.Deploy, opts.Status.WorkerStaleBudget(), generatedAt)
	if report.Worker.Status == "stale" || report.Worker.Status == "unknown" {
		appendError(&report, report.Worker.Error)
	}
	if report.Deploy.LastError != "" {
		appendError(&report, "data-deploy last error: "+report.Deploy.LastError)
	}

	if report.Database.Status != "ok" && report.Database.Status != "not_configured" {
		appendError(&report, fmt.Sprintf(
			"auth database is unavailable: %s", report.Database.Error,
		))
	}
	if report.Database.Schema.Status == "incomplete" {
		appendError(&report, "auth database has an incomplete migration history")
	}
	if report.Deploy.Status != "ok" && report.Deploy.Status != "not_configured" {
		appendError(&report, fmt.Sprintf(
			"data-deploy status is unavailable: %s", report.Deploy.Error,
		))
	}

	report.Migrations = migrationsReport(report.Auth, report.Database)
	switch report.Migrations.Status {
	case "behind", "ahead", "incomplete", "unknown", "unavailable":
		appendError(&report, fmt.Sprintf(
			"migrations are %s (current=%s latest=%s)",
			report.Migrations.Status,
			versionText(report.Migrations.CurrentVersion),
			versionText(report.Migrations.LatestVersion),
		))
	}

	report.Autosave = autosaveReport(report.GameServer, staleBudget)
	if report.Autosave.Status == "stale" {
		appendError(&report, fmt.Sprintf(
			"character autosave is stale: %s",
			autosaveDetail(report.GameServer.Autosave),
		))
	}

	report.Content = contentReport(report.GameServer, report.Deploy, report.Database)

	services, serviceErrors := serviceReports(opts.Services)
	report.Services = services
	for _, message := range serviceErrors {
		appendError(&report, message)
	}

	report.Overall = OverallOK
	report.ExitCode = ExitOK
	if len(report.Errors) > 0 {
		report.Overall = OverallDegraded
		report.ExitCode = ExitDegraded
	}
	if !report.ConnectedPlayersKnown {
		report.Overall = OverallFailed
		report.ExitCode = ExitUnknownPlayers
	}
	report.Readiness = readinessReport(report)
	return report, report.ExitCode
}

func readinessReport(report Report) ReadinessReport {
	checks := map[string]string{
		"service":     "ok",
		"auth":        readinessSurface(report.Auth.Status),
		"game_server": readinessSurface(report.GameServer.Status),
		"database":    readinessSurface(report.Database.Status),
		"worker":      readinessSurface(report.Worker.Status),
	}
	status := "ok"
	if report.ConnectedPlayersKnown == false {
		status = "failed"
	} else if len(report.Errors) > 0 {
		status = "degraded"
	}
	return ReadinessReport{Status: status, Checks: checks}
}

func readinessSurface(status string) string {
	switch status {
	case "", "not_configured":
		return "not_configured"
	case "ok":
		return "ok"
	case "stale":
		return "stale"
	default:
		return "error"
	}
}

func appendError(report *Report, message string) {
	if message == "" {
		return
	}
	report.Errors = append(report.Errors, message)
}

func workerReport(deploy DeployReport, staleAfter time.Duration, now time.Time) WorkerReport {
	report := WorkerReport{
		Status:            "not_configured",
		StaleAfterSeconds: staleAfter.Seconds(),
	}
	if deploy.DataDir == "" {
		return report
	}
	report.Status = "unknown"
	if deploy.LastPollAt == nil {
		report.Error = "data-deploy has no recorded poll"
		return report
	}
	report.LastPollAt = deploy.LastPollAt
	age := nonNegativeSeconds(now.Sub(*deploy.LastPollAt))
	report.PollAgeSeconds = &age
	report.LastError = deploy.LastError
	if age > staleAfter.Seconds() {
		report.Status = "stale"
		report.Error = fmt.Sprintf(
			"data-deploy last polled %.0fs ago (budget %.0fs)",
			age, staleAfter.Seconds(),
		)
		return report
	}
	report.Status = "ok"
	return report
}

func migrationsReport(auth AuthReport, database DatabaseReport) MigrationsReport {
	report := MigrationsReport{Status: "unavailable"}
	report.CurrentVersion = database.Schema.CurrentVersion
	if report.CurrentVersion == nil {
		report.CurrentVersion = auth.Schema.CurrentVersion
	}
	if auth.Status == "ok" {
		report.LatestVersion = auth.Schema.LatestVersion
	}

	switch {
	case report.CurrentVersion == nil:
		report.Status = "unavailable"
	case report.LatestVersion == nil:
		report.Status = "unknown"
	case database.Schema.Status == "incomplete":
		report.Status = "incomplete"
	case *report.CurrentVersion < *report.LatestVersion:
		report.Status = "behind"
	case *report.CurrentVersion > *report.LatestVersion:
		report.Status = "ahead"
	default:
		report.Status = "ok"
	}
	return report
}

func autosaveReport(game GameReport, staleAfter time.Duration) AutosaveReport {
	report := AutosaveReport{
		Status: "unknown",
		Source: "game_server",
		Character: AutosaveChannel{
			Status:          "unknown",
			IntervalSeconds: game.Autosave.CharacterIntervalSeconds,
			LastSavedAt:     game.Autosave.CharacterLastSavedAt,
			AgeSeconds:      game.Autosave.CharacterAgeSeconds,
			Writes:          game.Autosave.CharacterSaves,
		},
		Town: AutosaveChannel{
			Status:          "unknown",
			IntervalSeconds: game.Autosave.TownIntervalSeconds,
			LastSavedAt:     game.Autosave.TownLastSavedAt,
			AgeSeconds:      game.Autosave.TownAgeSeconds,
			Writes:          game.Autosave.TownSaves,
		},
	}
	if game.Status != "ok" {
		return report
	}

	players := 0
	if game.ConnectedPlayers != nil {
		players = *game.ConnectedPlayers
	}
	switch {
	case players == 0:
		report.Character.Status = "idle"
	case game.Autosave.CharacterLastSavedAt == nil:
		if game.UptimeSeconds != nil && *game.UptimeSeconds <= staleAfter.Seconds() {
			report.Character.Status = "pending"
		} else {
			report.Character.Status = "stale"
		}
	case game.Autosave.CharacterAgeSeconds != nil &&
		*game.Autosave.CharacterAgeSeconds > staleAfter.Seconds():
		report.Character.Status = "stale"
	default:
		report.Character.Status = "ok"
	}

	switch {
	case game.Autosave.TownInFlight:
		report.Town.Status = "in_flight"
	case game.Autosave.TownPending:
		report.Town.Status = "pending"
	case game.Autosave.TownLastSavedAt == nil:
		report.Town.Status = "idle"
	default:
		report.Town.Status = "ok"
	}

	// Character autosave is the operator-critical channel: an active player
	// with no recent durable write is the failure that loses progress. Town
	// saves are change-driven, so pending or in-flight is normal.
	switch report.Character.Status {
	case "stale":
		report.Status = "stale"
	case "unknown":
		report.Status = "unknown"
	default:
		report.Status = "ok"
	}
	return report
}

func autosaveDetail(autosave GameAutosave) string {
	if autosave.CharacterLastSavedAt == nil {
		return "no character save has completed yet"
	}
	if autosave.CharacterAgeSeconds == nil {
		return "character save age is unknown"
	}
	return fmt.Sprintf("last character save was %.0fs ago", *autosave.CharacterAgeSeconds)
}

func contentReport(game GameReport, deploy DeployReport, database DatabaseReport) ContentReport {
	report := ContentReport{Status: "unknown", Source: "none"}
	if game.Content.Version != "" {
		version := game.Content.Version
		report.GameServerVersion = &version
	}
	if deploy.Active != nil && deploy.Active.Version != "" {
		version := deploy.Active.Version
		report.DeployVersion = &version
	}
	if database.Content.ActiveVersion != nil && *database.Content.ActiveVersion != "" {
		version := *database.Content.ActiveVersion
		report.DatabaseVersion = &version
	}

	switch {
	case report.GameServerVersion != nil:
		report.ActiveVersion = report.GameServerVersion
		report.Source = "game_server"
		report.Status = "ok"
	case report.DeployVersion != nil:
		report.ActiveVersion = report.DeployVersion
		report.Source = "deploy"
		report.Status = "ok"
	case report.DatabaseVersion != nil:
		report.ActiveVersion = report.DatabaseVersion
		report.Source = "database"
		report.Status = "ok"
	}
	return report
}

func serviceReports(services map[string]config.Service) (map[string]ServiceReport, []string) {
	reports := make(map[string]ServiceReport, len(services))
	errs := []string{}
	for name, service := range services {
		report := ServiceReport{Configured: true, PIDFile: service.PIDFile}
		record, err := proc.ReadRecord(service.PIDFile)
		switch {
		case errors.Is(err, os.ErrNotExist):
			report.Error = "not running (no pid file)"
			errs = append(errs, fmt.Sprintf("service %s is not running", name))
		case err != nil:
			report.Error = err.Error()
			errs = append(errs, fmt.Sprintf("service %s pid file is unreadable: %v", name, err))
		default:
			pid := record.PID
			report.PID = &pid
			report.Running = proc.Alive(pid)
			if !report.Running {
				report.Error = "pid file is stale; process is not running"
				errs = append(errs, fmt.Sprintf("service %s is not running", name))
			}
		}
		reports[name] = report
	}
	return reports, errs
}

func versionText(version *int) string {
	if version == nil {
		return "unknown"
	}
	return fmt.Sprintf("%d", *version)
}
