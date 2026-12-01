// Package cli is the ops command-line surface.
package cli

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/services/observability/alert"
	"github.com/bestusecase/rpg-godot/services/observability/email"
	"github.com/bestusecase/rpg-godot/services/observability/logging"
	"github.com/bestusecase/rpg-godot/services/ops/internal/backup"
	"github.com/bestusecase/rpg-godot/services/ops/internal/config"
	"github.com/bestusecase/rpg-godot/services/ops/internal/control"
	"github.com/bestusecase/rpg-godot/services/ops/internal/deploy"
	"github.com/bestusecase/rpg-godot/services/ops/internal/status"
)

// Environment names for operational email alerts.
const (
	EnvAlertEmail     = "RPG_ALERT_EMAIL"
	EnvAlertStateFile = "RPG_ALERT_STATE_FILE"
	EnvAlertWindow    = "RPG_ALERT_DEDUPE_WINDOW"
)

// Run executes one command and returns the process exit code. It never calls
// os.Exit so tests can drive the real argument parser and output renderers.
func Run(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	command := "status"
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		command = args[0]
		args = args[1:]
	}
	logger := logging.New("rpg-godot-ops", stderr, logging.LevelFromEnv())
	alerts := newAlertManager(logger)

	flags := flag.NewFlagSet("ops", flag.ContinueOnError)
	flags.SetOutput(stderr)

	var (
		configPath    = flags.String("config", "", "ops JSON config (env "+config.EnvConfig+")")
		jsonOutput    = flags.Bool("json", false, "print machine-readable JSON")
		authURL       = flags.String("auth-url", "", "auth base URL (env "+config.EnvAuthURL+")")
		gameAdmin     = flags.String("game-admin", "", "game admin loopback address (env "+config.EnvGameAdmin+")")
		databasePath  = flags.String("db", "", "auth SQLite path (env "+config.EnvDatabasePath+")")
		deployDir     = flags.String("deploy-data-dir", "", "data-deploy data directory (env "+config.EnvDeployDataDir+")")
		deployBinary  = flags.String("deploy-binary", "", "data-deploy executable (env "+config.EnvDeployBinary+")")
		workerStale   = flags.String("worker-stale-after", "", "data-deploy poll freshness budget")
		autosaveStale = flags.String("autosave-stale-after", "", "character autosave freshness budget")
		force         = flags.Bool("force", false, "force-kill a service that ignores graceful stop")
		showVersion   = flags.Bool("version", false, "print version and exit")
		yes           = flags.Bool("yes", false, "confirm a destructive code deploy or recovery")
		releaseDir    = flags.String("release-dir", "", "verified release directory (env "+config.EnvReleaseDir+")")
		manifestPath  = flags.String("manifest", "", "release manifest path (default <release-dir>/release-manifest.json)")
		serverFile    = flags.String("server-artifact", "", "server artifact override")
		authFile      = flags.String("auth-artifact", "", "auth/portal artifact override")
		serverBinary  = flags.String("server-binary", "", "installed game server path")
		authBinary    = flags.String("auth-binary", "", "installed auth/portal path")
		snapshotDir   = flags.String("snapshot-dir", "", "SQLite snapshot directory")
		backupDir     = flags.String("backup-dir", "", "previous build backup directory")
		journalPath   = flags.String("journal", "", "deploy journal path")
		authUnit      = flags.String("auth-unit", "", "systemd auth unit")
		gameUnit      = flags.String("game-unit", "", "systemd game unit")
		deployTimeout = flags.String("deploy-timeout", "", "overall deploy budget")
		autosaveWait  = flags.String("autosave-timeout", "", "autosave quiescence budget")
		healthWait    = flags.String("health-timeout", "", "post-deploy health budget")
		expectBuild   = flags.String("expected-build", "", "expected game build override")
		expectProto   = flags.Int("expected-protocol", 0, "expected game protocol override")
		expectContent = flags.String("expected-content-version", "", "expected content version override")
		backupWork    = flags.String("backup-work-dir", "", "encrypted backup work directory")
		backupDest    = flags.String("backup-destination", "", "backup destination (local or s3)")
		backupLocal   = flags.String("backup-local-dir", "", "local backup destination directory")
		backupKey     = flags.String("backup-key-file", "", "backup encryption key file")
		backupKeep    = flags.Int("backup-retention-days", 0, "backup retention in days (default 30)")
		backupFrom    = flags.String("backup-from", "", "named or local backup for restore-drill")
		backupAlert   = flags.String("backup-alert-webhook", "", "backup failure alert webhook URL")
		notify        = flags.Bool("notify", false, "raise/recover email alerts while collecting status")

		adminActor          = flags.String("actor", "", "acting administrator email for audit (env "+EnvAdminActor+")")
		adminReason         = flags.String("reason", "", "operator reason recorded in the admin audit row")
		adminRole           = flags.String("role", "", "administrator role for grant (owner or operator)")
		adminNote           = flags.String("note", "", "free-form administrator grant note")
		adminResetLinkFile  = flags.String("reset-link-file", "", "write a forced password-reset code to this 0600 file")
		adminRevokeSessions = flags.Bool("revoke-sessions", false, "revoke all account sessions during recovery")
		adminKeepSessions   = flags.Bool("keep-sessions", false, "keep account sessions during recovery")
		adminForceReset     = flags.Bool("force-reset", false, "issue a single-use password-reset code")
		adminVerifyEmail    = flags.Bool("verify-email", false, "mark the account email verified during recovery")
		adminIncludeRevoked = flags.Bool("include-revoked", false, "include revoked administrator grants")
		adminLimit          = flags.Int("limit", 50, "maximum rows for admin list commands")
	)
	flags.Usage = func() { writeUsage(stderr) }

	// Go's flag package stops at the first positional argument. Operators
	// naturally write `ops start auth --config ops.json`, so split flags from
	// positionals first and let flags appear on either side of the service or
	// deploy target.
	flagArgs, positional := splitArgs(args, map[string]bool{
		"json": true, "force": true, "version": true, "yes": true, "h": true, "help": true,
		"notify": true, "include-revoked": true, "revoke-sessions": true,
		"keep-sessions": true, "force-reset": true, "verify-email": true,
	})
	if err := flags.Parse(flagArgs); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return status.ExitOK
		}
		return status.ExitUsage
	}
	if *showVersion || command == "version" {
		fmt.Fprintln(stdout, Version)
		return status.ExitOK
	}
	if command == "help" {
		writeUsage(stdout)
		return status.ExitOK
	}

	overrides := config.Overrides{
		Status: config.Status{
			AuthURL:            *authURL,
			GameAdmin:          *gameAdmin,
			DatabasePath:       *databasePath,
			DeployDataDir:      *deployDir,
			DeployBinary:       *deployBinary,
			WorkerStaleAfter:   *workerStale,
			AutosaveStaleAfter: *autosaveStale,
		},
		Deployment: config.Deployment{
			ReleaseDir:      *releaseDir,
			ManifestPath:    *manifestPath,
			ServerArtifact:  *serverFile,
			AuthArtifact:    *authFile,
			ServerBinary:    *serverBinary,
			AuthBinary:      *authBinary,
			SnapshotDir:     *snapshotDir,
			BackupDir:       *backupDir,
			JournalPath:     *journalPath,
			AuthService:     *authUnit,
			GameService:     *gameUnit,
			DeployTimeout:   *deployTimeout,
			AutosaveTimeout: *autosaveWait,
			HealthTimeout:   *healthWait,
		},
		Backup: config.Backup{
			WorkDir:         *backupWork,
			Destination:     *backupDest,
			LocalDir:        *backupLocal,
			KeyFile:         *backupKey,
			RetentionDays:   *backupKeep,
			AlertWebhookURL: *backupAlert,
		},
	}
	cfg, err := config.Load(*configPath, overrides)
	if err != nil {
		fmt.Fprintf(stderr, "ops: %v\n", err)
		return status.ExitUsage
	}

	switch command {
	case "status":
		if len(positional) != 0 {
			fmt.Fprintf(stderr, "ops status: unexpected argument %q\n", positional[0])
			return status.ExitUsage
		}
		report, code := status.Collect(ctx, status.Options{
			Status:   cfg.Status,
			Services: cfg.Services,
		})
		if *notify {
			notifyStatus(ctx, report, code, alerts, logger)
		}
		logger.Info("status_collected",
			"overall", report.Overall,
			"exit_code", code,
			"connected_players_known", report.ConnectedPlayersKnown,
		)
		if *jsonOutput {
			if err := writeJSON(stdout, report); err != nil {
				fmt.Fprintf(stderr, "ops: encode status: %v\n", err)
				return status.ExitUsage
			}
		} else {
			status.WriteText(stdout, report)
		}
		return code
	case "start", "stop", "restart":
		if len(positional) != 1 {
			fmt.Fprintf(stderr, "ops %s: exactly one service name is required\n", command)
			return status.ExitUsage
		}
		return runControl(ctx, command, positional[0], cfg, *force, *jsonOutput, stdout, stderr)
	case "deploy":
		return runDeploy(ctx, positional, cfg, deployFlags{
			confirm:         *yes,
			json:            *jsonOutput,
			expectedBuild:   *expectBuild,
			expectedProto:   *expectProto,
			expectedContent: *expectContent,
		}, alerts, logger, stdout, stderr)
	case "backup":
		return runBackup(ctx, positional, cfg, backupFlags{
			json: *jsonOutput,
			from: *backupFrom,
		}, alerts, logger, stdout, stderr)
	case "alert":
		return runAlert(ctx, positional, alerts, *jsonOutput, stdout, stderr)
	case "admin":
		return runAdmin(ctx, positional, cfg, adminFlags{
			actor:          *adminActor,
			reason:         *adminReason,
			role:           *adminRole,
			note:           *adminNote,
			resetLinkFile:  *adminResetLinkFile,
			revokeSessions: *adminRevokeSessions,
			keepSessions:   *adminKeepSessions,
			forceReset:     *adminForceReset,
			verifyEmail:    *adminVerifyEmail,
			includeRevoked: *adminIncludeRevoked,
			limit:          *adminLimit,
			backupFrom:     *backupFrom,
			json:           *jsonOutput,
			confirm:        *yes,
			force:          *force,
		}, alerts, logger, stdout, stderr)
	case "rollback":
		if len(positional) > 1 {
			fmt.Fprintf(stderr, "ops rollback: unexpected argument %q\n", positional[1])
			return status.ExitUsage
		}
		if len(positional) == 1 && positional[0] != "content" {
			fmt.Fprintf(stderr, "ops rollback: unknown target %q (want content)\n", positional[0])
			return status.ExitUsage
		}
		output, err := control.RollbackContent(
			ctx, cfg.Status.DeployDataDir, cfg.Status.DeployBinary, *jsonOutput,
		)
		if err != nil {
			fmt.Fprintf(stderr, "ops rollback: %v\n", err)
			return status.ExitControlFailed
		}
		_, _ = stdout.Write(output)
		return status.ExitOK
	default:
		fmt.Fprintf(stderr, "ops: unknown command %q\n\n", command)
		writeUsage(stderr)
		return status.ExitUsage
	}
}

// Version is replaced by -ldflags at release time.
var Version = "dev"

func runControl(
	ctx context.Context,
	action, name string,
	cfg config.Config,
	force, jsonOutput bool,
	stdout, stderr io.Writer,
) int {
	if len(cfg.Services) == 0 {
		fmt.Fprintln(stderr, "ops: no services configured; pass --config with a services map")
		return status.ExitUsage
	}
	manager := control.New(cfg.Services)

	var (
		result control.Result
		err    error
	)
	switch action {
	case "start":
		result, err = manager.Start(ctx, name)
	case "stop":
		result, err = manager.Stop(ctx, name, force)
	case "restart":
		result, err = manager.Restart(ctx, name, force)
	}
	if err != nil {
		fmt.Fprintf(stderr, "ops %s %s: %v\n", action, name, err)
		return status.ExitControlFailed
	}

	if jsonOutput {
		if err := writeJSON(stdout, result); err != nil {
			fmt.Fprintf(stderr, "ops: encode result: %v\n", err)
			return status.ExitUsage
		}
		return status.ExitOK
	}
	switch {
	case result.AlreadyRunning:
		fmt.Fprintf(stdout, "%s: already running (pid %d)\n", name, deref(result.PID))
	case result.AlreadyStopped:
		fmt.Fprintf(stdout, "%s: already stopped\n", name)
	default:
		state := "stopped"
		if result.Running {
			state = "running"
		}
		fmt.Fprintf(stdout, "%s: %s %s (pid %d)\n", name, action, state, deref(result.PID))
		if result.Forced {
			fmt.Fprintln(stdout, "  forced kill was required")
		}
	}
	return status.ExitOK
}

type deployFlags struct {
	confirm         bool
	json            bool
	expectedBuild   string
	expectedProto   int
	expectedContent string
}

type backupFlags struct {
	json bool
	from string
}

func runBackup(
	ctx context.Context,
	positional []string,
	cfg config.Config,
	flags backupFlags,
	alerts *alert.Manager,
	logger *slog.Logger,
	stdout, stderr io.Writer,
) int {
	target := "create"
	if len(positional) > 0 {
		target = positional[0]
		positional = positional[1:]
	}
	if len(positional) > 0 {
		fmt.Fprintf(stderr, "ops backup %s: unexpected argument %q\n", target, positional[0])
		return status.ExitUsage
	}
	switch target {
	case "create", "now":
		target = "create"
	case "restore-drill":
	default:
		fmt.Fprintf(stderr, "ops backup: unknown target %q (want create or restore-drill)\n", target)
		return status.ExitUsage
	}

	manager, err := newBackupManager(cfg, stderr, alerts)
	if err != nil {
		fmt.Fprintf(stderr, "ops backup: %v\n", err)
		return status.ExitUsage
	}
	runCtx, cancel := context.WithTimeout(ctx, cfg.Deployment.Backup.BackupBudget())
	defer cancel()

	var report backup.Report
	switch target {
	case "restore-drill":
		report = manager.RestoreDrill(runCtx, flags.from)
	default:
		report = manager.Create(runCtx)
	}
	logger.Info("backup_finished",
		"operation", report.Operation,
		"status", report.Status,
		"exit_code", report.ExitCode,
		"destination", report.Destination,
	)
	if report.ExitCode == 0 && alerts != nil {
		fingerprint := "rpg-godot-backup/" + report.Operation + "_failed"
		_, _ = alerts.Recover(runCtx, fingerprint, "backup completed successfully")
	}
	if err := writeBackupReport(stdout, report, flags.json); err != nil {
		fmt.Fprintf(stderr, "ops backup: %v\n", err)
		return status.ExitUsage
	}
	return report.ExitCode
}

func newBackupManager(
	cfg config.Config,
	logWriter io.Writer,
	alerts *alert.Manager,
) (*backup.Manager, error) {
	settings := cfg.Deployment.Backup
	return backup.New(backup.Options{
		DatabasePath: cfg.Status.DatabasePath,
		WorkDir:      settings.WorkDir,
		Destination:  settings.Destination,
		LocalDir:     settings.LocalDir,
		S3: backup.S3Options{
			Endpoint:  settings.S3.Endpoint,
			Region:    settings.S3.Region,
			Bucket:    settings.S3.Bucket,
			Prefix:    settings.S3.Prefix,
			PathStyle: settings.S3.PathStyle,
		},
		KeyFile:         settings.KeyFile,
		RetentionDays:   settings.RetentionDays,
		AlertWebhookURL: settings.AlertWebhookURL,
		AlertCommand:    settings.AlertCommand,
		LogWriter:       logWriter,
		EmailAlerter:    alerts,
	})
}

func writeBackupReport(writer io.Writer, report backup.Report, jsonOutput bool) error {
	if jsonOutput {
		return writeJSON(writer, report)
	}
	fmt.Fprintf(writer, "backup %s: %s\n", report.Operation, report.Status)
	if report.Backup != "" {
		fmt.Fprintf(writer, "  object:      %s\n", report.Backup)
	}
	if report.Destination != "" {
		fmt.Fprintf(writer, "  destination: %s\n", report.Destination)
	}
	if report.KeyID != "" {
		fmt.Fprintf(writer, "  key_id:      %s\n", report.KeyID)
	}
	if report.EncryptedSize > 0 {
		fmt.Fprintf(writer, "  encrypted:   %d bytes\n", report.EncryptedSize)
	}
	if report.Operation == "backup" {
		fmt.Fprintf(writer, "  retention:   %d days, kept %d, deleted %d\n",
			report.RetentionDays, report.RetentionKept, len(report.RetentionDeleted))
		for _, name := range report.RetentionDeleted {
			fmt.Fprintf(writer, "  rotated out: %s\n", name)
		}
	}
	if report.TargetDatabase != "" {
		fmt.Fprintf(writer, "  target:      %s\n", report.TargetDatabase)
	}
	if report.SafetyBackup != "" {
		fmt.Fprintf(writer, "  safety copy: %s\n", report.SafetyBackup)
	}
	if report.Restored != nil {
		restored := report.Restored
		fmt.Fprintf(writer, "  scratch:     %t live: %t (schema %d, %d bytes)\n",
			restored.ScratchRestore, restored.Live, restored.DatabaseSchemaVersion, restored.DatabaseSize)
		fmt.Fprintf(writer, "  accounts:    %d\n", restored.Counts.Accounts)
		fmt.Fprintf(writer, "  characters:  %d\n", restored.Counts.Characters)
		fmt.Fprintf(writer, "  dead archive: %d\n", restored.Counts.DeadCharacters)
		fmt.Fprintf(writer, "  town state:  %d\n", restored.Counts.WorldState)
		fmt.Fprintf(writer, "  content:     %s\n", restored.ContentVersion)
	}
	for _, message := range report.Errors {
		fmt.Fprintf(writer, "  error: %s\n", message)
	}
	return nil
}

func runDeploy(
	ctx context.Context,
	positional []string,
	cfg config.Config,
	flags deployFlags,
	alerts *alert.Manager,
	logger *slog.Logger,
	stdout, stderr io.Writer,
) int {
	if len(positional) == 0 {
		fmt.Fprintln(stderr, "ops deploy: a target is required (code, recover, or status)")
		return status.ExitUsage
	}
	target := positional[0]
	positional = positional[1:]
	if len(positional) != 0 {
		fmt.Fprintf(stderr, "ops deploy %s: unexpected argument %q\n", target, positional[0])
		return status.ExitUsage
	}

	switch target {
	case "code":
		return runDeployCode(ctx, cfg, flags, alerts, logger, stdout, stderr)
	case "recover":
		return runDeployRecover(ctx, cfg, flags, alerts, logger, stdout, stderr)
	case "status":
		return runDeployStatus(cfg, flags.json, stdout, stderr)
	default:
		fmt.Fprintf(stderr, "ops deploy: unknown target %q (want code, recover, or status)\n", target)
		return status.ExitUsage
	}
}

func runDeployCode(
	ctx context.Context,
	cfg config.Config,
	flags deployFlags,
	alerts *alert.Manager,
	logger *slog.Logger,
	stdout, stderr io.Writer,
) int {
	release, err := deploy.LoadRelease(
		cfg.Deployment.ReleaseDir,
		cfg.Deployment.ManifestPath,
		cfg.Deployment.ServerArtifact,
		cfg.Deployment.AuthArtifact,
	)
	if err != nil {
		fmt.Fprintf(stderr, "ops deploy code: %v\n", err)
		return status.ExitUsage
	}
	if flags.expectedBuild != "" {
		release.Expected.Build = flags.expectedBuild
	}
	if flags.expectedProto > 0 {
		release.Expected.Protocol = flags.expectedProto
	}
	if flags.expectedContent != "" {
		release.Expected.ContentVersion = flags.expectedContent
	}

	var backupManager deploy.OffsiteBackup
	if flags.confirm {
		manager, managerErr := newBackupManager(cfg, stderr, alerts)
		if managerErr != nil {
			fmt.Fprintf(stderr, "ops deploy code: %v\n", managerErr)
			return status.ExitUsage
		}
		backupManager = manager
	}

	instance, err := deploy.New(deploy.Options{
		Status:     cfg.Status,
		Deployment: cfg.Deployment,
		Release:    release,
		Confirm:    flags.confirm,
		Backup:     backupManager,
		Alerter:    alerts,
	})
	if err != nil {
		fmt.Fprintf(stderr, "ops deploy code: %v\n", err)
		return status.ExitUsage
	}
	runCtx, cancel := context.WithTimeout(ctx, cfg.Deployment.DeployBudget())
	defer cancel()
	report := instance.Run(runCtx)
	logger.Info("deploy_finished",
		"operation", report.Operation,
		"status", report.Status,
		"stage", report.Stage,
		"exit_code", report.ExitCode,
	)
	if err := writeDeployReport(stdout, report, flags.json); err != nil {
		fmt.Fprintf(stderr, "ops deploy code: %v\n", err)
		return status.ExitUsage
	}
	return report.ExitCode
}

func runDeployRecover(
	ctx context.Context,
	cfg config.Config,
	flags deployFlags,
	alerts *alert.Manager,
	logger *slog.Logger,
	stdout, stderr io.Writer,
) int {
	instance, err := deploy.New(deploy.Options{
		Status:     cfg.Status,
		Deployment: cfg.Deployment,
		Confirm:    flags.confirm,
		Alerter:    alerts,
	})
	if err != nil {
		fmt.Fprintf(stderr, "ops deploy recover: %v\n", err)
		return status.ExitUsage
	}
	runCtx, cancel := context.WithTimeout(ctx, cfg.Deployment.DeployBudget())
	defer cancel()
	report := instance.Recover(runCtx)
	logger.Info("deploy_recover_finished",
		"operation", report.Operation,
		"status", report.Status,
		"stage", report.Stage,
		"exit_code", report.ExitCode,
	)
	if err := writeDeployReport(stdout, report, flags.json); err != nil {
		fmt.Fprintf(stderr, "ops deploy recover: %v\n", err)
		return status.ExitUsage
	}
	return report.ExitCode
}

func runDeployStatus(
	cfg config.Config,
	jsonOutput bool,
	stdout, stderr io.Writer,
) int {
	entries, err := deploy.ReadJournal(cfg.Deployment.JournalPath)
	if err != nil {
		fmt.Fprintf(stderr, "ops deploy status: %v\n", err)
		return status.ExitUsage
	}
	operation, operationEntries, ok := deploy.LatestOperation(entries)
	if jsonOutput {
		document := struct {
			Journal   string                `json:"journal"`
			Operation string                `json:"operation,omitempty"`
			Entries   []deploy.JournalEntry `json:"entries"`
		}{
			Journal:   cfg.Deployment.JournalPath,
			Operation: operation,
			Entries:   operationEntries,
		}
		if document.Entries == nil {
			document.Entries = []deploy.JournalEntry{}
		}
		if err := writeJSON(stdout, document); err != nil {
			fmt.Fprintf(stderr, "ops deploy status: %v\n", err)
			return status.ExitUsage
		}
		return status.ExitOK
	}
	if !ok {
		fmt.Fprintf(stdout, "no deploy operation recorded in %s\n", cfg.Deployment.JournalPath)
		return status.ExitOK
	}
	fmt.Fprintf(stdout, "operation: %s\n", operation)
	for _, entry := range operationEntries {
		fmt.Fprintf(stdout, "  %s  %-12s %-10s %s\n",
			entry.At.Format(time.RFC3339), entry.Stage, entry.Action, entry.Detail)
	}
	return status.ExitOK
}

func writeDeployReport(writer io.Writer, report deploy.Report, jsonOutput bool) error {
	if jsonOutput {
		return writeJSON(writer, report)
	}
	fmt.Fprintf(writer, "deploy %s: %s (stage %s)\n", report.Operation, report.Status, report.Stage)
	if report.ConnectedPlayersKnown && report.ConnectedPlayers != nil {
		fmt.Fprintf(writer, "  connected players: %d\n", *report.ConnectedPlayers)
	} else if report.Status == deploy.StatusRefused {
		fmt.Fprintln(writer, "  connected players: unknown (treated as occupied)")
	}
	if report.Previous != nil {
		fmt.Fprintf(writer, "  previous: build=%s protocol=%d content=%s\n",
			report.Previous.Build, report.Previous.Protocol, report.Previous.ContentVersion)
	}
	if report.Target != nil {
		fmt.Fprintf(writer, "  target:   build=%s protocol=%d content=%s\n",
			report.Target.Build, report.Target.Protocol, report.Target.ContentVersion)
	}
	if report.Snapshot != "" {
		fmt.Fprintf(writer, "  snapshot: %s\n", report.Snapshot)
	}
	if report.Backup != "" {
		fmt.Fprintf(writer, "  backup:   %s (%s, key %s)\n",
			report.Backup, report.BackupDestination, report.BackupKeyID)
	}
	if report.Database != "" {
		fmt.Fprintf(writer, "  database: %s\n", report.Database)
	}
	if report.Journal != "" {
		fmt.Fprintf(writer, "  journal:  %s\n", report.Journal)
	}
	for _, message := range report.Errors {
		fmt.Fprintf(writer, "  error: %s\n", message)
	}
	return nil
}

func deref(value *int) int {
	if value == nil {
		return 0
	}
	return *value
}

func newAlertManager(logger *slog.Logger) *alert.Manager {
	provider, err := email.FromEnv()
	if err != nil {
		logger.Warn("alert_config_invalid", "error", err)
		return nil
	}
	recipient := firstNonEmpty(os.Getenv(EnvAlertEmail), os.Getenv("RPG_OPS_ALERT_EMAIL"))
	statePath := firstNonEmpty(os.Getenv(EnvAlertStateFile), os.Getenv("RPG_OPS_ALERT_STATE_FILE"))
	if statePath == "" && recipient != "" {
		statePath = config.DefaultAlertStateFile
	}
	window := alert.DefaultDedupeWindow
	if raw := strings.TrimSpace(os.Getenv(EnvAlertWindow)); raw != "" {
		parsed, err := time.ParseDuration(raw)
		if err != nil {
			logger.Warn("alert_config_invalid", "error", "parse "+EnvAlertWindow+": "+err.Error())
			return nil
		}
		window = parsed
	}
	manager, err := alert.New(alert.Options{
		Service:      "rpg-godot-ops",
		Recipient:    recipient,
		From:         firstNonEmpty(os.Getenv(email.EnvSMTPFrom), recipient),
		Provider:     provider,
		Logger:       logger,
		StatePath:    statePath,
		DedupeWindow: window,
	})
	if err != nil {
		logger.Warn("alert_config_invalid", "error", err)
		return nil
	}
	return manager
}

// notifyStatus turns one health snapshot into deduplicated alerts. Every
// healthy probe recovers the crash/auth-error lanes so a crash loop produces
// one failure message and one recovery message, not one pair per restart.
func notifyStatus(
	ctx context.Context,
	report status.Report,
	code int,
	alerts *alert.Manager,
	logger *slog.Logger,
) {
	if alerts == nil {
		return
	}
	if code == status.ExitOK {
		recoveries := []string{}
		if report.Auth.Status == "ok" {
			recoveries = append(recoveries,
				"rpg-godot-auth/crash",
				"rpg-godot-auth/auth_error",
				"rpg-godot-auth/panic",
			)
		}
		if report.GameServer.Status == "ok" {
			recoveries = append(recoveries, "rpg-godot-server/crash")
		}
		if report.Worker.Status == "ok" {
			recoveries = append(recoveries, "rpg-godot-deploy/crash")
		}
		recoveries = append(recoveries, "rpg-godot-ops/health_degraded")
		for _, fingerprint := range recoveries {
			_, _ = alerts.Recover(ctx, fingerprint, "healthcheck is healthy")
		}
		return
	}

	message := strings.Join(report.Errors, "; ")
	if strings.TrimSpace(message) == "" {
		message = "healthcheck is " + report.Overall
	}
	_, err := alerts.Raise(ctx, alert.Event{
		Event:       "health_degraded",
		Service:     "rpg-godot-ops",
		Severity:    "error",
		Message:     message,
		Fingerprint: "rpg-godot-ops/health_degraded",
		Data: map[string]string{
			"overall":   report.Overall,
			"exit_code": fmt.Sprint(code),
		},
	})
	if err != nil {
		logger.Warn("alert_raise_failed", "error", err)
	}
}

func runAlert(
	ctx context.Context,
	positional []string,
	alerts *alert.Manager,
	jsonOutput bool,
	stdout, stderr io.Writer,
) int {
	if len(positional) < 2 {
		fmt.Fprintln(stderr, "ops alert: want `alert crash <service>` or `alert recover <service> [event]`")
		return status.ExitUsage
	}
	action := positional[0]
	service := positional[1]
	eventName := "crash"
	if action == "recover" && len(positional) >= 3 {
		eventName = positional[2]
	}
	if len(positional) > 3 {
		fmt.Fprintf(stderr, "ops alert: unexpected argument %q\n", positional[3])
		return status.ExitUsage
	}
	if alerts == nil {
		fmt.Fprintln(stderr, "ops alert: alerting is not configured")
		return status.ExitControlFailed
	}

	fingerprint := alert.Fingerprint(service, eventName)
	var (
		changed bool
		err     error
	)
	switch action {
	case "crash":
		changed, err = alerts.Raise(ctx, alert.Event{
			Event:       eventName,
			Service:     service,
			Severity:    "error",
			Message:     "unit " + service + " entered a failed state",
			Fingerprint: fingerprint,
			Data:        map[string]string{"source": "systemd OnFailure"},
		})
	case "recover":
		changed, err = alerts.Recover(ctx, fingerprint, "unit "+service+" is healthy again")
	default:
		fmt.Fprintf(stderr, "ops alert: unknown action %q (want crash or recover)\n", action)
		return status.ExitUsage
	}
	if err != nil {
		fmt.Fprintf(stderr, "ops alert: %v\n", err)
		return status.ExitControlFailed
	}

	if jsonOutput {
		if err := writeJSON(stdout, struct {
			Status      string `json:"status"`
			Action      string `json:"action"`
			Service     string `json:"service"`
			Event       string `json:"event"`
			Fingerprint string `json:"fingerprint"`
			Changed     bool   `json:"changed"`
		}{
			Status:      "ok",
			Action:      action,
			Service:     service,
			Event:       eventName,
			Fingerprint: fingerprint,
			Changed:     changed,
		}); err != nil {
			fmt.Fprintf(stderr, "ops alert: %v\n", err)
			return status.ExitUsage
		}
		return status.ExitOK
	}
	if changed {
		fmt.Fprintf(stdout, "%s: %s %s\n", action, service, eventName)
	} else {
		fmt.Fprintf(stdout, "%s: %s %s (suppressed or already covered)\n", action, service, eventName)
	}
	return status.ExitOK
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if trimmed := strings.TrimSpace(value); trimmed != "" {
			return trimmed
		}
	}
	return ""
}

func writeJSON(writer io.Writer, value any) error {
	encoder := json.NewEncoder(writer)
	encoder.SetIndent("", "  ")
	return encoder.Encode(value)
}

// splitArgs separates flags from positionals so a service name or rollback
// target can appear before or after its flags. boolFlags names flags that do
// not consume the next argument.
func splitArgs(args []string, boolFlags map[string]bool) ([]string, []string) {
	flags := make([]string, 0, len(args))
	positional := make([]string, 0, len(args))
	for index := 0; index < len(args); index++ {
		argument := args[index]
		if argument == "--" {
			positional = append(positional, args[index+1:]...)
			break
		}
		if !strings.HasPrefix(argument, "-") || argument == "-" {
			positional = append(positional, argument)
			continue
		}
		flags = append(flags, argument)
		name := strings.TrimLeft(argument, "-")
		if strings.Contains(name, "=") || boolFlags[name] {
			continue
		}
		if index+1 < len(args) {
			index++
			flags = append(flags, args[index])
		}
	}
	return flags, positional
}

func writeUsage(writer io.Writer) {
	fmt.Fprint(writer, `Usage: ops [command] [flags]

Commands:
  status                 Probe auth, game server, database, and deploy state
  start <service>        Start a locally supervised service
  stop <service>         Stop a locally supervised service (--force to kill)
  restart <service>      Stop then start a service
  rollback [content]     Ask data-deploy to restore the previous pack
  backup                 Take an encrypted off-site snapshot now
  backup restore-drill   Restore a backup into a scratch database and verify it
  deploy code            Empty-server code deploy (requires --yes)
  deploy recover         Roll an interrupted code deploy back (requires --yes)
  deploy status          Show the latest deploy journal operation
  alert crash <service>  Raise one deduplicated crash email (systemd OnFailure)
  alert recover <service> [event]  Clear an active alert and email recovery
  admin ...              Operator-only allowlist, account, town, archive, and audit commands
  help                   Print this help
  version                Print the build version

Admin commands (SSH/local CLI only, never a game RPC):
  admin grant <email> [--role owner|operator] [--note text] [--actor email]
  admin revoke <email> --actor email
  admin grants [--include-revoked]
  admin account show <email>
  admin account recover <email> --actor email --revoke-sessions [--force-reset --reset-link-file <path>] [--verify-email]
  admin account delete <email> --actor email --yes
  admin town reset --actor email [--force]
  admin archive list [--limit N]
  admin archive show <id|name>
  admin audit list [--limit N]
  admin deploy status
  admin backup [create|restore-drill]
  admin restore [backup] --yes [--force]
  admin service start|stop|restart <service>

The first "admin grant" on an empty table is an explicit local bootstrap and is
always an owner grant. Registration never confers privilege; the first
registrant is never an administrator. Every admin action writes an audit row
with actor, action, target, result, and timestamp.

Deploy flags:
  --release-dir <path>         verified release directory
  --manifest <path>            release manifest (default <release-dir>/release-manifest.json)
  --server-artifact <path>     server artifact override
  --auth-artifact <path>       auth/portal artifact override
  --server-binary <path>       installed game server path
  --auth-binary <path>         installed auth/portal path
  --snapshot-dir <path>        consistent SQLite snapshot directory
  --backup-dir <path>          previous build backup directory
  --journal <path>             append-only deploy journal
  --auth-unit <unit>           systemd auth unit
  --game-unit <unit>           systemd game unit
  --expected-build <build>     expected game build override
  --expected-protocol <n>      expected game protocol override
  --expected-content-version <v> expected content version override
  --deploy-timeout <dur>       overall deploy budget (default 2m)
  --autosave-timeout <dur>     autosave quiescence budget (default 45s)
  --health-timeout <dur>       post-deploy health budget (default 30s)
  --yes                        confirm a destructive deploy or recovery

Backup flags:
  --backup-work-dir <path>     encrypted backup staging directory
  --backup-destination <name>  local or s3
  --backup-local-dir <path>    local destination directory
  --backup-key-file <path>     encryption key file (env RPG_BACKUP_KEY_FILE)
  --backup-retention-days <n>  retention window (default 30)
  --backup-from <name|path>    backup for restore-drill (default newest)
  --backup-alert-webhook <url> failure alert webhook

Admin flags:
  --actor <email>              acting administrator email (env RPG_OPS_ADMIN_ACTOR)
  --reason <text>              operator reason attached to a grant audit row
  --role <owner|operator>      grant role (bootstrap is always owner)
  --note <text>                free-form grant note
  --reset-link-file <path>     write a forced reset code to a new 0600 file
  --revoke-sessions            revoke sessions during account recovery
  --keep-sessions              keep sessions during account recovery
  --force-reset                issue a single-use password-reset code
  --verify-email               mark the account email verified
  --include-revoked            include revoked grants in "admin grants"
  --limit <n>                  list limit (archive/audit, max 50/500)
  --yes                        confirm account deletion or live restore

Status flags:
  --config <path>              ops JSON config (services and defaults)
  --json                       machine-readable JSON
  --auth-url <url>             auth base URL (default http://127.0.0.1:8081)
  --game-admin <host:port>     game loopback admin socket (default 127.0.0.1:9101)
  --db <path>                  auth SQLite path (read-only probe)
  --deploy-data-dir <path>     data-deploy state directory
  --deploy-binary <path>       data-deploy executable for rollback
  --worker-stale-after <dur>   data-deploy poll freshness budget (default 2m)
  --autosave-stale-after <dur> character autosave freshness budget (default 45s)
  --notify                     raise/recover email alerts while collecting status

Exit codes:
  0  healthy
  1  degraded surface but the connected-player count is known
  2  connected-player count unknown/unavailable (fail closed)
  3  usage or configuration error
  4  service-control command failed
`)
}
