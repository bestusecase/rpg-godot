// Package backup takes WAL-consistent SQLite snapshots, encrypts them before
// they leave the host, uploads them to a configurable off-site destination,
// rotates objects older than the retention window, and restores a scratch
// copy for a verification drill.
package backup

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/services/ops/internal/alert"
)

const (
	// CurrentSchemaVersion is the backup report shape.
	CurrentSchemaVersion = 1
	// DefaultRetentionDays keeps thirty days of encrypted backups.
	DefaultRetentionDays = 30

	StatusOK     = "ok"
	StatusFailed = "failed"
)

// Alerter is the notification seam. #117 can wrap or replace the default
// structured-log-plus-webhook hook without changing backup behaviour.
type Alerter interface {
	Notify(ctx context.Context, event alert.Event) error
}

// Options configures one backup manager.
type Options struct {
	DatabasePath    string
	WorkDir         string
	Destination     string
	LocalDir        string
	S3              S3Options
	KeyFile         string
	KeyEnv          string
	Key             []byte
	RetentionDays   int
	AlertWebhookURL string
	AlertCommand    []string
	HTTPClient      *http.Client
	LogWriter       io.Writer
	// EmailAlerter adds the shared email/dedupe/recovery sink. Nil keeps the
	// #116 journald/webhook/command behaviour unchanged.
	EmailAlerter   alert.EmailAlerter
	Now            func() time.Time
	LockStaleAfter time.Duration

	// Alerter overrides the default log/webhook/command notifier in tests.
	Alerter Alerter
}

// Manager owns backup creation, rotation, and restore drills.
type Manager struct {
	opts          Options
	now           func() time.Time
	key           Key
	destination   Destination
	alerter       Alerter
	retentionDays int
}

// Report is the stable `ops backup` and `ops backup restore-drill` contract.
type Report struct {
	SchemaVersion    int            `json:"schema_version"`
	Operation        string         `json:"operation"`
	Status           string         `json:"status"`
	ExitCode         int            `json:"exit_code"`
	StartedAt        time.Time      `json:"started_at"`
	FinishedAt       time.Time      `json:"finished_at"`
	Backup           string         `json:"backup,omitempty"`
	Destination      string         `json:"destination,omitempty"`
	KeyID            string         `json:"key_id,omitempty"`
	EncryptedSize    int64          `json:"encrypted_size,omitempty"`
	RetentionDays    int            `json:"retention_days"`
	RetentionKept    int            `json:"retention_kept"`
	RetentionDeleted []string       `json:"retention_deleted"`
	Restored         *RestoreResult `json:"restored,omitempty"`
	// TargetDatabase and SafetyBackup are set only by an operator-confirmed
	// live restore. The safety copy is the pre-restore database kept beside
	// the target so a failed verification can be rolled back by hand.
	TargetDatabase string   `json:"target_database,omitempty"`
	SafetyBackup   string   `json:"safety_backup,omitempty"`
	Errors         []string `json:"errors"`
}

// RestoreResult is the drill or live-restore evidence produced from the
// decrypted database.
type RestoreResult struct {
	ScratchRestore        bool     `json:"scratch_restore"`
	Live                  bool     `json:"live,omitempty"`
	DatabaseSchemaVersion int      `json:"database_schema_version"`
	DatabaseSize          int64    `json:"database_size"`
	DatabaseSHA256        string   `json:"database_sha256"`
	Counts                Counts   `json:"counts"`
	ContentVersion        string   `json:"content_version"`
	Checks                []string `json:"checks"`
}

// New validates options, loads the encryption key, and resolves the
// destination. It never logs or stores the key in a report.
func New(options Options) (*Manager, error) {
	workDir := strings.TrimSpace(options.WorkDir)
	if workDir == "" {
		return nil, errors.New("backup work directory is not configured")
	}
	absolute, err := filepath.Abs(workDir)
	if err != nil {
		return nil, fmt.Errorf("resolve backup work directory: %w", err)
	}
	if err := os.MkdirAll(absolute, 0o750); err != nil {
		return nil, fmt.Errorf("create backup work directory: %w", err)
	}
	options.WorkDir = absolute

	key, err := LoadKey(options.KeyFile, options.KeyEnv, options.Key)
	if err != nil {
		return nil, err
	}

	destinationName := strings.ToLower(strings.TrimSpace(options.Destination))
	if destinationName == "" {
		destinationName = "local"
	}
	var destination Destination
	switch destinationName {
	case "local":
		localDir := strings.TrimSpace(options.LocalDir)
		if localDir == "" {
			localDir = filepath.Join(absolute, "offsite")
		}
		destination, err = NewLocalDestination(localDir)
	case "s3":
		destination, err = NewS3Destination(options.S3)
	default:
		return nil, fmt.Errorf("unknown backup destination %q (want local or s3)", options.Destination)
	}
	if err != nil {
		return nil, err
	}

	retentionDays := options.RetentionDays
	if retentionDays <= 0 {
		retentionDays = DefaultRetentionDays
	}
	now := options.Now
	if now == nil {
		now = time.Now
	}
	var alerter Alerter
	if options.Alerter != nil {
		alerter = options.Alerter
	} else {
		webhookURL := options.AlertWebhookURL
		if strings.TrimSpace(webhookURL) == "" {
			webhookURL = os.Getenv(WebhookEnv)
		}
		alerter = alert.NewWithEmail(
			options.LogWriter,
			webhookURL,
			options.AlertCommand,
			options.HTTPClient,
			options.EmailAlerter,
		)
	}
	return &Manager{
		opts:          options,
		now:           now,
		key:           key,
		destination:   destination,
		alerter:       alerter,
		retentionDays: retentionDays,
	}, nil
}

// KeyID returns the non-secret fingerprint of the configured key.
func (m *Manager) KeyID() string { return m.key.KeyID() }

// DestinationName describes the configured off-site store.
func (m *Manager) DestinationName() string { return m.destination.Name() }

// Create takes one snapshot, encrypts it, uploads it, and applies retention.
func (m *Manager) Create(ctx context.Context) Report {
	return m.create(ctx, "daily")
}

func (m *Manager) create(ctx context.Context, operation string) Report {
	started := m.now().UTC()
	report := Report{
		SchemaVersion:    CurrentSchemaVersion,
		Operation:        "backup",
		StartedAt:        started,
		Destination:      m.destination.Name(),
		KeyID:            m.key.KeyID(),
		RetentionDays:    m.retentionDays,
		RetentionDeleted: []string{},
		Errors:           []string{},
	}
	lock, err := acquireLock(m.opts.WorkDir, m.opts.LockStaleAfter)
	if err != nil {
		return m.fail(ctx, &report, "backup_failed", err)
	}
	defer lock.release()

	snapshot, err := TakeSnapshot(ctx, m.opts.DatabasePath, m.opts.WorkDir, operation, started)
	if err != nil {
		return m.fail(ctx, &report, "backup_failed", err)
	}
	// Plaintext never needs to outlive the encrypted upload. Remove it even
	// when encryption or upload fails.
	defer os.Remove(snapshot)

	if err := m.storeSnapshot(ctx, snapshot, operation, started, &report); err != nil {
		return m.fail(ctx, &report, "backup_failed", err)
	}
	return m.finish(&report)
}

// BackupSnapshot encrypts and uploads an already-consistent snapshot. The
// caller keeps the plaintext snapshot for its own rollback state. This is the
// code-deploy preflight entry point.
func (m *Manager) BackupSnapshot(
	ctx context.Context,
	snapshot, operation string,
	now time.Time,
) (Report, error) {
	if now.IsZero() {
		now = m.now().UTC()
	}
	report := Report{
		SchemaVersion:    CurrentSchemaVersion,
		Operation:        "backup",
		StartedAt:        now.UTC(),
		Destination:      m.destination.Name(),
		KeyID:            m.key.KeyID(),
		RetentionDays:    m.retentionDays,
		RetentionDeleted: []string{},
		Errors:           []string{},
	}
	lock, err := acquireLock(m.opts.WorkDir, m.opts.LockStaleAfter)
	if err != nil {
		failed := m.fail(ctx, &report, "backup_failed", err)
		return failed, errors.New(strings.Join(failed.Errors, "; "))
	}
	defer lock.release()
	if err := m.storeSnapshot(ctx, snapshot, operation, now, &report); err != nil {
		failed := m.fail(ctx, &report, "backup_failed", err)
		return failed, errors.New(strings.Join(failed.Errors, "; "))
	}
	return m.finish(&report), nil
}

func (m *Manager) storeSnapshot(
	ctx context.Context,
	snapshot, operation string,
	now time.Time,
	report *Report,
) error {
	counts, schemaVersion, contentVersion, err := surveyDatabase(ctx, snapshot)
	if err != nil {
		return fmt.Errorf("prepare backup manifest: %w", err)
	}
	hash, size, err := fileSHA256(snapshot)
	if err != nil {
		return fmt.Errorf("hash snapshot: %w", err)
	}
	manifest := Manifest{
		ManifestVersion:       CurrentManifestVersion,
		CreatedAt:             now.UTC(),
		Operation:             operation,
		DatabaseSHA256:        hash,
		DatabaseSize:          size,
		DatabaseSchemaVersion: schemaVersion,
		Counts:                counts,
		ContentVersion:        contentVersion,
		KeyID:                 m.key.KeyID(),
	}

	name := objectNameForSnapshot(snapshot, operation, now)
	encryptedPath := filepath.Join(m.opts.WorkDir, name)
	if err := os.MkdirAll(m.opts.WorkDir, 0o750); err != nil {
		return fmt.Errorf("create backup staging directory: %w", err)
	}
	plaintext, err := os.Open(snapshot)
	if err != nil {
		return fmt.Errorf("open snapshot for encryption: %w", err)
	}
	encryptedSize, err := encryptPayload(m.key, plaintext, encryptedPath, manifest)
	closeErr := plaintext.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return fmt.Errorf("close snapshot after encryption: %w", closeErr)
	}
	if err := m.destination.Put(ctx, encryptedPath, name); err != nil {
		// Keep the encrypted staging file so an operator can retry the upload;
		// the plaintext database is still removed by the caller.
		return err
	}
	_ = os.Remove(encryptedPath)

	report.Backup = name
	report.EncryptedSize = encryptedSize
	kept, deleted, err := m.rotate(ctx, now)
	report.RetentionKept = kept
	report.RetentionDeleted = deleted
	if err != nil {
		return fmt.Errorf("rotate off-site backups: %w", err)
	}
	return nil
}

// rotate deletes only backups with a parseable timestamp older than the
// retention window. The newest backup is always kept even if the clock moves
// backwards, so a retention run cannot empty the destination.
func (m *Manager) rotate(ctx context.Context, now time.Time) (int, []string, error) {
	objects, err := m.destination.List(ctx, "auth-")
	if err != nil {
		return 0, nil, err
	}
	sort.Slice(objects, func(i, j int) bool {
		left, leftOK := backupTimestamp(objects[i].Name)
		right, rightOK := backupTimestamp(objects[j].Name)
		if leftOK && rightOK && !left.Equal(right) {
			return left.After(right)
		}
		return objects[i].Name > objects[j].Name
	})
	if len(objects) == 0 {
		return 0, []string{}, nil
	}
	cutoff := now.UTC().AddDate(0, 0, -m.retentionDays)
	deleted := []string{}
	for index, object := range objects {
		if index == 0 {
			continue
		}
		timestamp, ok := backupTimestamp(object.Name)
		if !ok || !timestamp.Before(cutoff) {
			continue
		}
		if err := m.destination.Remove(ctx, object.Name); err != nil {
			return len(objects) - len(deleted), deleted, err
		}
		deleted = append(deleted, object.Name)
	}
	return len(objects) - len(deleted), deleted, nil
}

// RestoreDrill restores the newest backup (or the named one) into a scratch
// database, verifies integrity, accounts, characters, the dead archive, town
// state, and content version, then removes the scratch copy.
func (m *Manager) RestoreDrill(ctx context.Context, from string) Report {
	started := m.now().UTC()
	report := Report{
		SchemaVersion:    CurrentSchemaVersion,
		Operation:        "restore_drill",
		StartedAt:        started,
		Destination:      m.destination.Name(),
		KeyID:            m.key.KeyID(),
		RetentionDays:    m.retentionDays,
		RetentionDeleted: []string{},
		Errors:           []string{},
	}
	lock, err := acquireLock(m.opts.WorkDir, m.opts.LockStaleAfter)
	if err != nil {
		return m.fail(ctx, &report, "restore_drill_failed", err)
	}
	defer lock.release()

	encryptedPath, name, cleanup, err := m.resolveBackup(ctx, from)
	if err != nil {
		return m.fail(ctx, &report, "restore_drill_failed", err)
	}
	defer cleanup()
	report.Backup = name

	scratchDir, err := os.MkdirTemp(m.opts.WorkDir, "drill-*")
	if err != nil {
		return m.fail(ctx, &report, "restore_drill_failed", fmt.Errorf("create scratch directory: %w", err))
	}
	defer os.RemoveAll(scratchDir)

	manifest, restoredPath, err := decryptPayload(m.key, encryptedPath, scratchDir)
	if err != nil {
		return m.fail(ctx, &report, "restore_drill_failed", err)
	}
	counts, schemaVersion, contentVersion, err := surveyDatabase(ctx, restoredPath)
	if err != nil {
		return m.fail(ctx, &report, "restore_drill_failed", fmt.Errorf("verify scratch database: %w", err))
	}
	hash, size, err := fileSHA256(restoredPath)
	if err != nil {
		return m.fail(ctx, &report, "restore_drill_failed", fmt.Errorf("hash scratch database: %w", err))
	}
	report.Restored = &RestoreResult{
		ScratchRestore:        true,
		DatabaseSchemaVersion: schemaVersion,
		DatabaseSize:          size,
		DatabaseSHA256:        hash,
		Counts:                counts,
		ContentVersion:        contentVersion,
		Checks:                []string{"integrity", "accounts", "characters", "dead_archive", "world_state", "content_versions", "content_version", "schema_version", "sha256", "size"},
	}
	if problems := compareManifest(manifest, counts, schemaVersion, contentVersion, hash, size); len(problems) > 0 {
		return m.fail(ctx, &report, "restore_drill_failed", errors.New(strings.Join(problems, "; ")))
	}
	return m.finish(&report)
}

// RestoreTo decrypts and verifies a backup, keeps a safety copy of the current
// target database, and atomically replaces the target file. It is an
// operator-confirmed live restore: the caller must stop the auth service first
// so no writer has the database or its WAL sidecars open. The returned report
// names the safety copy so a failed post-restore health check can be rolled
// back.
func (m *Manager) RestoreTo(ctx context.Context, from, target string) Report {
	started := m.now().UTC()
	report := Report{
		SchemaVersion:    CurrentSchemaVersion,
		Operation:        "restore_live",
		Status:           StatusFailed,
		StartedAt:        started,
		Destination:      m.destination.Name(),
		KeyID:            m.key.KeyID(),
		RetentionDays:    m.retentionDays,
		RetentionDeleted: []string{},
		Errors:           []string{},
	}
	target = strings.TrimSpace(target)
	if target == "" {
		return m.fail(ctx, &report, "restore_failed", errors.New("restore target database is not configured"))
	}
	absolute, err := filepath.Abs(target)
	if err != nil {
		return m.fail(ctx, &report, "restore_failed", fmt.Errorf("resolve restore target: %w", err))
	}
	if info, err := os.Stat(absolute); err != nil {
		return m.fail(ctx, &report, "restore_failed", fmt.Errorf("open restore target: %w", err))
	} else if !info.Mode().IsRegular() {
		return m.fail(ctx, &report, "restore_failed", fmt.Errorf("restore target %s is not a regular file", absolute))
	}
	report.TargetDatabase = absolute

	lock, err := acquireLock(m.opts.WorkDir, m.opts.LockStaleAfter)
	if err != nil {
		return m.fail(ctx, &report, "restore_failed", err)
	}
	defer lock.release()

	encryptedPath, name, cleanup, err := m.resolveBackup(ctx, from)
	if err != nil {
		return m.fail(ctx, &report, "restore_failed", err)
	}
	defer cleanup()
	report.Backup = name

	scratchDir, err := os.MkdirTemp(m.opts.WorkDir, "restore-*")
	if err != nil {
		return m.fail(ctx, &report, "restore_failed", fmt.Errorf("create restore directory: %w", err))
	}
	defer os.RemoveAll(scratchDir)

	manifest, restoredPath, err := decryptPayload(m.key, encryptedPath, scratchDir)
	if err != nil {
		return m.fail(ctx, &report, "restore_failed", err)
	}
	counts, schemaVersion, contentVersion, err := surveyDatabase(ctx, restoredPath)
	if err != nil {
		return m.fail(ctx, &report, "restore_failed", fmt.Errorf("verify restored database: %w", err))
	}
	hash, size, err := fileSHA256(restoredPath)
	if err != nil {
		return m.fail(ctx, &report, "restore_failed", fmt.Errorf("hash restored database: %w", err))
	}
	if problems := compareManifest(manifest, counts, schemaVersion, contentVersion, hash, size); len(problems) > 0 {
		return m.fail(ctx, &report, "restore_failed", errors.New(strings.Join(problems, "; ")))
	}

	safety := uniquePath(absolute + ".pre-restore-" + started.Format("20060102T150405Z"))
	if err := copyFileAtomic(absolute, safety, 0o600); err != nil {
		return m.fail(ctx, &report, "restore_failed", fmt.Errorf("preserve pre-restore database: %w", err))
	}
	// Remove sidecars only after the safety copy. A stale WAL replayed over the
	// restored database would silently reintroduce pre-restore rows.
	for _, suffix := range []string{"-wal", "-shm"} {
		if err := os.Remove(absolute + suffix); err != nil && !os.IsNotExist(err) {
			return m.fail(ctx, &report, "restore_failed", fmt.Errorf("remove SQLite sidecar %s: %w", suffix, err))
		}
	}
	if err := copyFileAtomic(restoredPath, absolute, 0o600); err != nil {
		return m.fail(ctx, &report, "restore_failed", fmt.Errorf("install restored database: %w", err))
	}

	report.SafetyBackup = safety
	report.Restored = &RestoreResult{
		ScratchRestore:        false,
		Live:                  true,
		DatabaseSchemaVersion: schemaVersion,
		DatabaseSize:          size,
		DatabaseSHA256:        hash,
		Counts:                counts,
		ContentVersion:        contentVersion,
		Checks:                []string{"integrity", "accounts", "characters", "dead_archive", "world_state", "content_versions", "content_version", "schema_version", "sha256", "size", "safety_copy"},
	}
	return m.finish(&report)
}

func uniquePath(base string) string {
	candidate := base
	for index := 1; ; index++ {
		if _, err := os.Stat(candidate); os.IsNotExist(err) {
			return candidate
		}
		candidate = fmt.Sprintf("%s-%d", base, index)
	}
}

func (m *Manager) resolveBackup(ctx context.Context, from string) (string, string, func(), error) {
	from = strings.TrimSpace(from)
	if from != "" {
		if info, err := os.Stat(from); err == nil && !info.IsDir() {
			absolute, err := filepath.Abs(from)
			if err != nil {
				return "", "", nil, err
			}
			return absolute, filepath.Base(absolute), func() {}, nil
		}
		name := filepath.Base(from)
		target := filepath.Join(m.opts.WorkDir, name)
		if err := m.destination.Get(ctx, name, target); err != nil {
			return "", "", nil, err
		}
		return target, name, func() { _ = os.Remove(target) }, nil
	}
	objects, err := m.destination.List(ctx, "auth-")
	if err != nil {
		return "", "", nil, err
	}
	newest := ""
	var newestTime time.Time
	for _, object := range objects {
		timestamp, ok := backupTimestamp(object.Name)
		if !ok {
			continue
		}
		if newest == "" || timestamp.After(newestTime) {
			newest = object.Name
			newestTime = timestamp
		}
	}
	if newest == "" {
		return "", "", nil, errors.New("no encrypted backups are available for a restore drill")
	}
	target := filepath.Join(m.opts.WorkDir, newest)
	if err := m.destination.Get(ctx, newest, target); err != nil {
		return "", "", nil, err
	}
	return target, newest, func() { _ = os.Remove(target) }, nil
}

func compareManifest(
	manifest Manifest,
	counts Counts,
	schemaVersion int,
	contentVersion, hash string,
	size int64,
) []string {
	problems := []string{}
	if manifest.DatabaseSHA256 != "" && manifest.DatabaseSHA256 != hash {
		problems = append(problems, "database sha256 does not match the backup manifest")
	}
	if manifest.DatabaseSize > 0 && manifest.DatabaseSize != size {
		problems = append(problems, fmt.Sprintf(
			"database size: manifest %d, restored %d", manifest.DatabaseSize, size,
		))
	}
	if manifest.DatabaseSchemaVersion != schemaVersion {
		problems = append(problems, fmt.Sprintf(
			"schema version: manifest %d, restored %d", manifest.DatabaseSchemaVersion, schemaVersion,
		))
	}
	checks := []struct {
		name     string
		expected int64
		actual   int64
	}{
		{"accounts", manifest.Counts.Accounts, counts.Accounts},
		{"characters", manifest.Counts.Characters, counts.Characters},
		{"dead archive", manifest.Counts.DeadCharacters, counts.DeadCharacters},
		{"town state (world_state)", manifest.Counts.WorldState, counts.WorldState},
		{"content versions", manifest.Counts.ContentVersions, counts.ContentVersions},
	}
	for _, check := range checks {
		if check.expected != check.actual {
			problems = append(problems, fmt.Sprintf(
				"%s: manifest %d, restored %d", check.name, check.expected, check.actual,
			))
		}
	}
	if manifest.ContentVersion != contentVersion {
		problems = append(problems, fmt.Sprintf(
			"content version: manifest %q, restored %q", manifest.ContentVersion, contentVersion,
		))
	}
	return problems
}

func (m *Manager) fail(ctx context.Context, report *Report, event string, cause error) Report {
	report.Status = StatusFailed
	report.ExitCode = 1
	report.Errors = append(report.Errors, cause.Error())
	report.FinishedAt = m.now().UTC()
	data := map[string]string{
		"operation":   report.Operation,
		"destination": report.Destination,
	}
	if report.Backup != "" {
		data["backup"] = report.Backup
	}
	if err := m.alerter.Notify(ctx, alert.Event{
		Event:    event,
		Severity: "error",
		Message:  cause.Error(),
		At:       report.FinishedAt,
		Data:     data,
	}); err != nil {
		report.Errors = append(report.Errors, "alert: "+err.Error())
	}
	return *report
}

func (m *Manager) finish(report *Report) Report {
	report.Status = StatusOK
	report.ExitCode = 0
	report.FinishedAt = m.now().UTC()
	return *report
}

func objectNameForSnapshot(snapshot, operation string, now time.Time) string {
	base := strings.TrimSuffix(filepath.Base(snapshot), filepath.Ext(snapshot))
	if base == "" || !strings.HasPrefix(base, "auth-") {
		base = backupBaseName(now, operation)
	}
	return base + ".rpgbak"
}

func backupTimestamp(name string) (time.Time, bool) {
	base := strings.TrimSuffix(name, ".rpgbak")
	parts := strings.Split(base, "-")
	if len(parts) < 2 || parts[0] != "auth" {
		return time.Time{}, false
	}
	timestamp, err := time.Parse("20060102T150405Z", parts[1])
	if err != nil {
		return time.Time{}, false
	}
	return timestamp.UTC(), true
}
