package status

import (
	"fmt"
	"io"
	"sort"
	"strings"
	"time"
)

// WriteText renders the human-readable form. The labels and ordering are part
// of the operator contract: scripts should prefer --json, but a person reading
// two snapshots can compare them line by line.
func WriteText(writer io.Writer, report Report) {
	fmt.Fprintln(writer, "RPG GODOT OPS STATUS")
	fmt.Fprintf(writer, "schema: %d\n", report.SchemaVersion)
	fmt.Fprintf(writer, "generated: %s\n", report.GeneratedAt.Format(time.RFC3339))
	fmt.Fprintf(writer, "overall: %s\n", report.Overall)
	fmt.Fprintf(writer, "liveness: %s\n", report.Liveness)
	fmt.Fprintf(writer, "readiness: %s", report.Readiness.Status)
	if len(report.Readiness.Checks) > 0 {
		keys := make([]string, 0, len(report.Readiness.Checks))
		for key := range report.Readiness.Checks {
			keys = append(keys, key)
		}
		sort.Strings(keys)
		fmt.Fprint(writer, " (")
		for index, key := range keys {
			if index > 0 {
				fmt.Fprint(writer, ", ")
			}
			fmt.Fprintf(writer, "%s=%s", key, report.Readiness.Checks[key])
		}
		fmt.Fprint(writer, ")")
	}
	fmt.Fprintln(writer)
	if report.ConnectedPlayersKnown && report.ConnectedPlayers != nil {
		fmt.Fprintf(writer, "connected players: %d", *report.ConnectedPlayers)
		if report.GameServer.MaxPlayers != nil {
			fmt.Fprintf(writer, " / %d", *report.GameServer.MaxPlayers)
		}
		fmt.Fprintln(writer)
	} else {
		fmt.Fprintln(writer, "connected players: unknown (fail closed)")
	}

	writeAuth(writer, report.Auth)
	writeGame(writer, report.GameServer)
	writeWorker(writer, report.Worker)
	writeDatabase(writer, report.Database)
	writeMigrations(writer, report.Migrations)
	writeAutosave(writer, report.Autosave)
	writeContent(writer, report.Content)
	writeDeploy(writer, report.Deploy)
	writeServices(writer, report.Services)

	fmt.Fprintf(writer, "exit: %d", report.ExitCode)
	if report.ExitCode != ExitOK {
		fmt.Fprintf(writer, " (%s)", report.Overall)
	}
	fmt.Fprintln(writer)
	if len(report.Errors) > 0 {
		fmt.Fprintln(writer, "errors:")
		for _, message := range report.Errors {
			fmt.Fprintf(writer, "  - %s\n", message)
		}
	}
}

func writeAuth(writer io.Writer, auth AuthReport) {
	fmt.Fprintf(writer, "auth: %s %s\n", auth.Status, auth.URL)
	if auth.Version != "" {
		fmt.Fprintf(writer, "  version: %s\n", auth.Version)
	}
	if auth.Database != "" {
		fmt.Fprintf(writer, "  database: %s\n", auth.Database)
	}
	fmt.Fprintf(writer, "  schema: %s current=%s latest=%s\n",
		auth.Schema.Status, intText(auth.Schema.CurrentVersion), intText(auth.Schema.LatestVersion))
	if auth.Error != "" {
		fmt.Fprintf(writer, "  error: %s\n", auth.Error)
	}
}

func writeGame(writer io.Writer, game GameReport) {
	fmt.Fprintf(writer, "game server: %s %s\n", game.Status, game.AdminAddress)
	fmt.Fprintf(writer, "  players: %s\n", intText(game.ConnectedPlayers))
	if game.MaxPlayers != nil {
		fmt.Fprintf(writer, "  max players: %d\n", *game.MaxPlayers)
	}
	if game.Connections != nil {
		fmt.Fprintf(writer, "  connections: %d\n", *game.Connections)
	}
	if game.Build != "" {
		fmt.Fprintf(writer, "  build: %s protocol=%s\n", game.Build, intText(game.Protocol))
	}
	if game.ServerID != "" {
		fmt.Fprintf(writer, "  server id: %s\n", game.ServerID)
	}
	if game.PID != nil {
		fmt.Fprintf(writer, "  pid: %d\n", *game.PID)
	}
	if game.UptimeSeconds != nil {
		fmt.Fprintf(writer, "  uptime: %.1fs\n", *game.UptimeSeconds)
	}
	fmt.Fprintf(writer, "  content: %s %s\n", game.Content.Status, contentVersionText(game.Content))
	if game.TownRestored != nil {
		fmt.Fprintf(writer, "  town restored: %t\n", *game.TownRestored)
	}
	if game.Error != "" {
		fmt.Fprintf(writer, "  error: %s\n", game.Error)
	}
}

func writeWorker(writer io.Writer, worker WorkerReport) {
	fmt.Fprintf(writer, "worker: %s\n", worker.Status)
	if worker.LastPollAt != nil {
		fmt.Fprintf(writer, "  last poll: %s", worker.LastPollAt.Format(time.RFC3339))
		if worker.PollAgeSeconds != nil {
			fmt.Fprintf(writer, " (%.0fs ago)", *worker.PollAgeSeconds)
		}
		fmt.Fprintln(writer)
	}
	if worker.StaleAfterSeconds > 0 {
		fmt.Fprintf(writer, "  stale after: %.0fs\n", worker.StaleAfterSeconds)
	}
	if worker.LastError != "" {
		fmt.Fprintf(writer, "  last error: %s\n", worker.LastError)
	}
	if worker.Error != "" {
		fmt.Fprintf(writer, "  error: %s\n", worker.Error)
	}
}

func writeDatabase(writer io.Writer, database DatabaseReport) {
	fmt.Fprintf(writer, "database: %s", database.Status)
	if database.Path != "" {
		fmt.Fprintf(writer, " %s", database.Path)
	}
	fmt.Fprintln(writer)
	fmt.Fprintf(writer, "  schema: %s current=%s latest=%s\n",
		database.Schema.Status,
		intText(database.Schema.CurrentVersion),
		intText(database.Schema.LatestVersion))
	fmt.Fprintf(writer, "  content: %s %s\n",
		database.Content.Status, stringText(database.Content.ActiveVersion))
	fmt.Fprintf(writer, "  autosave: characters=%s town=%s leases=%d living=%d\n",
		timeText(database.Autosave.LastCharacterSaveAt),
		timeText(database.Autosave.LastTownSaveAt),
		database.Autosave.ActiveLeases,
		database.Autosave.LivingCharacters)
	if database.Error != "" {
		fmt.Fprintf(writer, "  error: %s\n", database.Error)
	}
}

func writeMigrations(writer io.Writer, migrations MigrationsReport) {
	fmt.Fprintf(writer, "migrations: %s current=%s latest=%s\n",
		migrations.Status,
		intText(migrations.CurrentVersion),
		intText(migrations.LatestVersion))
}

func writeAutosave(writer io.Writer, autosave AutosaveReport) {
	fmt.Fprintf(writer, "autosave: %s source=%s\n", autosave.Status, autosave.Source)
	fmt.Fprintf(writer, "  characters: %s interval=%.0fs last=%s writes=%d\n",
		autosave.Character.Status,
		autosave.Character.IntervalSeconds,
		timeText(autosave.Character.LastSavedAt),
		autosave.Character.Writes)
	fmt.Fprintf(writer, "  town: %s interval=%.0fs last=%s writes=%d\n",
		autosave.Town.Status,
		autosave.Town.IntervalSeconds,
		timeText(autosave.Town.LastSavedAt),
		autosave.Town.Writes)
}

func writeContent(writer io.Writer, content ContentReport) {
	fmt.Fprintf(writer, "content: %s active=%s source=%s\n",
		content.Status, stringText(content.ActiveVersion), content.Source)
	if content.GameServerVersion != nil {
		fmt.Fprintf(writer, "  game server: %s\n", *content.GameServerVersion)
	}
	if content.DeployVersion != nil {
		fmt.Fprintf(writer, "  deploy: %s\n", *content.DeployVersion)
	}
	if content.DatabaseVersion != nil {
		fmt.Fprintf(writer, "  database: %s\n", *content.DatabaseVersion)
	}
}

func writeDeploy(writer io.Writer, deploy DeployReport) {
	fmt.Fprintf(writer, "deploy: %s", deploy.Status)
	if deploy.DataDir != "" {
		fmt.Fprintf(writer, " %s", deploy.DataDir)
	}
	fmt.Fprintln(writer)
	fmt.Fprintf(writer, "  sequence: %d\n", deploy.Sequence)
	writePack(writer, "active", deploy.Active)
	writePack(writer, "previous", deploy.Previous)
	if deploy.MainOutcome != "" {
		fmt.Fprintf(writer, "  main outcome: %s\n", deploy.MainOutcome)
	}
	if len(deploy.Staged) == 0 {
		fmt.Fprintln(writer, "  staged: none")
	} else {
		fmt.Fprintln(writer, "  staged:")
		for _, pack := range deploy.Staged {
			fmt.Fprintf(writer, "    %s: %s commit %s valid=%t\n",
				pack.Branch, pack.Version, shortCommit(pack.Commit), pack.Valid)
		}
	}
	if deploy.LastPollAt != nil {
		fmt.Fprintf(writer, "  last poll: %s\n", deploy.LastPollAt.Format(time.RFC3339))
	}
	if deploy.LastError != "" {
		fmt.Fprintf(writer, "  last error: %s\n", deploy.LastError)
	}
	if deploy.Error != "" {
		fmt.Fprintf(writer, "  error: %s\n", deploy.Error)
	}
}

func writePack(writer io.Writer, label string, pack *DeployPack) {
	if pack == nil {
		fmt.Fprintf(writer, "  %s: none\n", label)
		return
	}
	fmt.Fprintf(writer, "  %s: %s commit %s valid=%t\n",
		label, pack.Version, shortCommit(pack.Commit), pack.Valid)
	if pack.ActivatedAt != nil {
		fmt.Fprintf(writer, "    activated: %s\n", pack.ActivatedAt.Format(time.RFC3339))
	}
}

func writeServices(writer io.Writer, services map[string]ServiceReport) {
	if len(services) == 0 {
		fmt.Fprintln(writer, "services: none configured")
		return
	}
	names := make([]string, 0, len(services))
	for name := range services {
		names = append(names, name)
	}
	sort.Strings(names)
	fmt.Fprintln(writer, "services:")
	for _, name := range names {
		service := services[name]
		state := "stopped"
		if service.Running {
			state = "running"
		}
		fmt.Fprintf(writer, "  %s: %s", name, state)
		if service.PID != nil {
			fmt.Fprintf(writer, " pid=%d", *service.PID)
		}
		if service.Error != "" {
			fmt.Fprintf(writer, " (%s)", service.Error)
		}
		fmt.Fprintln(writer)
	}
}

func intText(value *int) string {
	if value == nil {
		return "unknown"
	}
	return fmt.Sprintf("%d", *value)
}

func stringText(value *string) string {
	if value == nil || *value == "" {
		return "none"
	}
	return *value
}

func timeText(value *time.Time) string {
	if value == nil {
		return "never"
	}
	return value.UTC().Format(time.RFC3339)
}

func contentVersionText(content ContentVersion) string {
	parts := []string{}
	if content.Version != "" {
		parts = append(parts, content.Version)
	}
	if content.SourceCommit != "" && content.SourceCommit != "local" {
		parts = append(parts, "commit="+shortCommit(content.SourceCommit))
	}
	if len(parts) == 0 {
		return "unknown"
	}
	return strings.Join(parts, " ")
}

func shortCommit(commit string) string {
	if len(commit) > 12 {
		return commit[:12]
	}
	if commit == "" {
		return "unknown"
	}
	return commit
}
