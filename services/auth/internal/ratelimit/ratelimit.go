// Package ratelimit implements fixed-window request limits backed by the auth
// service clock seam.
//
// All limits are in memory. That is sufficient because the service is a single
// process per database, restarts are infrequent, and distributed limiting is not
// part of the public contract. Tests drive the supplied clock directly instead
// of sleeping on wall time.
package ratelimit

import (
	"sync"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
)

const pruneThreshold = 1024

type entry struct {
	windowStart time.Time
	count       int
}

// Limiter allows at most limit events per key in a fixed window. It is safe for
// concurrent use.
type Limiter struct {
	clock  clock.Clock
	limit  int
	window time.Duration

	mu      sync.Mutex
	entries map[string]entry
}

// New returns a limiter. limit and window must be positive; service code uses
// package constants rather than user input.
func New(c clock.Clock, limit int, window time.Duration) *Limiter {
	if c == nil {
		panic("ratelimit: clock is required")
	}
	if limit < 1 {
		panic("ratelimit: limit must be positive")
	}
	if window <= 0 {
		panic("ratelimit: window must be positive")
	}
	return &Limiter{
		clock:   c,
		limit:   limit,
		window:  window,
		entries: make(map[string]entry),
	}
}

// Allow records one attempt for key. It reports whether the attempt is within
// the limit and, when it is not, how long remains in the current window.
func (l *Limiter) Allow(key string) (bool, time.Duration) {
	now := l.clock.Now()

	l.mu.Lock()
	defer l.mu.Unlock()

	if len(l.entries) > pruneThreshold {
		l.prune(now)
	}

	current, ok := l.entries[key]
	if !ok || !now.Before(current.windowStart.Add(l.window)) {
		l.entries[key] = entry{windowStart: now, count: 1}
		return true, 0
	}

	if current.count >= l.limit {
		retryAfter := current.windowStart.Add(l.window).Sub(now)
		return false, retryAfter
	}

	current.count++
	l.entries[key] = current
	return true, 0
}

// Size reports the number of tracked keys.
func (l *Limiter) Size() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return len(l.entries)
}

func (l *Limiter) prune(now time.Time) {
	for key, current := range l.entries {
		if !now.Before(current.windowStart.Add(l.window)) {
			delete(l.entries, key)
		}
	}
}
