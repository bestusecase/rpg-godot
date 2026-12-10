package backup

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"
)

// backupLock is an exclusive cross-process lock on the backup work directory.
// It serialises the deploy preflight backup, the daily timer, and a restore
// drill so retention cannot delete an object another run is uploading.
//
// O_EXCL creates the lock atomically. The recorded PID and timestamp let a
// later run reclaim a lock left behind by a crash; the reclaim window is
// deliberately longer than a normal backup timeout.
type backupLock struct {
	path string
	file *os.File
}

func acquireLock(workDir string, staleAfter time.Duration) (*backupLock, error) {
	if staleAfter <= 0 {
		staleAfter = 2 * time.Hour
	}
	path := filepath.Join(workDir, ".backup.lock")
	if err := os.MkdirAll(workDir, 0o750); err != nil {
		return nil, fmt.Errorf("create backup lock directory: %w", err)
	}
	for attempt := 0; attempt < 2; attempt++ {
		file, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
		if err == nil {
			_, _ = file.WriteString(fmt.Sprintf(
				"pid=%d\nstarted_at=%s\n", os.Getpid(), time.Now().UTC().Format(time.RFC3339Nano),
			))
			_ = file.Sync()
			return &backupLock{path: path, file: file}, nil
		}
		if !errors.Is(err, os.ErrExist) {
			return nil, fmt.Errorf("create backup lock: %w", err)
		}
		info, statErr := os.Stat(path)
		if statErr != nil {
			return nil, fmt.Errorf("inspect backup lock: %w", statErr)
		}
		raw, _ := os.ReadFile(path)
		if time.Since(info.ModTime()) < staleAfter {
			return nil, fmt.Errorf(
				"another backup or restore drill is running (lock %s, %s)",
				path, firstLine(string(raw)),
			)
		}
		// A crashed process left the lock behind. Reclaim it once.
		if removeErr := os.Remove(path); removeErr != nil && !os.IsNotExist(removeErr) {
			return nil, fmt.Errorf("reclaim stale backup lock: %w", removeErr)
		}
	}
	return nil, errors.New("could not acquire backup lock")
}

func (l *backupLock) release() {
	if l == nil {
		return
	}
	if l.file != nil {
		_ = l.file.Close()
	}
	_ = os.Remove(l.path)
}

func firstLine(value string) string {
	for index, r := range value {
		if r == '\n' {
			return value[:index]
		}
	}
	return value
}
