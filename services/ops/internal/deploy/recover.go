package deploy

import (
	"context"
	"strconv"
	"strings"
)

// StatusNothingToRecover means the journal has no interrupted operation.
const StatusNothingToRecover = "nothing_to_recover"

// Recover rolls an interrupted deploy back to the previous build and snapshot
// using the paths recorded in the on-disk journal. It refuses without --yes.
// It sends the same deduplicated failure/recovery alerts as a normal deploy.
func (d *Deployer) Recover(ctx context.Context) Report {
	report := d.recoverRun(ctx)
	d.notify(ctx, report)
	return report
}

func (d *Deployer) recoverRun(ctx context.Context) Report {
	started := d.now().UTC()
	report := Report{
		SchemaVersion: CurrentSchemaVersion,
		Stage:         StageRollback,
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
	if !d.opts.Confirm {
		report.Errors = append(report.Errors, "refusing recovery without --yes")
		return finish(StatusRefused, ExitUsage)
	}

	entries, err := ReadJournal(d.opts.Journal.Path())
	if err != nil {
		report.Errors = append(report.Errors, err.Error())
		return finish(StatusFailed, ExitFailed)
	}
	operation, operationEntries, ok := LatestOperation(entries)
	if !ok {
		report.Errors = append(report.Errors, "no deploy operation is recorded in the journal")
		return finish(StatusNothingToRecover, ExitDeployed)
	}
	report.Operation = operation
	if TerminalStage(lastStage(operationEntries)) {
		report.Stage = lastStage(operationEntries)
		report.Errors = append(report.Errors, "the latest deploy operation is already complete")
		return finish(StatusNothingToRecover, ExitDeployed)
	}

	data := MergeData(operationEntries)
	previous := Expectation{
		Build:          data["old_build"],
		ContentVersion: data["old_content"],
	}
	if protocol, err := strconv.Atoi(strings.TrimSpace(data["old_protocol"])); err == nil {
		previous.Protocol = protocol
	}
	report.Previous = &previous

	state := rollbackState{
		Snapshot: data["snapshot"],
		Database: firstNonEmpty(data["database"], d.opts.Status.DatabasePath),
		Previous: previous,
		Binaries: []binaryState{
			binaryFromJournal(RoleGame, data, d.opts.Deployment.ServerBinary),
			binaryFromJournal(RoleAuth, data, d.opts.Deployment.AuthBinary),
		},
	}
	report.Snapshot = state.Snapshot
	report.Database = state.Database

	changed := false
	for _, binary := range state.Binaries {
		if binary.Changed {
			changed = true
		}
	}
	migrationRan := false
	stopStarted := false
	for _, entry := range operationEntries {
		switch entry.Stage {
		case StageMigrate, StageStart, StageHealth, StageRollback:
			migrationRan = true
		case StageStop:
			stopStarted = true
		}
	}
	// Only restore the database when a migration may have changed it. A crash
	// between the snapshot and the stop leaves the live database authoritative.
	state.SkipDatabaseRestore = !migrationRan

	if state.Snapshot == "" {
		if changed {
			report.Errors = append(report.Errors, "journal has changed binaries but no snapshot path; manual recovery is required")
			_ = d.record(operation, StageFailed, "failed", "missing snapshot", nil)
			return finish(StatusFailed, ExitFailed)
		}
		report.Stage = StageAborted
		_ = d.record(operation, StageAborted, "nothing", "no snapshot or binary change to restore", nil)
		report.Errors = append(report.Errors, "no destructive step was recorded; nothing to restore")
		return finish(StatusNothingToRecover, ExitDeployed)
	}
	if !changed && !migrationRan && !stopStarted {
		// The process died before it stopped anything.
		report.Stage = StageAborted
		_ = d.record(operation, StageAborted, "nothing", "deploy did not reach a destructive step", nil)
		report.Errors = append(report.Errors, "no destructive step was recorded; nothing to restore")
		return finish(StatusNothingToRecover, ExitDeployed)
	}
	if err := d.record(operation, StageRollback, "recover", "operator requested recovery", map[string]string{
		"snapshot": state.Snapshot,
	}); err != nil {
		report.Errors = append(report.Errors, err.Error())
		return finish(StatusFailed, ExitFailed)
	}
	if err := d.rollback(ctx, operation, state); err != nil {
		report.Errors = append(report.Errors, "recovery failed: "+err.Error())
		_ = d.record(operation, StageFailed, "failed", err.Error(), nil)
		return finish(StatusFailed, ExitFailed)
	}
	report.RolledBack = true
	return finish(StatusRolledBack, ExitDeployed)
}

func binaryFromJournal(role Role, data map[string]string, fallbackTarget string) binaryState {
	prefix := string(role)
	target := firstNonEmpty(data[prefix+"_target"], fallbackTarget)
	existed, _ := strconv.ParseBool(strings.TrimSpace(data[prefix+"_existed"]))
	changed, _ := strconv.ParseBool(strings.TrimSpace(data[prefix+"_changed"]))
	return binaryState{
		Role:    role,
		Target:  target,
		Backup:  data[prefix+"_backup"],
		Existed: existed,
		Changed: changed,
	}
}
