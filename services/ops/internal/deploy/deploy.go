// Package deploy implements the empty-server code-deploy state machine.
//
// A code deploy is deliberately fail-closed. It refuses while any player is
// connected and treats an unavailable or incomplete player count as occupied.
// On the empty-server path it waits for a completed autosave, snapshots SQLite
// with VACUUM INTO, stops the services, backs up and installs the new build,
// applies migrations against the stopped database, starts the services, and
// asserts the expected build/protocol/content. Any migration or health failure
// restores both the previous binaries and the database snapshot.
package deploy

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/services/ops/internal/alert"
	"github.com/bestusecase/rpg-godot/services/ops/internal/backup"
	"github.com/bestusecase/rpg-godot/services/ops/internal/config"
	"github.com/bestusecase/rpg-godot/services/ops/internal/status"
)

// CurrentSchemaVersion is the deploy report shape.
const CurrentSchemaVersion = 1

// Deploy outcomes.
const (
	StatusDeployed   = "deployed"
	StatusRefused    = "refused"
	StatusRolledBack = "rolled_back"
	StatusFailed     = "failed"
)

// Deploy exit codes. A refusal shares the status command's fail-closed code 2.
const (
	ExitDeployed = 0
	ExitFailed   = 1
	ExitRefused  = 2
	ExitUsage    = 3
)

// Report is the stable `ops deploy code --json` contract.
type Report struct {
	SchemaVersion         int          `json:"schema_version"`
	Operation             string       `json:"operation"`
	Status                string       `json:"status"`
	ExitCode              int          `json:"exit_code"`
	Stage                 string       `json:"stage"`
	StartedAt             time.Time    `json:"started_at"`
	FinishedAt            time.Time    `json:"finished_at"`
	ConnectedPlayers      *int         `json:"connected_players"`
	ConnectedPlayersKnown bool         `json:"connected_players_known"`
	Previous              *Expectation `json:"previous,omitempty"`
	Target                *Expectation `json:"target,omitempty"`
	Snapshot              string       `json:"snapshot,omitempty"`
	Backup                string       `json:"backup,omitempty"`
	BackupDestination     string       `json:"backup_destination,omitempty"`
	BackupKeyID           string       `json:"backup_key_id,omitempty"`
	Database              string       `json:"database,omitempty"`
	Journal               string       `json:"journal,omitempty"`
	RolledBack            bool         `json:"rolled_back"`
	Errors                []string     `json:"errors"`
}

// OffsiteBackup is the backup seam for the code-deploy preflight. The real
// implementation is *backup.Manager; tests can supply a fake that still proves
// the deploy refuses to run without an encrypted off-site copy.
type OffsiteBackup interface {
	BackupSnapshot(ctx context.Context, snapshot, operation string, now time.Time) (backup.Report, error)
}

// Alerter is the shared email/dedupe/recovery sink for a failed deploy.
type Alerter interface {
	Raise(ctx context.Context, event alert.Event) (bool, error)
	Recover(ctx context.Context, fingerprint, message string) (bool, error)
}

// Options configures one deploy.
type Options struct {
	Status     config.Status
	Deployment config.Deployment
	Release    Release

	// Backup is required on the destructive path. A deploy refuses before
	// touching a service when it is absent.
	Backup OffsiteBackup

	// Confirm gates every destructive step. Without it the command refuses
	// before stopping a service or writing anything.
	Confirm bool

	// Pluggable external effects. Tests supply fakes; production defaults are
	// systemd, the new auth binary's -migrate-only mode, and the ops status
	// probes.
	Supervisor Supervisor
	Migrator   Migrator
	Health     HealthChecker
	Journal    *Journal
	Runner     CommandRunner

	// Game and Auth are injectable probes for tests.
	Game func(ctx context.Context) status.GameReport
	Auth func(ctx context.Context) status.AuthReport

	// Alerter sends one deduplicated email for a failed or rolled-back deploy
	// and one recovery message after a later successful deploy.
	Alerter Alerter

	Now          func() time.Time
	Operation    string
	PollInterval time.Duration
}

// Deployer owns one deploy invocation.
type Deployer struct {
	opts Options
	now  func() time.Time
}

// New validates the minimum options and applies production defaults.
func New(opts Options) (*Deployer, error) {
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.PollInterval <= 0 {
		opts.PollInterval = 250 * time.Millisecond
	}
	if opts.Runner == nil {
		opts.Runner = ExecRunner{}
	}
	if strings.TrimSpace(opts.Deployment.JournalPath) == "" {
		return nil, errors.New("deployment journal path is not configured")
	}
	if opts.Journal == nil {
		journal, err := OpenJournal(opts.Deployment.JournalPath, opts.Now)
		if err != nil {
			return nil, err
		}
		opts.Journal = journal
	}
	return &Deployer{opts: opts, now: opts.Now}, nil
}

// Run executes the state machine and returns a stable report.
func (d *Deployer) Run(ctx context.Context) Report {
	report := d.run(ctx)
	d.notify(ctx, report)
	return report
}

func (d *Deployer) run(ctx context.Context) Report {
	started := d.now().UTC()
	operation := d.opts.Operation
	if operation == "" {
		operation = started.Format("20060102T150405.000000000Z")
	}
	report := Report{
		SchemaVersion: CurrentSchemaVersion,
		Operation:     operation,
		Stage:         StagePreflight,
		StartedAt:     started,
		Database:      d.opts.Status.DatabasePath,
		Journal:       d.opts.Journal.Path(),
		Errors:        []string{},
	}
	finish := func(statusValue string, code int) Report {
		report.Status = statusValue
		report.ExitCode = code
		report.FinishedAt = d.now().UTC()
		return report
	}
	refuse := func(stage, message string, players *int, known bool) Report {
		report.Stage = stage
		report.ConnectedPlayers = players
		report.ConnectedPlayersKnown = known
		report.Errors = append(report.Errors, message)
		_ = d.record(operation, StageRefused, "refuse", message, map[string]string{
			"stage": stage,
		})
		return finish(StatusRefused, ExitRefused)
	}

	if !d.opts.Confirm {
		report.Stage = StagePreflight
		report.Errors = append(report.Errors, "refusing destructive deploy without --yes")
		return finish(StatusRefused, ExitUsage)
	}

	if previous, entries, ok := d.incompleteOperation(); ok {
		// Do not journal this refusal under a new operation: it would become
		// the latest entry and hide the interrupted operation that still needs
		// recovery.
		report.Stage = StagePreflight
		report.Errors = append(report.Errors, fmt.Sprintf(
			"deploy %s is incomplete (last stage %s); run `ops deploy recover --yes` first",
			previous, lastStage(entries),
		))
		return finish(StatusRefused, ExitRefused)
	}

	release := d.opts.Release
	if strings.TrimSpace(release.ServerArtifact) == "" {
		loaded, err := LoadRelease(
			d.opts.Deployment.ReleaseDir,
			d.opts.Deployment.ManifestPath,
			d.opts.Deployment.ServerArtifact,
			d.opts.Deployment.AuthArtifact,
		)
		if err != nil {
			report.Errors = append(report.Errors, err.Error())
			_ = d.record(operation, StageAborted, "release", err.Error(), nil)
			return finish(StatusFailed, ExitUsage)
		}
		release = loaded
	}
	report.Target = &release.Expected

	if err := d.record(operation, StagePreflight, "begin", "", map[string]string{
		"database":      d.opts.Status.DatabasePath,
		"server_binary": d.opts.Deployment.ServerBinary,
		"auth_binary":   d.opts.Deployment.AuthBinary,
		"snapshot_dir":  d.opts.Deployment.SnapshotDir,
		"backup_dir":    d.opts.Deployment.BackupDir,
		"new_build":     release.Expected.Build,
	}); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return finish(StatusFailed, ExitFailed)
	}
	if err := d.validatePreflight(release); err != nil {
		report.Errors = append(report.Errors, err.Error())
		_ = d.record(operation, StageAborted, "invalid", err.Error(), nil)
		return finish(StatusFailed, ExitUsage)
	}

	// Guard: one probe, no retry. An unreachable admin socket is occupied.
	report.Stage = StageGuard
	game, err := d.game(ctx)
	if err != nil {
		return refuse(StageGuard, "refusing deploy: connected player count is unavailable; treating the server as occupied: "+err.Error(), nil, false)
	}
	report.ConnectedPlayers = game.ConnectedPlayers
	report.ConnectedPlayersKnown = game.ConnectedPlayersKnown
	previous := expectationFromGame(game)
	report.Previous = &previous
	if !game.ConnectedPlayersKnown || game.ConnectedPlayers == nil {
		return refuse(
			StageGuard,
			"refusing deploy: connected player count is unknown; treating the server as occupied",
			nil, false,
		)
	}
	if *game.ConnectedPlayers > 0 {
		return refuse(
			StageGuard,
			fmt.Sprintf("refusing deploy: %d player(s) connected", *game.ConnectedPlayers),
			game.ConnectedPlayers, true,
		)
	}
	if err := d.record(operation, StageGuard, "empty", "", map[string]string{
		"players":      "0",
		"old_build":    previous.Build,
		"old_protocol": fmt.Sprint(previous.Protocol),
		"old_content":  previous.ContentVersion,
	}); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return finish(StatusFailed, ExitFailed)
	}

	// Autosave: wait for a completed write and a quiescent town channel before
	// taking the snapshot. If a player joins meanwhile, fail closed again.
	report.Stage = StageAutosave
	game, err = d.waitForAutosave(ctx, game)
	if err != nil {
		if occupied, playerErr := d.occupiedError(ctx); occupied {
			return refuse(StageAutosave, playerErr.Error(), nil, false)
		}
		report.Errors = append(report.Errors, err.Error())
		_ = d.record(operation, StageAborted, "autosave", err.Error(), nil)
		return finish(StatusFailed, ExitFailed)
	}
	if err := d.record(operation, StageAutosave, "quiesced", "", map[string]string{
		"town_saves": fmt.Sprint(game.Autosave.TownSaves),
	}); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return finish(StatusFailed, ExitFailed)
	}

	// Snapshot before the server stops. VACUUM INTO includes uncheckpointed WAL
	// frames; a raw file copy would not.
	report.Stage = StageSnapshot
	if err := d.record(operation, StageSnapshot, "begin", "", nil); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return finish(StatusFailed, ExitFailed)
	}
	snapshot, err := TakeDatabaseSnapshot(
		ctx,
		d.opts.Status.DatabasePath,
		d.opts.Deployment.SnapshotDir,
		operation,
		d.now(),
	)
	if err != nil {
		report.Errors = append(report.Errors, err.Error())
		_ = d.record(operation, StageAborted, "snapshot", err.Error(), nil)
		return finish(StatusFailed, ExitFailed)
	}
	report.Snapshot = snapshot
	if err := d.record(operation, StageSnapshot, "complete", snapshot, map[string]string{
		"snapshot": snapshot,
	}); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return finish(StatusFailed, ExitFailed)
	}

	// The encrypted off-site copy is taken before the first destructive step.
	// The local plaintext snapshot stays for rollback; only the encrypted
	// object leaves the host.
	report.Stage = StageOffsite
	if err := d.record(operation, StageOffsite, "begin", "", nil); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return finish(StatusFailed, ExitFailed)
	}
	offsite, err := d.opts.Backup.BackupSnapshot(ctx, snapshot, operation, d.now())
	if err != nil {
		report.Errors = append(report.Errors, "off-site backup: "+err.Error())
		_ = d.record(operation, StageOffsite, "failed", err.Error(), nil)
		return finish(StatusFailed, ExitFailed)
	}
	report.Backup = offsite.Backup
	report.BackupDestination = offsite.Destination
	report.BackupKeyID = offsite.KeyID
	if err := d.record(operation, StageOffsite, "complete", offsite.Backup, map[string]string{
		"backup":      offsite.Backup,
		"destination": offsite.Destination,
		"key_id":      offsite.KeyID,
		"size":        fmt.Sprint(offsite.EncryptedSize),
	}); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return finish(StatusFailed, ExitFailed)
	}

	state := rollbackState{
		Snapshot: snapshot,
		Database: d.opts.Status.DatabasePath,
		Previous: previous,
		Binaries: []binaryState{
			{Role: RoleGame, Target: d.opts.Deployment.ServerBinary, Artifact: release.ServerArtifact},
			{Role: RoleAuth, Target: d.opts.Deployment.AuthBinary, Artifact: release.AuthArtifact},
		},
	}

	// Stop the empty server, then auth. The game server goes first so no
	// player can enter auth during the gap.
	report.Stage = StageStop
	if err := d.record(operation, StageStop, "begin", "", nil); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return finish(StatusFailed, ExitFailed)
	}
	if err := d.supervisor().Stop(ctx, RoleGame); err != nil {
		report.Errors = append(report.Errors, "stop game server: "+err.Error())
		d.restoreRunning(ctx, &report)
		_ = d.record(operation, StageStop, "failed", err.Error(), nil)
		return finish(StatusFailed, ExitFailed)
	}
	if err := d.supervisor().Stop(ctx, RoleAuth); err != nil {
		report.Errors = append(report.Errors, "stop auth service: "+err.Error())
		d.restoreRunning(ctx, &report)
		_ = d.record(operation, StageStop, "failed", err.Error(), nil)
		return finish(StatusFailed, ExitFailed)
	}

	// Back up the running build and install the new artifacts.
	report.Stage = StageBackup
	if err := d.record(operation, StageBackup, "begin", "", nil); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return finish(StatusFailed, ExitFailed)
	}
	backupDir := filepath.Join(d.opts.Deployment.BackupDir, operation)
	for index := range state.Binaries {
		planned := state.Binaries[index]
		if strings.TrimSpace(planned.Artifact) != "" && !samePath(planned.Artifact, planned.Target) {
			planned.Backup = filepath.Join(backupDir, filepath.Base(planned.Target))
			if _, err := os.Stat(planned.Target); err == nil {
				planned.Existed = true
			} else if !errors.Is(err, os.ErrNotExist) {
				report.Errors = append(report.Errors, "inspect current "+string(planned.Role)+" binary: "+err.Error())
				return d.rollbackAndReport(ctx, &report, operation, state, err)
			}
			planned.Changed = true
			// Record the backup path and intent before touching the binary so
			// a crash mid-install still has enough information to recover.
			if err := d.record(operation, StageBackup, string(planned.Role), planned.Backup, planned.journalData()); err != nil {
				report.Errors = append(report.Errors, err.Error())
				return d.rollbackAndReport(ctx, &report, operation, state, err)
			}
		}
		binary, err := backupAndInstall(planned, backupDir)
		state.Binaries[index] = binary
		if err != nil {
			report.Errors = append(report.Errors, err.Error())
			return d.rollbackAndReport(ctx, &report, operation, state, err)
		}
	}

	// Migrations run against the stopped, empty deployment and the new auth
	// binary before the game server starts.
	report.Stage = StageMigrate
	if err := d.record(operation, StageMigrate, "begin", "", nil); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return d.rollbackAndReport(ctx, &report, operation, state, err)
	}
	migrator := d.opts.Migrator
	if migrator == nil {
		authBinary := release.AuthArtifact
		if strings.TrimSpace(authBinary) == "" {
			authBinary = d.opts.Deployment.AuthBinary
		}
		migrator = CommandMigrator{
			Runner:       d.opts.Runner,
			AuthBinary:   authBinary,
			DatabasePath: d.opts.Status.DatabasePath,
		}
	}
	if err := migrator.Migrate(ctx); err != nil {
		report.Errors = append(report.Errors, err.Error())
		_ = d.record(operation, StageMigrate, "failed", err.Error(), nil)
		return d.rollbackAndReport(ctx, &report, operation, state, err)
	}

	// Start auth first; the game server waits for it.
	report.Stage = StageStart
	if err := d.record(operation, StageStart, "begin", "", nil); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return d.rollbackAndReport(ctx, &report, operation, state, err)
	}
	if err := d.supervisor().Start(ctx, RoleAuth); err != nil {
		report.Errors = append(report.Errors, "start auth service: "+err.Error())
		return d.rollbackAndReport(ctx, &report, operation, state, err)
	}
	if err := d.supervisor().Start(ctx, RoleGame); err != nil {
		report.Errors = append(report.Errors, "start game server: "+err.Error())
		return d.rollbackAndReport(ctx, &report, operation, state, err)
	}

	// Health asserts the live build, protocol, and content version.
	report.Stage = StageHealth
	if err := d.record(operation, StageHealth, "begin", "", nil); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return d.rollbackAndReport(ctx, &report, operation, state, err)
	}
	if err := d.checkHealth(ctx, release.Expected); err != nil {
		report.Errors = append(report.Errors, "new build health check failed: "+err.Error())
		_ = d.record(operation, StageHealth, "failed", err.Error(), nil)
		return d.rollbackAndReport(ctx, &report, operation, state, err)
	}

	report.Stage = StageComplete
	if err := d.record(operation, StageComplete, "complete", "", nil); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return finish(StatusFailed, ExitFailed)
	}
	return finish(StatusDeployed, ExitDeployed)
}

func (d *Deployer) notify(ctx context.Context, report Report) {
	if d.opts.Alerter == nil {
		return
	}
	switch {
	case report.Status == StatusDeployed,
		report.Status == StatusRolledBack && report.ExitCode == ExitDeployed:
		_, _ = d.opts.Alerter.Recover(
			ctx, "rpg-godot-deploy/deploy_failed", "code deploy succeeded",
		)
	case report.Status == StatusFailed,
		report.Status == StatusRolledBack:
		message := strings.Join(report.Errors, "; ")
		if strings.TrimSpace(message) == "" {
			message = "code deploy failed at stage " + report.Stage
		}
		_, _ = d.opts.Alerter.Raise(ctx, alert.Event{
			Event:       "deploy_failed",
			Service:     "rpg-godot-deploy",
			Severity:    "error",
			Message:     message,
			Fingerprint: "rpg-godot-deploy/deploy_failed",
			Data: map[string]string{
				"operation": report.Operation,
				"stage":     report.Stage,
				"status":    report.Status,
			},
		})
	}
}

// rollbackAndReport restores the previous build and snapshot, then returns the
// report with the appropriate outcome. A rollback failure is reported as
// failed, never as a successful deploy.
func (d *Deployer) rollbackAndReport(
	ctx context.Context,
	report *Report,
	operation string,
	state rollbackState,
	cause error,
) Report {
	report.Stage = StageRollback
	if err := d.rollback(ctx, operation, state); err != nil {
		report.Errors = append(report.Errors, "rollback failed: "+err.Error())
		_ = d.record(operation, StageFailed, "failed", err.Error(), nil)
		report.Status = StatusFailed
		report.ExitCode = ExitFailed
		report.FinishedAt = d.now().UTC()
		return *report
	}
	report.RolledBack = true
	report.Status = StatusRolledBack
	report.ExitCode = ExitFailed
	report.FinishedAt = d.now().UTC()
	return *report
}

func (d *Deployer) rollback(ctx context.Context, operation string, state rollbackState) error {
	var problems []string
	// A journal write failure must not prevent the restore itself; safety
	// wins, and the problem is still reported.
	if err := d.record(operation, StageRollback, "begin", "", map[string]string{
		"snapshot": state.Snapshot,
	}); err != nil {
		problems = append(problems, "journal rollback start: "+err.Error())
	}

	// Stop anything that may have started. A stop error is recorded but does
	// not prevent the restore; the next start attempt will fail closed.
	if err := d.supervisor().Stop(ctx, RoleGame); err != nil {
		problems = append(problems, "stop game server during rollback: "+err.Error())
	}
	if err := d.supervisor().Stop(ctx, RoleAuth); err != nil {
		problems = append(problems, "stop auth during rollback: "+err.Error())
	}

	for index := len(state.Binaries) - 1; index >= 0; index-- {
		binary := state.Binaries[index]
		if err := restoreBinary(binary); err != nil {
			problems = append(problems, err.Error())
		}
	}

	if !state.SkipDatabaseRestore && state.Snapshot != "" && state.Database != "" {
		if err := RestoreDatabaseSnapshot(ctx, state.Snapshot, state.Database); err != nil {
			problems = append(problems, "restore database snapshot: "+err.Error())
		}
	}

	if err := d.supervisor().Start(ctx, RoleAuth); err != nil {
		problems = append(problems, "start auth after rollback: "+err.Error())
	}
	if err := d.supervisor().Start(ctx, RoleGame); err != nil {
		problems = append(problems, "start game server after rollback: "+err.Error())
	}
	if len(problems) == 0 {
		if err := d.checkHealth(ctx, state.Previous); err != nil {
			problems = append(problems, "restored build health check failed: "+err.Error())
		}
	}

	if len(problems) > 0 {
		joined := strings.Join(problems, "; ")
		_ = d.record(operation, StageFailed, "rollback_failed", joined, nil)
		return errors.New(joined)
	}
	if err := d.record(operation, StageRolledBack, "complete", "", map[string]string{
		"snapshot": state.Snapshot,
	}); err != nil {
		return fmt.Errorf("journal rollback completion: %w", err)
	}
	return nil
}

func (d *Deployer) validatePreflight(release Release) error {
	var problems []string
	if strings.TrimSpace(d.opts.Status.DatabasePath) == "" {
		problems = append(problems, "auth database path is not configured")
	}
	if strings.TrimSpace(d.opts.Deployment.ServerBinary) == "" {
		problems = append(problems, "game server install path is not configured")
	}
	if strings.TrimSpace(d.opts.Deployment.AuthBinary) == "" {
		problems = append(problems, "auth binary install path is not configured")
	}
	if strings.TrimSpace(d.opts.Deployment.SnapshotDir) == "" {
		problems = append(problems, "snapshot directory is not configured")
	}
	if strings.TrimSpace(d.opts.Deployment.BackupDir) == "" {
		problems = append(problems, "build backup directory is not configured")
	}
	if d.opts.Backup == nil {
		problems = append(problems, "encrypted off-site backup is not configured; refusing to deploy without a backup")
	}
	if strings.TrimSpace(release.ServerArtifact) == "" {
		problems = append(problems, "release has no server artifact")
	}
	if len(problems) > 0 {
		return errors.New(strings.Join(problems, "; "))
	}
	for _, directory := range []string{
		d.opts.Deployment.SnapshotDir,
		d.opts.Deployment.BackupDir,
		filepath.Dir(d.opts.Deployment.ServerBinary),
		filepath.Dir(d.opts.Deployment.AuthBinary),
	} {
		if err := os.MkdirAll(directory, 0o750); err != nil {
			return fmt.Errorf("prepare directory %s: %w", directory, err)
		}
	}
	return nil
}

func (d *Deployer) waitForAutosave(ctx context.Context, game status.GameReport) (status.GameReport, error) {
	deadline := time.Now().Add(d.opts.Deployment.AutosaveBudget())
	for {
		if game.ConnectedPlayersKnown && game.ConnectedPlayers != nil && *game.ConnectedPlayers > 0 {
			return game, fmt.Errorf("%d player(s) connected", *game.ConnectedPlayers)
		}
		if game.ConnectedPlayersKnown &&
			game.Autosave.TownSaves > 0 &&
			!game.Autosave.TownPending &&
			!game.Autosave.TownInFlight {
			return game, nil
		}
		if time.Now().After(deadline) {
			return game, fmt.Errorf(
				"autosave did not complete within %s (town saves %d, pending %t, in flight %t)",
				d.opts.Deployment.AutosaveBudget(),
				game.Autosave.TownSaves,
				game.Autosave.TownPending,
				game.Autosave.TownInFlight,
			)
		}
		select {
		case <-ctx.Done():
			return game, ctx.Err()
		case <-time.After(d.opts.PollInterval):
		}
		next, err := d.game(ctx)
		if err != nil {
			return game, fmt.Errorf("re-probe player count while waiting for autosave: %w", err)
		}
		game = next
	}
}

func (d *Deployer) occupiedError(ctx context.Context) (bool, error) {
	game, err := d.game(ctx)
	if err != nil {
		return true, fmt.Errorf("connected player count is unavailable; treating the server as occupied: %w", err)
	}
	if !game.ConnectedPlayersKnown || game.ConnectedPlayers == nil {
		return true, errors.New("connected player count is unknown; treating the server as occupied")
	}
	if *game.ConnectedPlayers > 0 {
		return true, fmt.Errorf("%d player(s) connected", *game.ConnectedPlayers)
	}
	return false, nil
}

func (d *Deployer) restoreRunning(ctx context.Context, report *Report) {
	if err := d.supervisor().Start(ctx, RoleAuth); err != nil {
		report.Errors = append(report.Errors, "restart auth after a failed stop: "+err.Error())
	}
	if err := d.supervisor().Start(ctx, RoleGame); err != nil {
		report.Errors = append(report.Errors, "restart game server after a failed stop: "+err.Error())
	}
}

func (d *Deployer) game(ctx context.Context) (status.GameReport, error) {
	if d.opts.Game != nil {
		return d.opts.Game(ctx), nil
	}
	report := status.ProbeGame(
		ctx,
		d.opts.Status.GameAdmin,
		d.opts.Status.GameProbeTimeout(),
		d.now().UTC(),
	)
	if report.Status != "ok" && report.Error != "" {
		return report, errors.New(report.Error)
	}
	return report, nil
}

func (d *Deployer) supervisor() Supervisor {
	if d.opts.Supervisor != nil {
		return d.opts.Supervisor
	}
	return NewSystemdSupervisor(d.opts.Runner, d.opts.Deployment.AuthService, d.opts.Deployment.GameService)
}

func (d *Deployer) health() HealthChecker {
	if d.opts.Health != nil {
		return d.opts.Health
	}
	return StatusHealth{Status: d.opts.Status, Now: d.now}
}

// checkHealth retries until the service has had a chance to bind. A single
// immediate probe after `systemctl start` would roll back a healthy build just
// because it was still starting.
func (d *Deployer) checkHealth(ctx context.Context, expect Expectation) error {
	deadline := time.Now().Add(d.opts.Deployment.HealthBudget())
	var last error
	for {
		last = d.health().Check(ctx, expect)
		if last == nil {
			return nil
		}
		if time.Now().After(deadline) {
			return last
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(d.opts.PollInterval):
		}
	}
}

func (d *Deployer) record(operation, stage, action, detail string, data map[string]string) error {
	return d.opts.Journal.Append(JournalEntry{
		Operation: operation,
		Stage:     stage,
		Action:    action,
		Detail:    detail,
		Data:      data,
	})
}

func (d *Deployer) incompleteOperation() (string, []JournalEntry, bool) {
	entries, err := ReadJournal(d.opts.Journal.Path())
	if err != nil || len(entries) == 0 {
		return "", nil, false
	}
	operation, operationEntries, ok := LatestOperation(entries)
	if !ok || len(operationEntries) == 0 {
		return "", nil, false
	}
	if TerminalStage(lastStage(operationEntries)) {
		return "", nil, false
	}
	return operation, operationEntries, true
}

func lastStage(entries []JournalEntry) string {
	if len(entries) == 0 {
		return ""
	}
	return entries[len(entries)-1].Stage
}

func expectationFromGame(game status.GameReport) Expectation {
	expectation := Expectation{Build: game.Build}
	if game.Protocol != nil {
		expectation.Protocol = *game.Protocol
	}
	if game.Content.Status == "ok" {
		expectation.ContentVersion = game.Content.Version
	}
	return expectation
}

// binaryState records one installed artifact so a rollback can restore the
// exact previous file, or remove a file that did not exist before.
type binaryState struct {
	Role     Role
	Target   string
	Artifact string
	Backup   string
	Existed  bool
	Changed  bool
}

func (b binaryState) journalData() map[string]string {
	role := string(b.Role)
	return map[string]string{
		role + "_target":  b.Target,
		role + "_backup":  b.Backup,
		role + "_existed": fmt.Sprint(b.Existed),
		role + "_changed": fmt.Sprint(b.Changed),
	}
}

// rollbackState is the in-memory (and journaled) material needed to undo a
// partially applied deploy.
type rollbackState struct {
	Snapshot string
	Database string
	Previous Expectation
	Binaries []binaryState
	// SkipDatabaseRestore is used by journal recovery when no migration was
	// recorded. The snapshot was taken just before the stop, so restoring it
	// would only discard writes made in that short window.
	SkipDatabaseRestore bool
}

func backupAndInstall(state binaryState, backupDir string) (binaryState, error) {
	if strings.TrimSpace(state.Artifact) == "" {
		return state, nil
	}
	if samePath(state.Artifact, state.Target) {
		return state, nil
	}
	if err := os.MkdirAll(backupDir, 0o750); err != nil {
		return state, fmt.Errorf("create build backup directory: %w", err)
	}
	if info, err := os.Stat(state.Target); err == nil {
		state.Existed = true
		state.Backup = filepath.Join(backupDir, filepath.Base(state.Target))
		if err := copyFile(state.Target, state.Backup, info.Mode().Perm()); err != nil {
			return state, fmt.Errorf("back up %s: %w", state.Role, err)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return state, fmt.Errorf("inspect current %s binary: %w", state.Role, err)
	}
	if err := installFile(state.Artifact, state.Target); err != nil {
		return state, fmt.Errorf("install %s: %w", state.Role, err)
	}
	state.Changed = true
	return state, nil
}

func restoreBinary(state binaryState) error {
	if !state.Changed {
		return nil
	}
	if !state.Existed {
		if err := os.Remove(state.Target); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("remove installed %s: %w", state.Role, err)
		}
		return nil
	}
	if state.Backup == "" {
		return fmt.Errorf("no backup for previous %s binary", state.Role)
	}
	if _, err := os.Stat(state.Backup); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			// The journal intent can be written just before the backup. A
			// missing backup means the install never started, so the running
			// binary is still the previous one.
			return nil
		}
		return fmt.Errorf("inspect %s backup: %w", state.Role, err)
	}
	return copyFile(state.Backup, state.Target, 0o755)
}

func installFile(source, target string) error {
	if err := os.MkdirAll(filepath.Dir(target), 0o750); err != nil {
		return err
	}
	temporary, err := os.CreateTemp(filepath.Dir(target), filepath.Base(target)+".new-*")
	if err != nil {
		return err
	}
	temporaryPath := temporary.Name()
	cleanup := func() {
		_ = temporary.Close()
		_ = os.Remove(temporaryPath)
	}
	input, err := os.Open(source)
	if err != nil {
		cleanup()
		return err
	}
	if _, err := io.Copy(temporary, input); err != nil {
		_ = input.Close()
		cleanup()
		return err
	}
	if err := input.Close(); err != nil {
		cleanup()
		return err
	}
	if err := temporary.Chmod(0o755); err != nil {
		cleanup()
		return err
	}
	if err := temporary.Sync(); err != nil {
		cleanup()
		return err
	}
	if err := temporary.Close(); err != nil {
		_ = os.Remove(temporaryPath)
		return err
	}
	if err := os.Rename(temporaryPath, target); err != nil {
		_ = os.Remove(temporaryPath)
		return err
	}
	if directory, err := os.Open(filepath.Dir(target)); err == nil {
		_ = directory.Sync()
		_ = directory.Close()
	}
	return nil
}

func copyFile(source, target string, mode os.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(target), 0o750); err != nil {
		return err
	}
	input, err := os.Open(source)
	if err != nil {
		return err
	}
	defer input.Close()
	temporary, err := os.CreateTemp(filepath.Dir(target), filepath.Base(target)+".tmp-*")
	if err != nil {
		return err
	}
	temporaryPath := temporary.Name()
	cleanup := func() {
		_ = temporary.Close()
		_ = os.Remove(temporaryPath)
	}
	if _, err := io.Copy(temporary, input); err != nil {
		cleanup()
		return err
	}
	if err := temporary.Chmod(mode); err != nil {
		cleanup()
		return err
	}
	if err := temporary.Sync(); err != nil {
		cleanup()
		return err
	}
	if err := temporary.Close(); err != nil {
		_ = os.Remove(temporaryPath)
		return err
	}
	if err := os.Rename(temporaryPath, target); err != nil {
		_ = os.Remove(temporaryPath)
		return err
	}
	return nil
}

func samePath(first, second string) bool {
	firstAbs, firstErr := filepath.Abs(first)
	secondAbs, secondErr := filepath.Abs(second)
	if firstErr != nil || secondErr != nil {
		return filepath.Clean(first) == filepath.Clean(second)
	}
	return firstAbs == secondAbs
}
