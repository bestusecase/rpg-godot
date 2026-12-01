package lock

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"
)

func TestFileLockExcludesOtherHandles(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "state.lock")
	first := New(path)
	second := New(path)

	acquired, err := first.TryAcquire()
	if err != nil {
		t.Fatalf("first TryAcquire: %v", err)
	}
	if !acquired {
		t.Fatal("first TryAcquire returned false, want true")
	}

	acquired, err = second.TryAcquire()
	if err != nil {
		t.Fatalf("second TryAcquire: %v", err)
	}
	if acquired {
		t.Fatal("second TryAcquire acquired a held lock")
	}

	if err := first.Release(); err != nil {
		t.Fatalf("first Release: %v", err)
	}

	acquired, err = second.TryAcquire()
	if err != nil {
		t.Fatalf("second TryAcquire after release: %v", err)
	}
	if !acquired {
		t.Fatal("second TryAcquire failed after the first handle released")
	}
	if err := second.Release(); err != nil {
		t.Fatalf("second Release: %v", err)
	}
}

func TestAcquireHonoursContext(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "state.lock")
	owner := New(path)
	acquired, err := owner.TryAcquire()
	if err != nil || !acquired {
		t.Fatalf("owner TryAcquire = %v, %v", acquired, err)
	}
	defer func() {
		if err := owner.Release(); err != nil {
			t.Errorf("owner Release: %v", err)
		}
	}()

	waiter := New(path)
	ctx, cancel := context.WithTimeout(context.Background(), 120*time.Millisecond)
	defer cancel()
	err = waiter.Acquire(ctx)
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("Acquire error = %v, want context.DeadlineExceeded", err)
	}
}

func TestReleaseWithoutAcquireIsSafe(t *testing.T) {
	t.Parallel()

	instance := New(filepath.Join(t.TempDir(), "state.lock"))
	if err := instance.Release(); err != nil {
		t.Fatalf("Release on an unheld lock: %v", err)
	}
}
