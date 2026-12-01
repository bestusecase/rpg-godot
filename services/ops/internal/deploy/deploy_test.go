package deploy

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/ops/internal/alert"
	"github.com/bestusecase/rpg-godot/services/ops/internal/backup"
	"github.com/bestusecase/rpg-godot/services/ops/internal/config"
	"github.com/bestusecase/rpg-godot/services/ops/internal/status"

	_ "modernc.org/sqlite"
)

// fakeSupervisor records stop/start calls and can fail selected roles.
type fakeSupervisor struct {
	mu       sync.Mutex
	calls    []string
	stopErr  map[Role]error
	startErr map[Role]error
	stopped  map[Role]bool
}

func newFakeSupervisor() *fakeSupervisor {
	return &fakeSupervisor{
		stopErr:  map[Role]error{},
		startErr: map[Role]error{},
		stopped:  map[Role]bool{},
	}
}

func (f *fakeSupervisor) Stop(_ context.Context, role Role) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, "stop:"+string(role))
	if err := f.stopErr[role]; err != nil {
		return err
	}
	f.stopped[role] = true
	return nil
}

func (f *fakeSupervisor) Start(_ context.Context, role Role) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, "start:"+string(role))
	if err := f.startErr[role]; err != nil {
		return err
	}
	f.stopped[role] = false
	return nil
}

func (f *fakeSupervisor) snapshotCalls() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.calls...)
}

// fakeMigrator can mutate the database before failing, proving rollback
// restores the snapshot rather than merely restarting the old binary.
type fakeMigrator struct {
	mu     sync.Mutex
	calls  int
	err    error
	mutate func() error
}

func (f *fakeMigrator) Migrate(context.Context) error {
	f.mu.Lock()
	f.calls++
	mutate := f.mutate
	err := f.err
	f.mu.Unlock()
	if mutate != nil {
		if mutateErr := mutate(); mutateErr != nil {
			return mutateErr
		}
	}
	return err
}

type fakeHealth struct {
	mu     sync.Mutex
	calls  []Expectation
	failOn func(Expectation) error
}

func (f *fakeHealth) Check(_ context.Context, expect Expectation) error {
	f.mu.Lock()
	f.calls = append(f.calls, expect)
	failOn := f.failOn
	f.mu.Unlock()
	if failOn != nil {
		return failOn(expect)
	}
	return nil
}

func (f *fakeHealth) snapshotCalls() []Expectation {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]Expectation(nil), f.calls...)
}

type recordingAlerter struct {
	mu         sync.Mutex
	raised     []alert.Event
	recoveries []string
}

func (r *recordingAlerter) Raise(_ context.Context, event alert.Event) (bool, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.raised = append(r.raised, event)
	return true, nil
}

func (r *recordingAlerter) Recover(_ context.Context, fingerprint, _ string) (bool, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.recoveries = append(r.recoveries, fingerprint)
	return true, nil
}

func (r *recordingAlerter) snapshot() ([]alert.Event, []string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]alert.Event(nil), r.raised...), append([]string(nil), r.recoveries...)
}

type fakeOffsiteBackup struct {
	mu     sync.Mutex
	calls  int
	result backup.Report
	err    error
}

func (f *fakeOffsiteBackup) BackupSnapshot(
	_ context.Context, _, _ string, _ time.Time,
) (backup.Report, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls++
	return f.result, f.err
}

func (f *fakeOffsiteBackup) callCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.calls
}

type gameProbe struct {
	mu      sync.Mutex
	reports []status.GameReport
	index   int
	err     error
}

func (g *gameProbe) probe(context.Context) status.GameReport {
	g.mu.Lock()
	defer g.mu.Unlock()
	if len(g.reports) == 0 {
		return status.GameReport{Status: "unavailable", Error: g.err.Error()}
	}
	index := g.index
	if index >= len(g.reports) {
		index = len(g.reports) - 1
	}
	g.index++
	return g.reports[index]
}

func emptyGame(players int, saves int) status.GameReport {
	count := players
	protocol := 1
	return status.GameReport{
		Status:                "ok",
		ConnectedPlayers:      &count,
		ConnectedPlayersKnown: true,
		Build:                 "old-build",
		Protocol:              &protocol,
		Content:               status.ContentVersion{Status: "ok", Version: "1.8.0"},
		Autosave: status.GameAutosave{
			TownSaves: saves,
		},
	}
}

type deployFixture struct {
	dir        string
	database   string
	releaseDir string
	deployment config.Deployment
	release    Release
	supervisor *fakeSupervisor
	migrator   *fakeMigrator
	health     *fakeHealth
	probe      *gameProbe
	journal    *Journal
	backup     *backup.Manager
	alerter    *recordingAlerter
}

func newFixture(t *testing.T) *deployFixture {
	t.Helper()
	dir := t.TempDir()
	database := filepath.Join(dir, "online", "auth.db")
	createTestDatabase(t, database)

	releaseDir := filepath.Join(dir, "release")
	if err := os.MkdirAll(releaseDir, 0o755); err != nil {
		t.Fatal(err)
	}
	serverArtifact := filepath.Join(releaseDir, "RpgGodotServer-linux-x86_64")
	authArtifact := filepath.Join(releaseDir, "portal")
	writeFile(t, serverArtifact, "new server binary")
	writeFile(t, authArtifact, "new auth binary")

	serverBinary := filepath.Join(dir, "bin", "rpg-godot-server")
	authBinary := filepath.Join(dir, "bin", "portal")
	writeFile(t, serverBinary, "old server binary")
	writeFile(t, authBinary, "old auth binary")

	deployment := config.Deployment{
		ReleaseDir:      releaseDir,
		ServerArtifact:  serverArtifact,
		AuthArtifact:    authArtifact,
		ServerBinary:    serverBinary,
		AuthBinary:      authBinary,
		SnapshotDir:     filepath.Join(dir, "snapshots"),
		BackupDir:       filepath.Join(dir, "builds"),
		JournalPath:     filepath.Join(dir, "deploy-journal.jsonl"),
		AuthService:     "rpg-godot-auth.service",
		GameService:     "rpg-godot-server.service",
		DeployTimeout:   "20s",
		AutosaveTimeout: "2s",
		HealthTimeout:   "20ms",
	}
	journal, err := OpenJournal(deployment.JournalPath, nil)
	if err != nil {
		t.Fatal(err)
	}

	keyFile := filepath.Join(dir, "backup.key")
	keyMaterial := make([]byte, 32)
	if _, err := rand.Read(keyMaterial); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(keyFile, []byte(hex.EncodeToString(keyMaterial)), 0o600); err != nil {
		t.Fatal(err)
	}
	manager, err := backup.New(backup.Options{
		DatabasePath:  database,
		WorkDir:       filepath.Join(dir, "backup-work"),
		Destination:   "local",
		LocalDir:      filepath.Join(dir, "offsite"),
		KeyFile:       keyFile,
		RetentionDays: 30,
	})
	if err != nil {
		t.Fatal(err)
	}

	fixture := &deployFixture{
		dir:        dir,
		database:   database,
		releaseDir: releaseDir,
		deployment: deployment,
		release: Release{
			Dir:            releaseDir,
			ServerArtifact: serverArtifact,
			AuthArtifact:   authArtifact,
			Expected:       Expectation{Build: "new-build", Protocol: 1, ContentVersion: "1.9.0"},
		},
		supervisor: newFakeSupervisor(),
		migrator:   &fakeMigrator{},
		health:     &fakeHealth{},
		probe:      &gameProbe{reports: []status.GameReport{emptyGame(0, 1)}},
		journal:    journal,
		backup:     manager,
		alerter:    &recordingAlerter{},
	}
	return fixture
}

func (f *deployFixture) options(confirm bool) Options {
	return Options{
		Status: config.Status{
			DatabasePath:    f.database,
			GameAdmin:       "127.0.0.1:1",
			AuthURL:         "http://127.0.0.1:1",
			GameTimeout:     "1s",
			AuthTimeout:     "1s",
			DatabaseTimeout: "1s",
		},
		Deployment:   f.deployment,
		Release:      f.release,
		Confirm:      confirm,
		Supervisor:   f.supervisor,
		Migrator:     f.migrator,
		Health:       f.health,
		Journal:      f.journal,
		Backup:       f.backup,
		Alerter:      f.alerter,
		Game:         f.probe.probe,
		Now:          func() time.Time { return time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC) },
		Operation:    "op-test",
		PollInterval: time.Millisecond,
	}
}

func TestDeployRefusesWhilePlayersConnected(t *testing.T) {
	fixture := newFixture(t)
	fixture.probe.reports = []status.GameReport{emptyGame(2, 4)}

	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())

	if report.Status != StatusRefused || report.ExitCode != ExitRefused {
		t.Fatalf("report = %+v", report)
	}
	if report.ConnectedPlayers == nil || *report.ConnectedPlayers != 2 {
		t.Fatalf("players = %v", report.ConnectedPlayers)
	}
	if calls := fixture.supervisor.snapshotCalls(); len(calls) != 0 {
		t.Fatalf("destructive calls happened: %v", calls)
	}
	if count := fixture.migrator.calls; count != 0 {
		t.Fatalf("migrations ran: %d", count)
	}
	if snapshots := snapshotFiles(t, fixture.deployment.SnapshotDir); len(snapshots) != 0 {
		t.Fatalf("snapshot taken: %v", snapshots)
	}
	assertJournalStage(t, fixture.deployment.JournalPath, StageRefused)
}

func TestDeployRefusesWhenPlayerCountUnknown(t *testing.T) {
	fixture := newFixture(t)
	unknown := emptyGame(0, 1)
	unknown.ConnectedPlayers = nil
	unknown.ConnectedPlayersKnown = false
	unknown.Status = "ok"
	fixture.probe.reports = []status.GameReport{unknown}

	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())

	if report.Status != StatusRefused || report.ExitCode != ExitRefused {
		t.Fatalf("report = %+v", report)
	}
	if report.ConnectedPlayersKnown {
		t.Fatal("unknown count reported as known")
	}
	if calls := fixture.supervisor.snapshotCalls(); len(calls) != 0 {
		t.Fatalf("destructive calls happened: %v", calls)
	}
	if snapshots := snapshotFiles(t, fixture.deployment.SnapshotDir); len(snapshots) != 0 {
		t.Fatalf("snapshot taken: %v", snapshots)
	}
}

func TestDeployRefusesWhenAdminUnavailable(t *testing.T) {
	fixture := newFixture(t)
	fixture.probe.reports = nil
	fixture.probe.err = errors.New("connection refused")

	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())

	if report.Status != StatusRefused || report.ExitCode != ExitRefused {
		t.Fatalf("report = %+v", report)
	}
	if calls := fixture.supervisor.snapshotCalls(); len(calls) != 0 {
		t.Fatalf("destructive calls happened: %v", calls)
	}
}

func TestDeployRequiresConfirmation(t *testing.T) {
	fixture := newFixture(t)
	instance, err := New(fixture.options(false))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())
	if report.Status != StatusRefused || report.ExitCode != ExitUsage {
		t.Fatalf("report = %+v", report)
	}
	if calls := fixture.supervisor.snapshotCalls(); len(calls) != 0 {
		t.Fatalf("destructive calls happened: %v", calls)
	}
}

func TestDeployRequiresOffsiteBackup(t *testing.T) {
	fixture := newFixture(t)
	options := fixture.options(true)
	options.Backup = nil

	instance, err := New(options)
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())
	if report.Status != StatusFailed || report.ExitCode != ExitUsage {
		t.Fatalf("report = %+v", report)
	}
	if !strings.Contains(strings.Join(report.Errors, " "), "off-site backup is not configured") {
		t.Fatalf("errors = %v", report.Errors)
	}
	if calls := fixture.supervisor.snapshotCalls(); len(calls) != 0 {
		t.Fatalf("destructive calls happened: %v", calls)
	}
	if snapshots := snapshotFiles(t, fixture.deployment.SnapshotDir); len(snapshots) != 0 {
		t.Fatalf("snapshot taken before the backup preflight: %v", snapshots)
	}
}

func TestOffsiteBackupFailureAbortsBeforeStop(t *testing.T) {
	fixture := newFixture(t)
	offsite := &fakeOffsiteBackup{err: errors.New("upload unavailable")}
	options := fixture.options(true)
	options.Backup = offsite

	instance, err := New(options)
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())
	if report.Status != StatusFailed || report.ExitCode != ExitFailed {
		t.Fatalf("report = %+v", report)
	}
	if report.Stage != StageOffsite {
		t.Fatalf("stage = %q", report.Stage)
	}
	if offsite.callCount() != 1 {
		t.Fatalf("backup calls = %d", offsite.callCount())
	}
	if calls := fixture.supervisor.snapshotCalls(); len(calls) != 0 {
		t.Fatalf("services were stopped before the off-site backup succeeded: %v", calls)
	}
}

func TestDeploySuccess(t *testing.T) {
	fixture := newFixture(t)

	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())

	if report.Status != StatusDeployed || report.ExitCode != ExitDeployed {
		t.Fatalf("report = %+v", report)
	}
	if report.Snapshot == "" {
		t.Fatal("no snapshot recorded")
	}
	if report.Backup == "" || report.BackupKeyID == "" {
		t.Fatalf("no encrypted off-site backup recorded: %+v", report)
	}
	if _, err := os.Stat(filepath.Join(fixture.dir, "offsite", report.Backup)); err != nil {
		t.Fatalf("off-site backup missing: %v", err)
	}
	if _, err := VerifySnapshot(context.Background(), report.Snapshot); err != nil {
		t.Fatalf("snapshot is not consistent: %v", err)
	}
	wantOrder := []string{"stop:server", "stop:auth", "start:auth", "start:server"}
	if calls := fixture.supervisor.snapshotCalls(); !equalStrings(calls, wantOrder) {
		t.Fatalf("supervisor calls = %v, want %v", calls, wantOrder)
	}
	if got := readFile(t, fixture.deployment.ServerBinary); got != "new server binary" {
		t.Fatalf("server binary = %q", got)
	}
	if got := readFile(t, fixture.deployment.AuthBinary); got != "new auth binary" {
		t.Fatalf("auth binary = %q", got)
	}
	healthCalls := fixture.health.snapshotCalls()
	if len(healthCalls) != 1 || healthCalls[0] != fixture.release.Expected {
		t.Fatalf("health calls = %+v", healthCalls)
	}
	assertJournalStage(t, fixture.deployment.JournalPath, StageComplete)
	entries, err := ReadJournal(fixture.deployment.JournalPath)
	if err != nil {
		t.Fatal(err)
	}
	offsiteJournaled := false
	for _, entry := range entries {
		if entry.Stage == StageOffsite && entry.Action == "complete" && entry.Data["backup"] != "" {
			offsiteJournaled = true
		}
	}
	if !offsiteJournaled {
		t.Fatal("the deploy journal did not record the encrypted off-site backup")
	}
}

func TestMigrationFailureRollsBackBuildAndDatabase(t *testing.T) {
	fixture := newFixture(t)
	fixture.migrator.mutate = func() error {
		return execSQL(fixture.database, `INSERT INTO marker (value) VALUES ('migration-wrote-this')`)
	}
	fixture.migrator.err = errors.New("migration 9 failed")

	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())

	if report.Status != StatusRolledBack || report.ExitCode != ExitFailed || !report.RolledBack {
		t.Fatalf("report = %+v", report)
	}
	if got := readFile(t, fixture.deployment.ServerBinary); got != "old server binary" {
		t.Fatalf("server binary after rollback = %q", got)
	}
	if got := readFile(t, fixture.deployment.AuthBinary); got != "old auth binary" {
		t.Fatalf("auth binary after rollback = %q", got)
	}
	if count := countRows(t, fixture.database, "migration-wrote-this"); count != 0 {
		t.Fatalf("database was not restored: %d migrated rows", count)
	}
	if count := countRows(t, fixture.database, "before-deploy"); count != 1 {
		t.Fatalf("pre-deploy row missing after restore: %d", count)
	}
	healthCalls := fixture.health.snapshotCalls()
	if len(healthCalls) != 1 || healthCalls[0].Build != "old-build" {
		t.Fatalf("rollback health calls = %+v", healthCalls)
	}
	assertJournalStage(t, fixture.deployment.JournalPath, StageRolledBack)
}

func TestHealthFailureRollsBackBuildAndDatabase(t *testing.T) {
	fixture := newFixture(t)
	fixture.migrator.mutate = func() error {
		return execSQL(fixture.database, `INSERT INTO marker (value) VALUES ('new-build-migrated')`)
	}
	fixture.health.failOn = func(expect Expectation) error {
		if expect.Build == "new-build" {
			return errors.New("new build reported the wrong protocol")
		}
		return nil
	}

	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())

	if report.Status != StatusRolledBack || report.ExitCode != ExitFailed || !report.RolledBack {
		t.Fatalf("report = %+v", report)
	}
	if got := readFile(t, fixture.deployment.ServerBinary); got != "old server binary" {
		t.Fatalf("server binary after rollback = %q", got)
	}
	if count := countRows(t, fixture.database, "new-build-migrated"); count != 0 {
		t.Fatalf("database was not restored: %d migrated rows", count)
	}
	healthCalls := fixture.health.snapshotCalls()
	if len(healthCalls) < 2 {
		t.Fatalf("health calls = %+v", healthCalls)
	}
	if healthCalls[0].Build != "new-build" {
		t.Fatalf("first health call = %+v", healthCalls[0])
	}
	if last := healthCalls[len(healthCalls)-1]; last.Build != "old-build" {
		t.Fatalf("rollback health call = %+v", last)
	}
}

func TestHealthFailureWithFailingRollbackIsNotReportedAsSuccess(t *testing.T) {
	fixture := newFixture(t)
	fixture.health.failOn = func(expect Expectation) error {
		return errors.New("unhealthy")
	}

	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())

	if report.Status != StatusFailed || report.ExitCode != ExitFailed {
		t.Fatalf("report = %+v", report)
	}
	if report.RolledBack {
		t.Fatal("failed rollback reported as rolled back")
	}
}

func TestDeployRefusesWhenAutosaveNeverCompletes(t *testing.T) {
	fixture := newFixture(t)
	fixture.deployment.AutosaveTimeout = "20ms"
	pending := emptyGame(0, 0)
	pending.Autosave.TownPending = true
	fixture.probe.reports = []status.GameReport{pending}

	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())

	if report.Status != StatusFailed || report.ExitCode != ExitFailed {
		t.Fatalf("report = %+v", report)
	}
	if calls := fixture.supervisor.snapshotCalls(); len(calls) != 0 {
		t.Fatalf("stopped before autosave quiesced: %v", calls)
	}
	if snapshots := snapshotFiles(t, fixture.deployment.SnapshotDir); len(snapshots) != 0 {
		t.Fatalf("snapshot taken before autosave quiesced: %v", snapshots)
	}
}

func TestDeployRefusesWhenPlayerJoinsDuringAutosave(t *testing.T) {
	fixture := newFixture(t)
	joining := emptyGame(1, 0)
	joining.Autosave.TownPending = true
	fixture.probe.reports = []status.GameReport{emptyGame(0, 0), joining}

	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())

	if report.Status != StatusRefused || report.ExitCode != ExitRefused {
		t.Fatalf("report = %+v", report)
	}
	if calls := fixture.supervisor.snapshotCalls(); len(calls) != 0 {
		t.Fatalf("destructive calls happened: %v", calls)
	}
}

func TestRecoverRestoresJournaledBuildAndSnapshot(t *testing.T) {
	fixture := newFixture(t)
	// Pretend the deploy stopped after writing the journal's backup+snapshot
	// entries but before starting the new build.
	snapshot, err := TakeDatabaseSnapshot(
		context.Background(), fixture.database, fixture.deployment.SnapshotDir, "op-test", time.Now(),
	)
	if err != nil {
		t.Fatal(err)
	}
	backupDir := filepath.Join(fixture.deployment.BackupDir, "op-test")
	if err := os.MkdirAll(backupDir, 0o755); err != nil {
		t.Fatal(err)
	}
	serverBackup := filepath.Join(backupDir, "rpg-godot-server")
	authBackup := filepath.Join(backupDir, "portal")
	writeFile(t, serverBackup, "old server binary")
	writeFile(t, authBackup, "old auth binary")
	writeFile(t, fixture.deployment.ServerBinary, "half-installed server")
	writeFile(t, fixture.deployment.AuthBinary, "half-installed auth")
	if err := execSQL(fixture.database, `INSERT INTO marker (value) VALUES ('migration-wrote-this')`); err != nil {
		t.Fatal(err)
	}

	record := func(stage, action string, data map[string]string) {
		if err := fixture.journal.Append(JournalEntry{
			Operation: "op-test", Stage: stage, Action: action, Data: data,
		}); err != nil {
			t.Fatal(err)
		}
	}
	record(StagePreflight, "begin", map[string]string{
		"database":  fixture.database,
		"old_build": "old-build", "old_protocol": "1", "old_content": "1.8.0",
	})
	record(StageSnapshot, "complete", map[string]string{"snapshot": snapshot})
	record(StageBackup, "server", map[string]string{
		"server_target":  fixture.deployment.ServerBinary,
		"server_backup":  serverBackup,
		"server_existed": "true", "server_changed": "true",
	})
	record(StageBackup, "auth", map[string]string{
		"auth_target":  fixture.deployment.AuthBinary,
		"auth_backup":  authBackup,
		"auth_existed": "true", "auth_changed": "true",
	})
	record(StageMigrate, "begin", nil)

	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Recover(context.Background())

	if report.Status != StatusRolledBack || report.ExitCode != ExitDeployed {
		t.Fatalf("report = %+v", report)
	}
	if got := readFile(t, fixture.deployment.ServerBinary); got != "old server binary" {
		t.Fatalf("server binary = %q", got)
	}
	if count := countRows(t, fixture.database, "migration-wrote-this"); count != 0 {
		t.Fatalf("database not restored: %d rows", count)
	}
	healthCalls := fixture.health.snapshotCalls()
	if len(healthCalls) != 1 || healthCalls[0].Build != "old-build" {
		t.Fatalf("health calls = %+v", healthCalls)
	}
}

func TestRunRefusesWhenJournalHasInterruptedOperation(t *testing.T) {
	fixture := newFixture(t)
	if err := fixture.journal.Append(JournalEntry{
		Operation: "previous", Stage: StageMigrate, Action: "begin",
	}); err != nil {
		t.Fatal(err)
	}
	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())
	if report.Status != StatusRefused || report.ExitCode != ExitRefused {
		t.Fatalf("report = %+v", report)
	}
	if !strings.Contains(strings.Join(report.Errors, " "), "deploy recover") {
		t.Fatalf("refusal does not point at recovery: %v", report.Errors)
	}
	// The refusal must not become the latest terminal operation, or a second
	// call would silently start a deploy over the interrupted one.
	second := instance.Run(context.Background())
	if second.Status != StatusRefused {
		t.Fatalf("second run = %+v", second)
	}
	entries, err := ReadJournal(fixture.deployment.JournalPath)
	if err != nil {
		t.Fatal(err)
	}
	if operation, _, ok := LatestOperation(entries); !ok || operation != "previous" {
		t.Fatalf("latest operation = %q", operation)
	}
}

func TestPreflightFailureLeavesTerminalAbort(t *testing.T) {
	fixture := newFixture(t)
	fixture.deployment.ServerBinary = ""
	options := fixture.options(true)
	options.Deployment = fixture.deployment

	instance, err := New(options)
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())
	if report.Status != StatusFailed || report.ExitCode != ExitUsage {
		t.Fatalf("report = %+v", report)
	}
	assertJournalStage(t, fixture.deployment.JournalPath, StageAborted)

	// A preflight failure did not stop anything, so a later deploy must not be
	// told to recover a non-existent destructive operation.
	second, err := New(options)
	if err != nil {
		t.Fatal(err)
	}
	again := second.Run(context.Background())
	if again.Status != StatusFailed {
		t.Fatalf("second run = %+v", again)
	}
	if strings.Contains(strings.Join(again.Errors, " "), "incomplete") {
		t.Fatalf("second run refused on a stale incomplete operation: %v", again.Errors)
	}
}

func TestRecoverAfterSnapshotBeforeStopDoesNotTouchServices(t *testing.T) {
	fixture := newFixture(t)
	snapshot, err := TakeDatabaseSnapshot(
		context.Background(), fixture.database, fixture.deployment.SnapshotDir, "op-test", time.Now(),
	)
	if err != nil {
		t.Fatal(err)
	}
	if err := fixture.journal.Append(JournalEntry{
		Operation: "op-test", Stage: StageSnapshot, Action: "complete",
		Data: map[string]string{"snapshot": snapshot},
	}); err != nil {
		t.Fatal(err)
	}
	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Recover(context.Background())
	if report.Status != StatusNothingToRecover || report.ExitCode != ExitDeployed {
		t.Fatalf("report = %+v", report)
	}
	if calls := fixture.supervisor.snapshotCalls(); len(calls) != 0 {
		t.Fatalf("recovery touched services before a destructive step: %v", calls)
	}
}

func TestRecoverAfterStopWithoutMigrationKeepsLiveDatabase(t *testing.T) {
	fixture := newFixture(t)
	snapshot, err := TakeDatabaseSnapshot(
		context.Background(), fixture.database, fixture.deployment.SnapshotDir, "op-test", time.Now(),
	)
	if err != nil {
		t.Fatal(err)
	}
	// A write after the snapshot but before the stop must survive recovery
	// because no migration ran.
	if err := execSQL(fixture.database, `INSERT INTO marker (value) VALUES ('after-snapshot')`); err != nil {
		t.Fatal(err)
	}
	for _, entry := range []JournalEntry{
		{Operation: "op-test", Stage: StagePreflight, Action: "begin",
			Data: map[string]string{"old_build": "old-build", "old_protocol": "1", "old_content": "1.8.0"}},
		{Operation: "op-test", Stage: StageSnapshot, Action: "complete",
			Data: map[string]string{"snapshot": snapshot}},
		{Operation: "op-test", Stage: StageStop, Action: "begin"},
	} {
		if err := fixture.journal.Append(entry); err != nil {
			t.Fatal(err)
		}
	}
	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Recover(context.Background())
	if report.Status != StatusRolledBack || report.ExitCode != ExitDeployed {
		t.Fatalf("report = %+v", report)
	}
	if count := countRows(t, fixture.database, "after-snapshot"); count != 1 {
		t.Fatalf("recovery discarded a live write: %d", count)
	}
	wantOrder := []string{"stop:server", "stop:auth", "start:auth", "start:server"}
	if calls := fixture.supervisor.snapshotCalls(); !equalStrings(calls, wantOrder) {
		t.Fatalf("supervisor calls = %v", calls)
	}
}

func TestRecoverWithoutSnapshotReportsNothingToRestore(t *testing.T) {
	fixture := newFixture(t)
	if err := fixture.journal.Append(JournalEntry{
		Operation: "op-test", Stage: StagePreflight, Action: "begin",
	}); err != nil {
		t.Fatal(err)
	}
	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Recover(context.Background())
	if report.Status != StatusNothingToRecover || report.ExitCode != ExitDeployed {
		t.Fatalf("report = %+v", report)
	}
	assertJournalStage(t, fixture.deployment.JournalPath, StageAborted)
	if calls := fixture.supervisor.snapshotCalls(); len(calls) != 0 {
		t.Fatalf("recovery stopped services with nothing to restore: %v", calls)
	}
}

func TestLoadReleaseVerifiesManifestHash(t *testing.T) {
	dir := t.TempDir()
	server := filepath.Join(dir, "RpgGodotServer-linux-x86_64")
	writeFile(t, server, "server")
	manifest := fmt.Sprintf(`{
  "schema": 1,
  "tag": "v0.2.0",
  "version": "0.2.0",
  "game": {"build": "0.2.0", "protocol": 1, "content_version": "1.9.0", "content_schema": 1},
  "artifacts": [{"name":"RpgGodotServer-linux-x86_64","kind":"server","platform":"linux","arch":"amd64","size":6,"sha256":"%s"}]
}`, sha256Hex("server"))
	writeFile(t, filepath.Join(dir, "release-manifest.json"), manifest)

	release, err := LoadRelease(dir, "", "", "")
	if err != nil {
		t.Fatalf("LoadRelease: %v", err)
	}
	if release.Expected.Build != "0.2.0" || release.Expected.Protocol != 1 ||
		release.Expected.ContentVersion != "1.9.0" {
		t.Fatalf("expected = %+v", release.Expected)
	}

	writeFile(t, server, "tampered")
	if _, err := LoadRelease(dir, "", "", ""); err == nil {
		t.Fatal("tampered artifact was accepted")
	}
}

func createTestDatabase(t *testing.T, path string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	db, err := sql.Open(deploySQLiteDriver, "file:"+path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	statements := []string{
		`PRAGMA journal_mode=WAL`,
		`CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, name TEXT NOT NULL, checksum TEXT NOT NULL, applied_at TEXT NOT NULL) STRICT`,
		`INSERT INTO schema_migrations (version, name, checksum, applied_at) VALUES (8, '008_permadeath_archive.sql', 'sum', '2026-12-01T00:00:00Z')`,
		`CREATE TABLE marker (value TEXT NOT NULL)`,
		`INSERT INTO marker (value) VALUES ('before-deploy')`,
		`CREATE TABLE accounts (id INTEGER PRIMARY KEY AUTOINCREMENT)`,
		`CREATE TABLE living_characters (id INTEGER PRIMARY KEY AUTOINCREMENT)`,
		`CREATE TABLE dead_characters (id INTEGER PRIMARY KEY AUTOINCREMENT)`,
		`CREATE TABLE world_state (key TEXT PRIMARY KEY, value TEXT NOT NULL)`,
		`CREATE TABLE content_versions (id INTEGER PRIMARY KEY AUTOINCREMENT, content_version TEXT NOT NULL, status TEXT NOT NULL)`,
		`INSERT INTO accounts DEFAULT VALUES`,
		`INSERT INTO living_characters DEFAULT VALUES`,
		`INSERT INTO dead_characters DEFAULT VALUES`,
		`INSERT INTO world_state (key, value) VALUES ('town.respawn_at', '0')`,
		`INSERT INTO content_versions (content_version, status) VALUES ('1.8.0', 'active')`,
	}
	for _, statement := range statements {
		if _, err := db.Exec(statement); err != nil {
			t.Fatalf("%s: %v", statement, err)
		}
	}
}

func execSQL(path, statement string) error {
	db, err := sql.Open(deploySQLiteDriver, "file:"+path)
	if err != nil {
		return err
	}
	defer db.Close()
	_, err = db.Exec(statement)
	return err
}

func countRows(t *testing.T, path, value string) int {
	t.Helper()
	db, err := sql.Open(deploySQLiteDriver, "file:"+path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var count int
	if err := db.QueryRow(`SELECT COUNT(*) FROM marker WHERE value = ?`, value).Scan(&count); err != nil {
		t.Fatal(err)
	}
	return count
}

func snapshotFiles(t *testing.T, dir string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		t.Fatal(err)
	}
	var paths []string
	for _, entry := range entries {
		if !entry.IsDir() {
			paths = append(paths, filepath.Join(dir, entry.Name()))
		}
	}
	return paths
}

func assertJournalStage(t *testing.T, path, want string) {
	t.Helper()
	entries, err := ReadJournal(path)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) == 0 {
		t.Fatal("journal is empty")
	}
	if got := entries[len(entries)-1].Stage; got != want {
		t.Fatalf("last journal stage = %q, want %q", got, want)
	}
}

func readFile(t *testing.T, path string) string {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}

func writeFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o755); err != nil {
		t.Fatal(err)
	}
}

func sha256Hex(content string) string {
	sum := sha256.Sum256([]byte(content))
	return hex.EncodeToString(sum[:])
}

func equalStrings(first, second []string) bool {
	if len(first) != len(second) {
		return false
	}
	for index := range first {
		if first[index] != second[index] {
			return false
		}
	}
	return true
}

func TestFailedDeployRaisesEmailAlert(t *testing.T) {
	fixture := newFixture(t)
	options := fixture.options(true)
	options.Backup = &fakeOffsiteBackup{err: errors.New("upload unavailable")}

	instance, err := New(options)
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())
	if report.Status != StatusFailed {
		t.Fatalf("report = %+v", report)
	}

	raised, recoveries := fixture.alerter.snapshot()
	if len(raised) != 1 {
		t.Fatalf("raised = %+v", raised)
	}
	if raised[0].Event != "deploy_failed" || raised[0].Fingerprint != "rpg-godot-deploy/deploy_failed" {
		t.Fatalf("event = %+v", raised[0])
	}
	if len(recoveries) != 0 {
		t.Fatalf("recoveries = %v", recoveries)
	}
}

func TestDeploySuccessSendsRecovery(t *testing.T) {
	fixture := newFixture(t)

	instance, err := New(fixture.options(true))
	if err != nil {
		t.Fatal(err)
	}
	report := instance.Run(context.Background())
	if report.Status != StatusDeployed {
		t.Fatalf("report = %+v", report)
	}

	raised, recoveries := fixture.alerter.snapshot()
	if len(raised) != 0 {
		t.Fatalf("unexpected alerts = %+v", raised)
	}
	if len(recoveries) != 1 || recoveries[0] != "rpg-godot-deploy/deploy_failed" {
		t.Fatalf("recoveries = %v", recoveries)
	}
}
