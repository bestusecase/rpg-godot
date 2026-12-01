// Package lock provides a small cross-process file lock used to serialise
// deploy state transitions. It deliberately has no in-memory mutex: two
// worker processes sharing a data directory must exclude each other.
package lock

import (
	"context"
	"errors"
	"fmt"
	"os"
	"time"
)

// ErrBusy reports that another handle already owns the lock.
var ErrBusy = errors.New("lock is already held")

const retryInterval = 50 * time.Millisecond

// FileLock is an exclusive advisory lock backed by an operating-system file
// lock. The lock is released when Release is called or the process exits.
type FileLock struct {
	path string
	file *os.File
	held bool
}

// New returns a lock for path. The file is created on first acquisition.
func New(path string) *FileLock {
	return &FileLock{path: path}
}

// TryAcquire attempts to take the lock once. It returns (false, nil) when
// another handle owns it.
func (l *FileLock) TryAcquire() (bool, error) {
	if l.held {
		return false, fmt.Errorf("lock %q is already held by this handle", l.path)
	}

	file, err := os.OpenFile(l.path, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return false, fmt.Errorf("open lock file %q: %w", l.path, err)
	}
	if err := lockFile(file); err != nil {
		_ = file.Close()
		if errors.Is(err, ErrBusy) {
			return false, nil
		}
		return false, fmt.Errorf("lock %q: %w", l.path, err)
	}

	l.file = file
	l.held = true
	return true, nil
}

// Acquire waits until the lock is available or ctx is cancelled.
func (l *FileLock) Acquire(ctx context.Context) error {
	for {
		acquired, err := l.TryAcquire()
		if err != nil {
			return err
		}
		if acquired {
			return nil
		}

		timer := time.NewTimer(retryInterval)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}
	}
}

// Release drops the lock. It is safe to call on an unheld lock.
func (l *FileLock) Release() error {
	if !l.held {
		return nil
	}

	file := l.file
	l.file = nil
	l.held = false

	unlockErr := unlockFile(file)
	closeErr := file.Close()
	if unlockErr != nil {
		return unlockErr
	}
	return closeErr
}
