package ratelimit_test

import (
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
	"github.com/bestusecase/rpg-godot/services/auth/internal/ratelimit"
)

func TestLimiterAllowsUpToTheLimitPerKey(t *testing.T) {
	now := time.Date(2026, time.March, 1, 10, 0, 0, 0, time.UTC)
	fake := clock.NewFake(now)
	limiter := ratelimit.New(fake, 3, 15*time.Minute)

	for i := 0; i < 3; i++ {
		if ok, _ := limiter.Allow("ip:127.0.0.1"); !ok {
			t.Fatalf("request %d was rejected before the limit", i+1)
		}
	}
	ok, retryAfter := limiter.Allow("ip:127.0.0.1")
	if ok {
		t.Fatal("request above the limit was allowed")
	}
	if retryAfter != 15*time.Minute {
		t.Fatalf("retry after = %v, want 15m", retryAfter)
	}

	if ok, _ := limiter.Allow("ip:127.0.0.2"); !ok {
		t.Fatal("a different key was rejected")
	}
}

func TestLimiterResetsWhenTheWindowElapses(t *testing.T) {
	now := time.Date(2026, time.March, 1, 10, 0, 0, 0, time.UTC)
	fake := clock.NewFake(now)
	limiter := ratelimit.New(fake, 1, time.Hour)

	if ok, _ := limiter.Allow("email:player@example.com"); !ok {
		t.Fatal("first request was rejected")
	}
	if ok, _ := limiter.Allow("email:player@example.com"); ok {
		t.Fatal("second request in the same window was allowed")
	}

	fake.Advance(time.Hour)
	if ok, _ := limiter.Allow("email:player@example.com"); !ok {
		t.Fatal("request after the window was rejected")
	}
}

func TestLimiterReportsRemainingWindowTime(t *testing.T) {
	now := time.Date(2026, time.March, 1, 10, 0, 0, 0, time.UTC)
	fake := clock.NewFake(now)
	limiter := ratelimit.New(fake, 1, time.Hour)

	if ok, _ := limiter.Allow("key"); !ok {
		t.Fatal("first request was rejected")
	}
	fake.Advance(20 * time.Minute)

	ok, retryAfter := limiter.Allow("key")
	if ok {
		t.Fatal("request above the limit was allowed")
	}
	if retryAfter != 40*time.Minute {
		t.Fatalf("retry after = %v, want 40m", retryAfter)
	}
}

func TestLimiterForgetsIdleKeys(t *testing.T) {
	now := time.Date(2026, time.March, 1, 10, 0, 0, 0, time.UTC)
	fake := clock.NewFake(now)
	limiter := ratelimit.New(fake, 1, time.Minute)

	for i := 0; i < 2000; i++ {
		limiter.Allow(string(rune(i)))
	}
	fake.Advance(2 * time.Minute)
	for i := 0; i < 10; i++ {
		limiter.Allow(string(rune(i)))
	}

	if got := limiter.Size(); got > 100 {
		t.Fatalf("retained keys = %d, want expired keys pruned", got)
	}
}
