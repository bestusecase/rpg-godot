package api_test

import (
	"fmt"
	"net/http"
	"testing"
	"time"
)

func (f *fixture) dieGame(t *testing.T, runToken string, characterID int64) (int, map[string]any) {
	t.Helper()
	status, _, body := f.authedPost(t, "/api/v1/game/death", runToken, map[string]any{
		"character_id": characterID,
	})
	return status, decodeBody(t, body)
}

func (f *fixture) archive(t *testing.T) map[string]any {
	t.Helper()
	// The archive is public: no Authorization header is supplied.
	status, _, body := f.post(t, "/api/v1/archive/list", struct{}{}, nil)
	if status != http.StatusOK {
		t.Fatalf("archive status = %d (body %s)", status, body)
	}
	return decodeBody(t, body)
}

func TestGameDeathRemovesTheCharacterAndPublishesOnlyNameAndTime(t *testing.T) {
	f := newFixture(t)
	sessionToken := f.characterSessionToken(t, "permadeath@example.com")
	ayla := f.createCharacter(t, sessionToken, "Ayla", "#aabbcc")
	bran := f.createCharacter(t, sessionToken, "Bran", "#112233")

	status, entered := f.enterGame(t, f.issueGameToken(t, sessionToken), ayla)
	if status != http.StatusOK {
		t.Fatalf("entry = %d %v", status, entered)
	}
	runToken := gameRunToken(t, entered)

	status, body := f.dieGame(t, runToken, ayla)
	if status != http.StatusOK || body["status"] != "dead" {
		t.Fatalf("death = %d %v", status, body)
	}
	if body["name"] != "Ayla" || body["died_at"] != "2026-03-01T10:00:00Z" {
		t.Fatalf("death response = %v", body)
	}

	// The living row and online lease are gone in the same transaction.
	var living, leases int
	if err := f.db.QueryRow(
		`SELECT COUNT(*) FROM living_characters WHERE id = ?`, ayla,
	).Scan(&living); err != nil {
		t.Fatalf("count living character: %v", err)
	}
	if living != 0 {
		t.Fatalf("living character rows = %d, want 0", living)
	}
	if err := f.db.QueryRow(
		`SELECT COUNT(*) FROM active_game_characters`,
	).Scan(&leases); err != nil {
		t.Fatalf("count leases: %v", err)
	}
	if leases != 0 {
		t.Fatalf("active leases = %d, want 0", leases)
	}

	// The roster no longer lists the dead character.
	status, _, rosterBody := f.authedPost(t, "/api/v1/characters/list", sessionToken, struct{}{})
	if status != http.StatusOK {
		t.Fatalf("roster status = %d (body %s)", status, rosterBody)
	}
	roster := decodeBody(t, rosterBody)
	if got := len(roster["characters"].([]any)); got != 1 {
		t.Fatalf("roster size = %d, want 1", got)
	}

	// Public archive: no session, and each entry carries only name and time.
	archive := f.archive(t)
	entries := archive["characters"].([]any)
	if archive["status"] != "ok" || len(entries) != 1 {
		t.Fatalf("archive = %v", archive)
	}
	entry := entries[0].(map[string]any)
	if len(entry) != 2 || entry["name"] != "Ayla" || entry["died_at"] != "2026-03-01T10:00:00Z" {
		t.Fatalf("archive entry exposes extra fields: %v", entry)
	}
	if _, ok := entry["id"]; ok {
		t.Fatalf("archive entry exposes an id: %v", entry)
	}

	// A lost-response retry is idempotent and cannot create a duplicate.
	status, retried := f.dieGame(t, runToken, ayla)
	if status != http.StatusOK || retried["status"] != "dead" {
		t.Fatalf("retried death = %d %v", status, retried)
	}
	var archived int
	if err := f.db.QueryRow(`SELECT COUNT(*) FROM dead_characters`).Scan(&archived); err != nil {
		t.Fatalf("count archive: %v", err)
	}
	if archived != 1 {
		t.Fatalf("archive rows after retry = %d, want 1", archived)
	}

	// A deliberate deletion of the surviving character never archives it.
	status, _, deleteBody := f.authedPost(t, "/api/v1/characters/delete", sessionToken, map[string]any{
		"character_id": bran,
		"name":         "Bran",
	})
	if status != http.StatusOK {
		t.Fatalf("delete = %d (body %s)", status, deleteBody)
	}
	if got := len(f.archive(t)["characters"].([]any)); got != 1 {
		t.Fatalf("archive rows after manual deletion = %d, want 1", got)
	}
}

func TestDeadArchiveKeepsTheNewestFiftyAndEvictsTheOldest(t *testing.T) {
	f := newFixture(t)
	sessionToken := f.characterSessionToken(t, "cap@example.com")
	character := f.createCharacter(t, sessionToken, "Zara", "#aabbcc")
	status, entered := f.enterGame(t, f.issueGameToken(t, sessionToken), character)
	if status != http.StatusOK {
		t.Fatalf("entry = %d %v", status, entered)
	}

	// Seed the archive just below the cap with older deaths. The fake clock
	// dies Zara at baseTime, so Zara is the newest and Hero00 is the oldest.
	for i := 0; i < 50; i++ {
		name := fmt.Sprintf("Hero%02d", i)
		diedAt := baseTime.Add(-time.Duration(50-i) * time.Minute).Format(time.RFC3339Nano)
		if _, err := f.db.Exec(
			`INSERT INTO dead_characters (name, died_at) VALUES (?, ?)`, name, diedAt,
		); err != nil {
			t.Fatalf("seed dead character %d: %v", i, err)
		}
	}

	status, body := f.dieGame(t, gameRunToken(t, entered), character)
	if status != http.StatusOK || body["name"] != "Zara" {
		t.Fatalf("death = %d %v", status, body)
	}

	var count int
	if err := f.db.QueryRow(`SELECT COUNT(*) FROM dead_characters`).Scan(&count); err != nil {
		t.Fatalf("count archive: %v", err)
	}
	if count != 50 {
		t.Fatalf("archive rows = %d, want 50", count)
	}
	var oldest int
	if err := f.db.QueryRow(
		`SELECT COUNT(*) FROM dead_characters WHERE name = 'Hero00'`,
	).Scan(&oldest); err != nil {
		t.Fatalf("count oldest: %v", err)
	}
	if oldest != 0 {
		t.Fatal("the oldest archive record was not evicted")
	}
	archive := f.archive(t)
	entries := archive["characters"].([]any)
	if len(entries) != 50 {
		t.Fatalf("archive response entries = %d, want 50", len(entries))
	}
	first := entries[0].(map[string]any)
	if first["name"] != "Zara" {
		t.Fatalf("newest archive entry = %v, want Zara", first)
	}
}

func TestArchiveEntryHasOnlyNameAndDeathTime(t *testing.T) {
	f := newFixture(t)
	if _, err := f.db.Exec(
		`INSERT INTO dead_characters (name, died_at) VALUES (?, ?)`,
		"Élodie", baseTime.Format(time.RFC3339Nano),
	); err != nil {
		t.Fatalf("insert archive row: %v", err)
	}
	archive := f.archive(t)
	entries := archive["characters"].([]any)
	if len(entries) != 1 {
		t.Fatalf("archive entries = %d, want 1", len(entries))
	}
	entry := entries[0].(map[string]any)
	if len(entry) != 2 {
		t.Fatalf("archive entry = %v, want exactly name and died_at", entry)
	}
	if entry["name"] != "Élodie" || entry["died_at"] != "2026-03-01T10:00:00Z" {
		t.Fatalf("archive entry = %v", entry)
	}
}
