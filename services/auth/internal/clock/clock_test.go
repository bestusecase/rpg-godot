package clock_test

import (
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
)

func TestFakeClockSetAndAdvance(t *testing.T) {
	base := time.Date(2026, time.March, 1, 10, 0, 0, 0, time.UTC)
	fake := clock.NewFake(base)

	if got := fake.Now(); !got.Equal(base) {
		t.Fatalf("Now() = %v, want %v", got, base)
	}

	fake.Advance(90 * time.Minute)
	want := base.Add(90 * time.Minute)
	if got := fake.Now(); !got.Equal(want) {
		t.Fatalf("Now() after Advance = %v, want %v", got, want)
	}

	other := time.Date(2026, time.April, 1, 0, 0, 0, 0, time.UTC)
	fake.Set(other)
	if got := fake.Now(); !got.Equal(other) {
		t.Fatalf("Now() after Set = %v, want %v", got, other)
	}
}

func TestRealClockIsUTC(t *testing.T) {
	now := (clock.Real{}).Now()
	if now.Location() != time.UTC {
		t.Fatalf("Real.Now() location = %v, want UTC", now.Location())
	}
}
