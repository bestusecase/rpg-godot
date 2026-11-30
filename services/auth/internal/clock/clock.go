// Package clock provides the time seam used by the auth service.
//
// Production code takes a Clock and calls Now. Tests use Fake to make token,
// session, cooldown, and archive timestamps deterministic.
package clock

import (
	"sync"
	"time"
)

// Clock supplies the current time. Implementations must be safe for concurrent
// use because HTTP handlers may call them from multiple goroutines.
type Clock interface {
	Now() time.Time
}

// Real reads the system clock in UTC. Persisted timestamps are always UTC so
// lexical comparisons in SQLite agree with chronological order.
type Real struct{}

// Now implements Clock.
func (Real) Now() time.Time {
	return time.Now().UTC()
}

// Fake is a settable clock for tests.
type Fake struct {
	mu  sync.Mutex
	now time.Time
}

// NewFake returns a fake clock frozen at now.
func NewFake(now time.Time) *Fake {
	return &Fake{now: now.UTC()}
}

// Now implements Clock.
func (f *Fake) Now() time.Time {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.now
}

// Set moves the fake clock to now.
func (f *Fake) Set(now time.Time) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.now = now.UTC()
}

// Advance moves the fake clock forward by d. A negative d moves it backward so
// tests can exercise clock-skew handling deliberately.
func (f *Fake) Advance(d time.Duration) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.now = f.now.Add(d)
}
