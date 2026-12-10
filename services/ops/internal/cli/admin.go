package cli

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"os"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/services/observability/alert"
	"github.com/bestusecase/rpg-godot/services/ops/internal/admin"
	"github.com/bestusecase/rpg-godot/services/ops/internal/config"
	"github.com/bestusecase/rpg-godot/services/ops/internal/proc"
	"github.com/bestusecase/rpg-godot/services/ops/internal/status"
)

// EnvAdminActor names the acting administrator for audit records. A flag wins.
const EnvAdminActor = "RPG_OPS_ADMIN_ACTOR"

type adminFlags struct {
	actor          string
	reason         string
	role           string
	note           string
	resetLinkFile  string
	revokeSessions bool
	keepSessions   bool
	forceReset     bool
	verifyEmail    bool
	includeRevoked bool
	limit          int
	backupFrom     string
	json           bool
	confirm        bool
	force          bool
}

// runAdmin dispatches the operator-only command namespace. Every subcommand
// opens the auth database, verifies the actor's allowlist grant, and appends an
// audit row. It is reachable only from the local CLI.
func runAdmin(
	ctx context.Context,
	positional []string,
	cfg config.Config,
	flags adminFlags,
	alerts *alert.Manager,
	logger *slog.Logger,
	stdout, stderr io.Writer,
) int {
	if len(positional) == 0 {
		fmt.Fprintln(stderr, "ops admin: a command is required (grant, revoke, grants, account, town, archive, audit, deploy, backup, restore, service)")
		return status.ExitUsage
	}
	actor := firstNonEmpty(flags.actor, os.Getenv(EnvAdminActor))
	store, err := admin.Open(ctx, cfg.Status.DatabasePath)
	if err != nil {
		fmt.Fprintf(stderr, "ops admin: %v\n", err)
		return status.ExitUsage
	}
	defer func() { _ = store.Close() }()

	switch positional[0] {
	case "grant":
		if len(positional) != 2 {
			fmt.Fprintln(stderr, "ops admin grant: exactly one email is required")
			return status.ExitUsage
		}
		report, err := store.Grant(ctx, actor, positional[1], flags.role, noteWithReason(flags.note, flags.reason))
		if err != nil {
			fmt.Fprintf(stderr, "ops admin grant: %v\n", err)
			return status.ExitUsage
		}
		if flags.json {
			return encodeAdminJSON(stdout, stderr, report)
		}
		fmt.Fprintf(stdout, "granted: %s role=%s by=%s\n", report.Grant.Email, report.Grant.Role, report.Grant.GrantedBy)
		if report.Bootstrap {
			fmt.Fprintln(stdout, "  bootstrap grant: no administrators existed before this command")
		}
		return status.ExitOK

	case "revoke":
		if len(positional) != 2 {
			fmt.Fprintln(stderr, "ops admin revoke: exactly one email is required")
			return status.ExitUsage
		}
		report, err := store.Revoke(ctx, actor, positional[1])
		if err != nil {
			fmt.Fprintf(stderr, "ops admin revoke: %v\n", err)
			return status.ExitUsage
		}
		if flags.json {
			return encodeAdminJSON(stdout, stderr, report)
		}
		fmt.Fprintf(stdout, "revoked: %s role=%s\n", report.Grant.Email, report.Grant.Role)
		return status.ExitOK

	case "grants":
		if len(positional) != 1 {
			fmt.Fprintf(stderr, "ops admin grants: unexpected argument %q\n", positional[1])
			return status.ExitUsage
		}
		grants, err := store.Grants(ctx, actor, flags.includeRevoked)
		if err != nil {
			fmt.Fprintf(stderr, "ops admin grants: %v\n", err)
			return status.ExitUsage
		}
		if flags.json {
			return encodeAdminJSON(stdout, stderr, grants)
		}
		if len(grants) == 0 {
			fmt.Fprintln(stdout, "no administrator grants")
			return status.ExitOK
		}
		for _, grant := range grants {
			state := "active"
			if grant.RevokedAt != nil {
				state = "revoked " + grant.RevokedAt.Format(time.RFC3339)
			}
			fmt.Fprintf(stdout, "%-40s %-8s %-16s granted_by=%s %s\n",
				grant.Email, grant.Role, state, grant.GrantedBy, grant.Note)
		}
		return status.ExitOK

	case "account":
		return runAdminAccount(ctx, positional[1:], store, actor, flags, stdout, stderr)

	case "town":
		return runAdminTown(ctx, positional[1:], store, actor, cfg, flags, stdout, stderr)

	case "archive":
		return runAdminArchive(ctx, positional[1:], store, actor, flags, stdout, stderr)

	case "audit":
		if len(positional) != 2 || positional[1] != "list" {
			fmt.Fprintln(stderr, "ops admin audit: want `audit list [--limit N]`")
			return status.ExitUsage
		}
		entries, err := store.AuditLog(ctx, actor, flags.limit)
		if err != nil {
			fmt.Fprintf(stderr, "ops admin audit: %v\n", err)
			return status.ExitUsage
		}
		if flags.json {
			return encodeAdminJSON(stdout, stderr, entries)
		}
		for _, entry := range entries {
			fmt.Fprintf(stdout, "%s  %-11s %-22s %s %s:%s %s\n",
				entry.OccurredAt.Format(time.RFC3339), entry.Result, entry.Action,
				entry.Actor, entry.TargetKind, entry.Target, entry.Detail)
		}
		return status.ExitOK

	case "deploy":
		return runAdminDeploy(ctx, positional[1:], store, actor, cfg, flags, stdout, stderr)

	case "backup":
		return runAdminBackup(ctx, positional[1:], store, actor, cfg, flags, alerts, logger, stdout, stderr)

	case "restore":
		return runAdminRestore(ctx, positional[1:], store, actor, cfg, flags, alerts, logger, stdout, stderr)

	case "service":
		return runAdminService(ctx, positional[1:], store, actor, cfg, flags, stdout, stderr)

	default:
		fmt.Fprintf(stderr, "ops admin: unknown command %q\n", positional[0])
		return status.ExitUsage
	}
}

func runAdminAccount(
	ctx context.Context,
	positional []string,
	store *admin.Store,
	actor string,
	flags adminFlags,
	stdout, stderr io.Writer,
) int {
	if len(positional) < 2 {
		fmt.Fprintln(stderr, "ops admin account: want show|recover|delete <email>")
		return status.ExitUsage
	}
	action, email := positional[0], positional[1]
	if len(positional) > 2 {
		fmt.Fprintf(stderr, "ops admin account %s: unexpected argument %q\n", action, positional[2])
		return status.ExitUsage
	}
	switch action {
	case "show":
		report, err := store.Account(ctx, actor, email)
		if err != nil {
			fmt.Fprintf(stderr, "ops admin account show: %v\n", err)
			return status.ExitUsage
		}
		if flags.json {
			return encodeAdminJSON(stdout, stderr, report)
		}
		fmt.Fprintf(stdout, "account: %s (id %d)\n", report.Email, report.ID)
		fmt.Fprintf(stdout, "  verified:   %t\n", report.EmailVerified)
		fmt.Fprintf(stdout, "  characters: %s\n", strings.Join(report.LivingCharacters, ", "))
		fmt.Fprintf(stdout, "  sessions:   %d active / %d total\n", report.SessionsActive, report.SessionsTotal)
		fmt.Fprintf(stdout, "  leases:     %d\n", report.ActiveLeases)
		return status.ExitOK

	case "recover":
		revokeSessions := flags.revokeSessions
		if !flags.revokeSessions && !flags.keepSessions && !flags.forceReset && !flags.verifyEmail {
			// A bare `account recover` is the common case: revoke every
			// durable credential so the player must sign in again.
			revokeSessions = true
		}
		report, err := store.RecoverAccount(ctx, actor, email, admin.RecoverOptions{
			RevokeSessions: revokeSessions,
			KeepSessions:   flags.keepSessions,
			ForceReset:     flags.forceReset,
			VerifyEmail:    flags.verifyEmail,
			ResetLinkFile:  flags.resetLinkFile,
		})
		if err != nil {
			fmt.Fprintf(stderr, "ops admin account recover: %v\n", err)
			return status.ExitUsage
		}
		if flags.json {
			return encodeAdminJSON(stdout, stderr, report)
		}
		fmt.Fprintf(stdout, "recovered: %s\n", report.Email)
		fmt.Fprintf(stdout, "  sessions revoked:     %d\n", report.SessionsRevoked)
		fmt.Fprintf(stdout, "  game tokens revoked:  %d\n", report.GameTokensRevoked)
		fmt.Fprintf(stdout, "  email verified:       %t\n", report.EmailVerified)
		fmt.Fprintf(stdout, "  persistent lockout:   %t\n", report.PersistentLockout)
		if report.ResetTokenIssued {
			fmt.Fprintf(stdout, "  reset link file:      %s (mode 0600)\n", report.ResetLinkFile)
			fmt.Fprintf(stdout, "  reset expires at:     %s\n", report.ResetTokenExpiresAt.Format(time.RFC3339))
		}
		fmt.Fprintf(stdout, "  note: %s\n", report.RateLimitNote)
		return status.ExitOK

	case "delete":
		report, err := store.DeleteAccount(ctx, actor, email, flags.confirm)
		if err != nil {
			fmt.Fprintf(stderr, "ops admin account delete: %v\n", err)
			return status.ExitUsage
		}
		if flags.json {
			return encodeAdminJSON(stdout, stderr, report)
		}
		fmt.Fprintf(stdout, "deleted: %s (id %d)\n", report.Email, report.AccountID)
		fmt.Fprintf(stdout, "  living characters: %d\n", report.LivingCharactersDeleted)
		fmt.Fprintf(stdout, "  sessions:          %d\n", report.SessionsDeleted)
		fmt.Fprintf(stdout, "  game tokens:       %d\n", report.GameTokensDeleted)
		fmt.Fprintf(stdout, "  dead records kept: %d\n", report.DeadRecordsRetained)
		fmt.Fprintf(stdout, "  policy: %s\n", report.Policy)
		return status.ExitOK

	default:
		fmt.Fprintf(stderr, "ops admin account: unknown action %q (want show, recover, delete)\n", action)
		return status.ExitUsage
	}
}

func runAdminTown(
	ctx context.Context,
	positional []string,
	store *admin.Store,
	actor string,
	cfg config.Config,
	flags adminFlags,
	stdout, stderr io.Writer,
) int {
	if len(positional) != 1 || positional[0] != "reset" {
		fmt.Fprintln(stderr, "ops admin town: want `town reset [--force]`")
		return status.ExitUsage
	}
	game := status.ProbeGame(ctx, cfg.Status.GameAdmin, cfg.Status.GameProbeTimeout(), time.Now())
	report, err := store.ResetTown(ctx, actor, flags.force, game.ConnectedPlayersKnown, derefInt(game.ConnectedPlayers))
	if err != nil {
		fmt.Fprintf(stderr, "ops admin town reset: %v\n", err)
		return status.ExitUsage
	}
	if flags.json {
		return encodeAdminJSON(stdout, stderr, report)
	}
	fmt.Fprintf(stdout, "town: %s (%s)\n", report.Status, report.Key)
	fmt.Fprintf(stdout, "  cleared:          %t\n", report.Cleared)
	fmt.Fprintf(stdout, "  previous bytes:   %d\n", report.PreviousBytes)
	fmt.Fprintf(stdout, "  players known:    %t\n", report.PlayersKnown)
	fmt.Fprintf(stdout, "  connected players: %d\n", report.ConnectedPlayers)
	if report.Forced {
		fmt.Fprintln(stdout, "  forced: the safety check was overridden")
	}
	return status.ExitOK
}

func runAdminArchive(
	ctx context.Context,
	positional []string,
	store *admin.Store,
	actor string,
	flags adminFlags,
	stdout, stderr io.Writer,
) int {
	if len(positional) == 0 {
		fmt.Fprintln(stderr, "ops admin archive: want list or show <id|name>")
		return status.ExitUsage
	}
	switch positional[0] {
	case "list":
		if len(positional) != 1 {
			fmt.Fprintf(stderr, "ops admin archive list: unexpected argument %q\n", positional[1])
			return status.ExitUsage
		}
		records, err := store.Archive(ctx, actor, flags.limit)
		if err != nil {
			fmt.Fprintf(stderr, "ops admin archive list: %v\n", err)
			return status.ExitUsage
		}
		if flags.json {
			return encodeAdminJSON(stdout, stderr, records)
		}
		for _, record := range records {
			fmt.Fprintf(stdout, "%6d  %-16s %s\n", record.ID, record.Name, record.DiedAt.Format(time.RFC3339))
		}
		return status.ExitOK
	case "show":
		if len(positional) != 2 {
			fmt.Fprintln(stderr, "ops admin archive show: one id or name is required")
			return status.ExitUsage
		}
		record, err := store.ArchiveShow(ctx, actor, positional[1])
		if err != nil {
			fmt.Fprintf(stderr, "ops admin archive show: %v\n", err)
			return status.ExitUsage
		}
		if flags.json {
			return encodeAdminJSON(stdout, stderr, record)
		}
		fmt.Fprintf(stdout, "id:         %d\n", record.ID)
		fmt.Fprintf(stdout, "name:       %s\n", record.Name)
		fmt.Fprintf(stdout, "died_at:    %s\n", record.DiedAt.Format(time.RFC3339))
		if record.CharacterID != nil {
			fmt.Fprintf(stdout, "character:  %d\n", *record.CharacterID)
		}
		return status.ExitOK
	default:
		fmt.Fprintf(stderr, "ops admin archive: unknown action %q (want list or show)\n", positional[0])
		return status.ExitUsage
	}
}

func runAdminDeploy(
	ctx context.Context,
	positional []string,
	store *admin.Store,
	actor string,
	cfg config.Config,
	flags adminFlags,
	stdout, stderr io.Writer,
) int {
	if len(positional) != 1 || positional[0] != "status" {
		fmt.Fprintln(stderr, "ops admin deploy: want `deploy status`")
		return status.ExitUsage
	}
	if _, err := store.Authorize(ctx, actor, false); err != nil {
		fmt.Fprintf(stderr, "ops admin deploy: %v\n", err)
		return status.ExitUsage
	}
	code := runDeployStatus(cfg, flags.json, stdout, stderr)
	result, detail := adminResult(code)
	if err := store.RecordAction(ctx, actor, "deploy.status", "deployment", "journal", result, detail); err != nil {
		fmt.Fprintf(stderr, "ops admin deploy: audit: %v\n", err)
		return status.ExitControlFailed
	}
	return code
}

func runAdminBackup(
	ctx context.Context,
	positional []string,
	store *admin.Store,
	actor string,
	cfg config.Config,
	flags adminFlags,
	alerts *alert.Manager,
	logger *slog.Logger,
	stdout, stderr io.Writer,
) int {
	if _, err := store.Authorize(ctx, actor, false); err != nil {
		fmt.Fprintf(stderr, "ops admin backup: %v\n", err)
		return status.ExitUsage
	}
	target := "create"
	if len(positional) > 0 {
		target = positional[0]
		positional = positional[1:]
	}
	if len(positional) > 0 {
		fmt.Fprintf(stderr, "ops admin backup: unexpected argument %q\n", positional[0])
		return status.ExitUsage
	}
	code := runBackup(ctx, []string{target}, cfg, backupFlags{json: flags.json, from: flags.backupFrom}, alerts, logger, stdout, stderr)
	result, detail := adminResult(code)
	action := "backup.create"
	if target == "restore-drill" {
		action = "backup.restore_drill"
	}
	if err := store.RecordAction(ctx, actor, action, "backup", target, result, detail); err != nil {
		fmt.Fprintf(stderr, "ops admin backup: audit: %v\n", err)
		return status.ExitControlFailed
	}
	return code
}

func runAdminRestore(
	ctx context.Context,
	positional []string,
	store *admin.Store,
	actor string,
	cfg config.Config,
	flags adminFlags,
	alerts *alert.Manager,
	logger *slog.Logger,
	stdout, stderr io.Writer,
) int {
	if _, err := store.Authorize(ctx, actor, true); err != nil {
		fmt.Fprintf(stderr, "ops admin restore: %v\n", err)
		return status.ExitUsage
	}
	if !flags.confirm {
		fmt.Fprintln(stderr, "ops admin restore: refusing a live database restore without --yes")
		return status.ExitUsage
	}
	from := ""
	if len(positional) > 1 {
		fmt.Fprintf(stderr, "ops admin restore: unexpected argument %q\n", positional[1])
		return status.ExitUsage
	}
	if len(positional) == 1 {
		from = positional[0]
	}
	if running, names := runningServices(ctx, cfg); running && !flags.force {
		fmt.Fprintf(stderr, "ops admin restore: refusing while services are running (%s); stop them or pass --force\n",
			strings.Join(names, ", "))
		return status.ExitUsage
	}

	manager, err := newBackupManager(cfg, stderr, alerts)
	if err != nil {
		fmt.Fprintf(stderr, "ops admin restore: %v\n", err)
		return status.ExitUsage
	}
	// Close the admin connection before replacing the database file. An open
	// SQLite handle would keep writing to the old inode after the rename, so
	// the restore audit row would land in the unlinked database.
	if err := store.Close(); err != nil {
		fmt.Fprintf(stderr, "ops admin restore: close admin database: %v\n", err)
		return status.ExitUsage
	}
	runCtx, cancel := context.WithTimeout(ctx, cfg.Deployment.Backup.BackupBudget())
	defer cancel()
	report := manager.RestoreTo(runCtx, from, cfg.Status.DatabasePath)
	logger.Info("admin_restore_finished",
		"operation", report.Operation,
		"status", report.Status,
		"exit_code", report.ExitCode,
		"backup", report.Backup,
	)
	if err := writeBackupReport(stdout, report, flags.json); err != nil {
		fmt.Fprintf(stderr, "ops admin restore: %v\n", err)
		return status.ExitUsage
	}

	auditStore, err := admin.Open(ctx, cfg.Status.DatabasePath)
	if err != nil {
		fmt.Fprintf(stderr, "ops admin restore: reopen restored database for audit: %v\n", err)
		return status.ExitControlFailed
	}
	defer func() { _ = auditStore.Close() }()
	result, detail := adminResult(report.ExitCode)
	detail += fmt.Sprintf(" backup=%s target=%s safety=%s", report.Backup, report.TargetDatabase, report.SafetyBackup)
	if err := auditStore.RecordAction(ctx, actor, "backup.restore_live", "database", report.TargetDatabase, result, detail); err != nil {
		fmt.Fprintf(stderr, "ops admin restore: audit: %v\n", err)
		return status.ExitControlFailed
	}
	return report.ExitCode
}

func runAdminService(
	ctx context.Context,
	positional []string,
	store *admin.Store,
	actor string,
	cfg config.Config,
	flags adminFlags,
	stdout, stderr io.Writer,
) int {
	if len(positional) != 2 {
		fmt.Fprintln(stderr, "ops admin service: want start|stop|restart <service>")
		return status.ExitUsage
	}
	action, name := positional[0], positional[1]
	switch action {
	case "start", "stop", "restart":
	default:
		fmt.Fprintf(stderr, "ops admin service: unknown action %q\n", action)
		return status.ExitUsage
	}
	if _, err := store.Authorize(ctx, actor, false); err != nil {
		fmt.Fprintf(stderr, "ops admin service: %v\n", err)
		return status.ExitUsage
	}
	code := runControl(ctx, action, name, cfg, flags.force, flags.json, stdout, stderr)
	result, detail := adminResult(code)
	if err := store.RecordAction(ctx, actor, "service."+action, "service", name, result, detail); err != nil {
		fmt.Fprintf(stderr, "ops admin service: audit: %v\n", err)
		return status.ExitControlFailed
	}
	return code
}

func runningServices(ctx context.Context, cfg config.Config) (bool, []string) {
	seen := map[string]bool{}
	var names []string
	add := func(name string) {
		if !seen[name] {
			seen[name] = true
			names = append(names, name)
		}
	}
	for _, name := range []string{"auth", "server"} {
		service, ok := cfg.Services[name]
		if !ok {
			continue
		}
		record, err := proc.ReadRecord(service.PIDFile)
		if err != nil {
			continue
		}
		if proc.Alive(record.PID) {
			add(name)
		}
	}
	// The installed ops.json deliberately omits the services map, so also
	// detect live listeners. A reachable auth health or game admin socket is
	// enough to refuse a restore that would replace an open database.
	if report := status.ProbeAuth(ctx, cfg.Status.AuthURL, cfg.Status.AuthProbeTimeout()); report.Status != "unavailable" {
		add("auth (health)")
	}
	if report := status.ProbeGame(ctx, cfg.Status.GameAdmin, cfg.Status.GameProbeTimeout(), time.Now()); report.Status != "unavailable" {
		add("server (admin)")
	}
	return len(names) > 0, names
}

func adminResult(code int) (string, string) {
	if code == status.ExitOK {
		return admin.ResultOK, "exit=0"
	}
	return admin.ResultFailed, fmt.Sprintf("exit=%d", code)
}

func encodeAdminJSON(stdout, stderr io.Writer, value any) int {
	if err := writeJSON(stdout, value); err != nil {
		fmt.Fprintf(stderr, "ops admin: encode result: %v\n", err)
		return status.ExitUsage
	}
	return status.ExitOK
}

func noteWithReason(note, reason string) string {
	note = strings.TrimSpace(note)
	reason = strings.TrimSpace(reason)
	if reason == "" {
		return note
	}
	if note == "" {
		return "reason: " + reason
	}
	return note + "; reason: " + reason
}

func derefInt(value *int) int {
	if value == nil {
		return 0
	}
	return *value
}
