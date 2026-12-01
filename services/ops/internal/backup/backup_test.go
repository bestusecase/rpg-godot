package backup

import (
	"bytes"
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	shared "github.com/bestusecase/rpg-godot/services/observability/alert"
	"github.com/bestusecase/rpg-godot/services/observability/email"
	"github.com/bestusecase/rpg-godot/services/ops/internal/alert"
)

func generateTestKey(t *testing.T) string {
	t.Helper()
	material := make([]byte, 32)
	if _, err := rand.Read(material); err != nil {
		t.Fatal(err)
	}
	return hex.EncodeToString(material)
}

type recordingAlerter struct {
	events []alert.Event
	err    error
}

func (r *recordingAlerter) Notify(_ context.Context, event alert.Event) error {
	r.events = append(r.events, event)
	return r.err
}

func fixedNow() time.Time {
	return time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
}

func seedDatabase(t *testing.T, path string) *sql.DB {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	db, err := sql.Open(backupSQLiteDriver, "file:"+path)
	if err != nil {
		t.Fatal(err)
	}
	db.SetMaxOpenConns(1)
	statements := []string{
		`PRAGMA journal_mode=WAL`,
		`PRAGMA wal_autocheckpoint=0`,
		`CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, name TEXT NOT NULL, checksum TEXT NOT NULL, applied_at TEXT NOT NULL) STRICT`,
		`INSERT INTO schema_migrations (version, name, checksum, applied_at) VALUES (8, '008_permadeath_archive.sql', 'sum', '2026-12-01T00:00:00Z')`,
		`CREATE TABLE accounts (id INTEGER PRIMARY KEY AUTOINCREMENT, email TEXT NOT NULL)`,
		`CREATE TABLE living_characters (id INTEGER PRIMARY KEY AUTOINCREMENT, account_id INTEGER NOT NULL, name TEXT NOT NULL)`,
		`CREATE TABLE dead_characters (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)`,
		`CREATE TABLE world_state (key TEXT PRIMARY KEY, value TEXT NOT NULL)`,
		`CREATE TABLE content_versions (id INTEGER PRIMARY KEY AUTOINCREMENT, content_version TEXT NOT NULL, status TEXT NOT NULL)`,
		`CREATE TABLE marker (value TEXT NOT NULL)`,
		`INSERT INTO accounts (email) VALUES ('one@example.test'), ('two@example.test')`,
		`INSERT INTO living_characters (account_id, name) VALUES (1, 'Alice')`,
		`INSERT INTO dead_characters (name) VALUES ('Bob'), ('Carol')`,
		`INSERT INTO world_state (key, value) VALUES ('town.respawn_at', '0')`,
		`INSERT INTO content_versions (content_version, status) VALUES ('1.9.0', 'active')`,
		`INSERT INTO marker (value) VALUES ('only-in-wal')`,
	}
	for _, statement := range statements {
		if _, err := db.Exec(statement); err != nil {
			t.Fatalf("%s: %v", statement, err)
		}
	}
	return db
}

func newTestManager(t *testing.T, databasePath, dir, key string, alerter Alerter) *Manager {
	t.Helper()
	manager, err := New(Options{
		DatabasePath:  databasePath,
		WorkDir:       filepath.Join(dir, "work"),
		Destination:   "local",
		LocalDir:      filepath.Join(dir, "offsite"),
		Key:           []byte(key),
		RetentionDays: 30,
		Alerter:       alerter,
		Now:           fixedNow,
	})
	if err != nil {
		t.Fatal(err)
	}
	return manager
}

func TestBackupIncludesUncheckpointedWAL(t *testing.T) {
	key := generateTestKey(t)
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")
	seed := seedDatabase(t, database)
	defer seed.Close()

	manager := newTestManager(t, database, dir, key, &recordingAlerter{})
	report := manager.Create(t.Context())
	if report.Status != StatusOK || report.ExitCode != 0 {
		t.Fatalf("report = %+v", report)
	}
	if report.Backup == "" {
		t.Fatal("no backup object recorded")
	}

	encrypted := filepath.Join(dir, "offsite", report.Backup)
	manifest, restored, err := decryptPayload(manager.key, encrypted, t.TempDir())
	if err != nil {
		t.Fatalf("decrypt: %v", err)
	}
	if manifest.Counts.Accounts != 2 {
		t.Fatalf("accounts in manifest = %d, want 2 (WAL row lost)", manifest.Counts.Accounts)
	}
	db, err := sql.Open(backupSQLiteDriver, "file:"+restored+"?_pragma=query_only(1)")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var marker string
	if err := db.QueryRow(`SELECT value FROM marker LIMIT 1`).Scan(&marker); err != nil {
		t.Fatalf("marker missing from snapshot: %v", err)
	}
	if marker != "only-in-wal" {
		t.Fatalf("marker = %q", marker)
	}
}

func TestEncryptionRoundTripAndRestoreDrill(t *testing.T) {
	key := generateTestKey(t)
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")
	seed := seedDatabase(t, database)
	seed.Close()

	alerter := &recordingAlerter{}
	manager := newTestManager(t, database, dir, key, alerter)
	created := manager.Create(t.Context())
	if created.Status != StatusOK {
		t.Fatalf("create = %+v", created)
	}

	report := manager.RestoreDrill(t.Context(), "")
	if report.Status != StatusOK || report.ExitCode != 0 {
		t.Fatalf("drill = %+v", report)
	}
	if report.Restored == nil || !report.Restored.ScratchRestore {
		t.Fatalf("drill did not report a scratch restore: %+v", report.Restored)
	}
	want := Counts{
		Accounts: 2, Characters: 1, DeadCharacters: 2,
		WorldState: 1, ContentVersions: 1,
	}
	if report.Restored.Counts != want {
		t.Fatalf("counts = %+v, want %+v", report.Restored.Counts, want)
	}
	if report.Restored.ContentVersion != "1.9.0" {
		t.Fatalf("content version = %q", report.Restored.ContentVersion)
	}
	if report.Restored.DatabaseSchemaVersion != 8 {
		t.Fatalf("schema version = %d", report.Restored.DatabaseSchemaVersion)
	}
	if len(alerter.events) != 0 {
		t.Fatalf("unexpected alerts: %+v", alerter.events)
	}
}

func TestLiveRestoreReplacesTargetAndKeepsSafetyCopy(t *testing.T) {
	key := generateTestKey(t)
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")
	seed := seedDatabase(t, database)
	if err := seed.Close(); err != nil {
		t.Fatal(err)
	}

	manager := newTestManager(t, database, dir, key, &recordingAlerter{})
	created := manager.Create(t.Context())
	if created.Status != StatusOK {
		t.Fatalf("create = %+v", created)
	}

	// Mutate the live database after the backup so the restore is observable.
	db, err := sql.Open(backupSQLiteDriver, "file:"+database)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`INSERT INTO marker (value) VALUES ('after-backup')`); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`PRAGMA wal_checkpoint(TRUNCATE)`); err != nil {
		t.Fatal(err)
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}

	report := manager.RestoreTo(t.Context(), "", database)
	if report.Status != StatusOK || report.ExitCode != 0 {
		t.Fatalf("restore = %+v", report)
	}
	if report.Restored == nil || !report.Restored.Live || report.Restored.ScratchRestore {
		t.Fatalf("restore evidence = %+v", report.Restored)
	}
	if report.TargetDatabase != database {
		t.Fatalf("target = %q, want %q", report.TargetDatabase, database)
	}
	if report.SafetyBackup == "" {
		t.Fatal("restore did not keep a safety copy")
	}
	if _, err := os.Stat(report.SafetyBackup); err != nil {
		t.Fatalf("safety copy missing: %v", err)
	}

	restored, err := sql.Open(backupSQLiteDriver, "file:"+database+"?_pragma=query_only(1)")
	if err != nil {
		t.Fatal(err)
	}
	defer restored.Close()
	var afterBackup int
	if err := restored.QueryRow(`SELECT COUNT(*) FROM marker WHERE value = 'after-backup'`).Scan(&afterBackup); err != nil {
		t.Fatal(err)
	}
	if afterBackup != 0 {
		t.Fatal("restored database still contains post-backup rows")
	}
	var accounts int
	if err := restored.QueryRow(`SELECT COUNT(*) FROM accounts`).Scan(&accounts); err != nil {
		t.Fatal(err)
	}
	if accounts != 2 {
		t.Fatalf("restored accounts = %d, want 2", accounts)
	}

	safety, err := sql.Open(backupSQLiteDriver, "file:"+report.SafetyBackup+"?_pragma=query_only(1)")
	if err != nil {
		t.Fatal(err)
	}
	defer safety.Close()
	if err := safety.QueryRow(`SELECT COUNT(*) FROM marker WHERE value = 'after-backup'`).Scan(&afterBackup); err != nil {
		t.Fatal(err)
	}
	if afterBackup != 1 {
		t.Fatal("safety copy does not contain the pre-restore database")
	}
}

func TestWrongKeyFailsClearlyAndAlerts(t *testing.T) {
	key := generateTestKey(t)
	otherKey := generateTestKey(t)
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")
	seed := seedDatabase(t, database)
	seed.Close()

	created := newTestManager(t, database, dir, key, &recordingAlerter{}).Create(t.Context())
	if created.Status != StatusOK {
		t.Fatalf("create = %+v", created)
	}

	alerter := &recordingAlerter{}
	wrong := newTestManager(t, database, dir, otherKey, alerter)
	report := wrong.RestoreDrill(t.Context(), created.Backup)
	if report.Status != StatusFailed || report.ExitCode == 0 {
		t.Fatalf("wrong-key drill = %+v", report)
	}
	joined := strings.Join(report.Errors, " ")
	if !strings.Contains(joined, "wrong key or corrupt") {
		t.Fatalf("error is not clear: %v", report.Errors)
	}
	if len(alerter.events) != 1 || alerter.events[0].Event != "restore_drill_failed" {
		t.Fatalf("alert = %+v", alerter.events)
	}
	if strings.Contains(joined, key) || strings.Contains(joined, otherKey) {
		t.Fatalf("error leaked a key: %v", report.Errors)
	}
}

func TestCorruptBackupFailsClearlyAndAlerts(t *testing.T) {
	key := generateTestKey(t)
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")
	seed := seedDatabase(t, database)
	seed.Close()

	alerter := &recordingAlerter{}
	manager := newTestManager(t, database, dir, key, alerter)
	created := manager.Create(t.Context())
	if created.Status != StatusOK {
		t.Fatalf("create = %+v", created)
	}

	path := filepath.Join(dir, "offsite", created.Backup)
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	raw[len(raw)-1] ^= 0xff
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		t.Fatal(err)
	}

	report := manager.RestoreDrill(t.Context(), created.Backup)
	if report.Status != StatusFailed || report.ExitCode == 0 {
		t.Fatalf("corrupt drill = %+v", report)
	}
	if !strings.Contains(strings.Join(report.Errors, " "), "wrong key or corrupt") {
		t.Fatalf("error is not clear: %v", report.Errors)
	}
	if len(alerter.events) != 1 || alerter.events[0].Event != "restore_drill_failed" {
		t.Fatalf("alert = %+v", alerter.events)
	}
}

func TestRestoreDrillReportsManifestMismatch(t *testing.T) {
	key := generateTestKey(t)
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")
	seed := seedDatabase(t, database)
	seed.Close()

	manager := newTestManager(t, database, dir, key, &recordingAlerter{})
	created := manager.Create(t.Context())
	if created.Status != StatusOK {
		t.Fatalf("create = %+v", created)
	}

	// Re-encrypt the same database with a manifest that claims a different
	// character count. The container authenticates, so this isolates the
	// restore-drill comparison.
	path := filepath.Join(dir, "offsite", created.Backup)
	manifest, restored, err := decryptPayload(manager.key, path, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	manifest.Counts.Characters = 99
	plaintext, err := os.Open(restored)
	if err != nil {
		t.Fatal(err)
	}
	defer plaintext.Close()
	tampered := filepath.Join(dir, "offsite", "auth-20261201T120000Z-tampered.rpgbak")
	if _, err := encryptPayload(manager.key, plaintext, tampered, manifest); err != nil {
		t.Fatal(err)
	}

	report := manager.RestoreDrill(t.Context(), "auth-20261201T120000Z-tampered.rpgbak")
	if report.Status != StatusFailed {
		t.Fatalf("mismatch drill = %+v", report)
	}
	if !strings.Contains(strings.Join(report.Errors, " "), "characters: manifest 99, restored 1") {
		t.Fatalf("mismatch not reported clearly: %v", report.Errors)
	}
}

func TestRetentionKeepsWindowAndNewest(t *testing.T) {
	key := generateTestKey(t)
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")
	seed := seedDatabase(t, database)
	seed.Close()
	offsite := filepath.Join(dir, "offsite")
	if err := os.MkdirAll(offsite, 0o750); err != nil {
		t.Fatal(err)
	}
	old := "auth-20200101T000000Z-daily.rpgbak"
	recent := "auth-20261130T120000Z-daily.rpgbak"
	for _, name := range []string{old, recent} {
		if err := os.WriteFile(filepath.Join(offsite, name), []byte("placeholder"), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	manager := newTestManager(t, database, dir, key, &recordingAlerter{})
	report := manager.Create(t.Context())
	if report.Status != StatusOK {
		t.Fatalf("create = %+v", report)
	}
	if report.RetentionKept != 2 {
		t.Fatalf("kept = %d, want 2 (recent + new)", report.RetentionKept)
	}
	if len(report.RetentionDeleted) != 1 || report.RetentionDeleted[0] != old {
		t.Fatalf("deleted = %v, want [%s]", report.RetentionDeleted, old)
	}
	if _, err := os.Stat(filepath.Join(offsite, old)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("old backup still exists: %v", err)
	}
	for _, name := range []string{recent, report.Backup} {
		if _, err := os.Stat(filepath.Join(offsite, name)); err != nil {
			t.Fatalf("kept backup %s missing: %v", name, err)
		}
	}
}

func TestRetentionNeverDeletesNewestEvenWhenOld(t *testing.T) {
	key := generateTestKey(t)
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")
	seed := seedDatabase(t, database)
	seed.Close()
	offsite := filepath.Join(dir, "offsite")
	if err := os.MkdirAll(offsite, 0o750); err != nil {
		t.Fatal(err)
	}
	only := "auth-20200101T000000Z-daily.rpgbak"
	if err := os.WriteFile(filepath.Join(offsite, only), []byte("placeholder"), 0o600); err != nil {
		t.Fatal(err)
	}

	manager := newTestManager(t, database, dir, key, &recordingAlerter{})
	report := manager.Create(t.Context())
	if report.Status != StatusOK {
		t.Fatalf("create = %+v", report)
	}
	// The old object is now the second-newest and is outside the window, so
	// it is removed; the newly created object remains the newest.
	if _, err := os.Stat(filepath.Join(offsite, only)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("old backup still exists: %v", err)
	}
	if _, err := os.Stat(filepath.Join(offsite, report.Backup)); err != nil {
		t.Fatalf("new backup missing: %v", err)
	}
}

func TestRotateKeepsNewestEvenWhenAllOutsideWindow(t *testing.T) {
	key := generateTestKey(t)
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")
	seed := seedDatabase(t, database)
	seed.Close()
	offsite := filepath.Join(dir, "offsite")
	if err := os.MkdirAll(offsite, 0o750); err != nil {
		t.Fatal(err)
	}
	oldest := "auth-20200101T000000Z-daily.rpgbak"
	newest := "auth-20210101T000000Z-daily.rpgbak"
	for _, name := range []string{oldest, newest} {
		if err := os.WriteFile(filepath.Join(offsite, name), []byte("placeholder"), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	manager := newTestManager(t, database, dir, key, &recordingAlerter{})
	kept, deleted, err := manager.rotate(t.Context(), fixedNow())
	if err != nil {
		t.Fatal(err)
	}
	if kept != 1 || len(deleted) != 1 || deleted[0] != oldest {
		t.Fatalf("kept=%d deleted=%v, want newest kept and oldest deleted", kept, deleted)
	}
	if _, err := os.Stat(filepath.Join(offsite, newest)); err != nil {
		t.Fatalf("newest backup was deleted: %v", err)
	}
}

func TestBackupFailureAlerts(t *testing.T) {
	key := generateTestKey(t)
	dir := t.TempDir()
	alerter := &recordingAlerter{}
	manager := newTestManager(t, filepath.Join(dir, "missing.db"), dir, key, alerter)
	report := manager.Create(t.Context())
	if report.Status != StatusFailed || report.ExitCode == 0 {
		t.Fatalf("report = %+v", report)
	}
	if len(alerter.events) != 1 || alerter.events[0].Event != "backup_failed" {
		t.Fatalf("alert = %+v", alerter.events)
	}
	if strings.Contains(strings.Join(report.Errors, " "), key) {
		t.Fatal("error leaked the key")
	}
}

func TestConcurrentBackupIsRefusedUnderLock(t *testing.T) {
	key := generateTestKey(t)
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")
	seed := seedDatabase(t, database)
	seed.Close()

	manager := newTestManager(t, database, dir, key, &recordingAlerter{})
	lock, err := acquireLock(manager.opts.WorkDir, time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	defer lock.release()

	alerter := &recordingAlerter{}
	blocked := newTestManager(t, database, dir, key, alerter)
	report := blocked.Create(t.Context())
	if report.Status != StatusFailed {
		t.Fatalf("report = %+v", report)
	}
	if !strings.Contains(strings.Join(report.Errors, " "), "another backup") {
		t.Fatalf("lock error not clear: %v", report.Errors)
	}
	if len(alerter.events) != 1 {
		t.Fatalf("alert = %+v", alerter.events)
	}
}

func TestReportJSONNeverContainsKey(t *testing.T) {
	key := generateTestKey(t)
	dir := t.TempDir()
	database := filepath.Join(dir, "auth.db")
	seed := seedDatabase(t, database)
	seed.Close()

	report := newTestManager(t, database, dir, key, &recordingAlerter{}).Create(t.Context())
	raw, err := json.Marshal(report)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), key) {
		t.Fatalf("report leaked the key: %s", raw)
	}
}

func TestFailedBackupSendsEmailAlert(t *testing.T) {
	fake := email.NewFake()
	emailManager, err := shared.New(shared.Options{
		Service:      "rpg-godot-backup",
		Recipient:    "ops@example.test",
		Provider:     fake,
		DedupeWindow: 10 * time.Minute,
		Now:          fixedNow,
	})
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	var log bytes.Buffer
	manager, err := New(Options{
		DatabasePath:  filepath.Join(dir, "missing", "auth.db"),
		WorkDir:       filepath.Join(dir, "work"),
		Destination:   "local",
		LocalDir:      filepath.Join(dir, "offsite"),
		Key:           []byte(generateTestKey(t)),
		RetentionDays: 30,
		EmailAlerter:  emailManager,
		LogWriter:     &log,
		Now:           fixedNow,
	})
	if err != nil {
		t.Fatal(err)
	}
	report := manager.Create(t.Context())
	if report.Status != StatusFailed {
		t.Fatalf("status = %q", report.Status)
	}
	if got := len(fake.Messages()); got != 1 {
		t.Fatalf("email count = %d", got)
	}
	if !strings.Contains(fake.Messages()[0].Subject, "backup_failed") {
		t.Fatalf("subject = %q", fake.Messages()[0].Subject)
	}
	if !strings.Contains(log.String(), `"event":"backup_failed"`) {
		t.Fatalf("journald event missing: %q", log.String())
	}
}
