package character_test

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/character"
	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
)

var baseTime = time.Date(2026, time.March, 1, 10, 0, 0, 0, time.UTC)

type fixture struct {
	db      *database.DB
	clock   *clock.Fake
	service *character.Service
}

func newFixture(t *testing.T) *fixture {
	t.Helper()

	db, err := database.Open(context.Background(), filepath.Join(t.TempDir(), "auth.db"))
	if err != nil {
		t.Fatalf("database.Open() error = %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if _, err := db.Migrate(context.Background()); err != nil {
		t.Fatalf("Migrate() error = %v", err)
	}

	fakeClock := clock.NewFake(baseTime)
	service, err := character.New(character.Options{DB: db, Clock: fakeClock})
	if err != nil {
		t.Fatalf("character.New() error = %v", err)
	}
	return &fixture{db: db, clock: fakeClock, service: service}
}

func (f *fixture) account(t *testing.T, address string) int64 {
	t.Helper()
	result, err := f.db.Exec(
		`INSERT INTO accounts (email, password_hash) VALUES (?, ?)`,
		address, "hash-value",
	)
	if err != nil {
		t.Fatalf("insert account %q: %v", address, err)
	}
	id, err := result.LastInsertId()
	if err != nil {
		t.Fatalf("account id: %v", err)
	}
	return id
}

func (f *fixture) create(t *testing.T, accountID int64, name, colour string) character.Character {
	t.Helper()
	created, err := f.service.Create(context.Background(), accountID, name, colour)
	if err != nil {
		t.Fatalf("Create(%q) error = %v", name, err)
	}
	return created
}

func countRows(t *testing.T, f *fixture, query string, args ...any) int {
	t.Helper()
	var count int
	if err := f.db.QueryRow(query, args...).Scan(&count); err != nil {
		t.Fatalf("count rows: %v", err)
	}
	return count
}

func TestValidateNameAcceptsUnicodeAndPunctuation(t *testing.T) {
	valid := []string{
		"Aria",
		"Jon Snow",
		"O'Brien",
		"Jean-Luc",
		"Élodie",
		"Игрок",
		"玩家一号",
		"D'Arcy 2",
		"  Aria  ",
	}
	for _, name := range valid {
		if _, _, err := character.ValidateName(name); err != nil {
			t.Errorf("ValidateName(%q) error = %v, want nil", name, err)
		}
	}

	if got, _, err := character.ValidateName("  Aria  "); err != nil || got != "Aria" {
		t.Fatalf("display name = %q, %v; want trimmed %q", got, err, "Aria")
	}
}

func TestValidateNameRejectsBadInput(t *testing.T) {
	cases := map[string]string{
		"too short":        "ab",
		"empty":            "",
		"whitespace only":  "   ",
		"too long":         "Abcdefghijklmnopq",
		"control char":     "Ari\x00a",
		"newline":          "Aria\n",
		"tab":              "Aria\tSnow",
		"emoji":            "Aria😀",
		"punctuation":      "Aria!",
		"underscore":       "Aria_Snow",
		"non-breaking gap": "Aria\u00a0Snow",
	}
	for label, name := range cases {
		if _, _, err := character.ValidateName(name); !errors.Is(err, character.ErrInvalidName) {
			t.Errorf("%s: ValidateName(%q) error = %v, want ErrInvalidName", label, name, err)
		}
	}
}

func TestValidateNameCaseFoldsForUniqueness(t *testing.T) {
	pairs := [][2]string{
		{"Aria", "aria"},
		{"ÉLODIE", "élodie"},
		{"Kelvin", "\u212Aelvin"},
		{"Jon Snow", "JON SNOW"},
	}
	for _, pair := range pairs {
		first, _, err := character.ValidateName(pair[0])
		if err != nil {
			t.Fatalf("ValidateName(%q) error = %v", pair[0], err)
		}
		second, _, err := character.ValidateName(pair[1])
		if err != nil {
			t.Fatalf("ValidateName(%q) error = %v", pair[1], err)
		}
		if character.NormalizeName(first) != character.NormalizeName(second) {
			t.Errorf("normalized names differ: %q (%q) vs %q (%q)",
				first, character.NormalizeName(first), second, character.NormalizeName(second))
		}
	}
}

func TestValidateBodyColor(t *testing.T) {
	valid := map[string]string{
		"#AbC":      "#abc",
		"#AABBCC":   "#aabbcc",
		"#11223344": "#11223344",
		"Blue":      "blue",
		"  teal  ":  "teal",
	}
	for input, want := range valid {
		got, err := character.ValidateBodyColor(input)
		if err != nil {
			t.Errorf("ValidateBodyColor(%q) error = %v", input, err)
			continue
		}
		if got != want {
			t.Errorf("ValidateBodyColor(%q) = %q, want %q", input, got, want)
		}
	}

	invalid := []string{"", "#12", "#zzzzzz", "re d", "a\x00bc", "1cat", "#12345"}
	for _, input := range invalid {
		if _, err := character.ValidateBodyColor(input); !errors.Is(err, character.ErrInvalidBodyColor) {
			t.Errorf("ValidateBodyColor(%q) error = %v, want ErrInvalidBodyColor", input, err)
		}
	}
}

func TestCreateStoresDisplayAndNormalizedNamesWithBodyColor(t *testing.T) {
	f := newFixture(t)
	accountID := f.account(t, "player@example.com")

	created := f.create(t, accountID, "  Élodie  ", "#AABBCC")
	if created.Name != "Élodie" {
		t.Fatalf("created name = %q, want trimmed display form", created.Name)
	}
	if created.BodyColor != "#aabbcc" {
		t.Fatalf("body colour = %q, want normalized hex", created.BodyColor)
	}

	var storedName, storedNormalized, storedColour string
	if err := f.db.QueryRow(
		`SELECT name, name_normalized, body_color FROM living_characters WHERE id = ?`,
		created.ID,
	).Scan(&storedName, &storedNormalized, &storedColour); err != nil {
		t.Fatalf("read character: %v", err)
	}
	if storedName != "Élodie" || storedColour != "#aabbcc" {
		t.Fatalf("stored name/colour = %q/%q", storedName, storedColour)
	}
	if storedNormalized != character.NormalizeName("Élodie") {
		t.Fatalf("stored normalized name = %q, want %q", storedNormalized, character.NormalizeName("Élodie"))
	}
}

func TestCreateRejectsInvalidNameAndColor(t *testing.T) {
	f := newFixture(t)
	accountID := f.account(t, "player@example.com")

	if _, err := f.service.Create(context.Background(), accountID, "ab", "#112233"); !errors.Is(err, character.ErrInvalidName) {
		t.Fatalf("short name error = %v, want ErrInvalidName", err)
	}
	if _, err := f.service.Create(context.Background(), accountID, "Aria", "rgb(1,2,3)"); !errors.Is(err, character.ErrInvalidBodyColor) {
		t.Fatalf("bad colour error = %v, want ErrInvalidBodyColor", err)
	}
	if got := countRows(t, f, `SELECT COUNT(*) FROM living_characters`); got != 0 {
		t.Fatalf("character count = %d, want 0", got)
	}
}

func TestDuplicateNamesAreRejectedCaseInsensitively(t *testing.T) {
	f := newFixture(t)
	first := f.account(t, "first@example.com")
	second := f.account(t, "second@example.com")

	f.create(t, first, "Aragorn", "#112233")
	if _, err := f.service.Create(context.Background(), second, "aragorn", "#445566"); !errors.Is(err, character.ErrDuplicateName) {
		t.Fatalf("ASCII case duplicate error = %v, want ErrDuplicateName", err)
	}

	f.create(t, first, "Élodie", "#112233")
	if _, err := f.service.Create(context.Background(), second, "éLODIE", "#445566"); !errors.Is(err, character.ErrDuplicateName) {
		t.Fatalf("Unicode case duplicate error = %v, want ErrDuplicateName", err)
	}
}

func TestAccountCanOwnAtMostThreeLivingCharacters(t *testing.T) {
	f := newFixture(t)
	accountID := f.account(t, "player@example.com")

	for _, name := range []string{"Alpha", "Beta", "Gamma"} {
		f.create(t, accountID, name, "#112233")
	}

	if _, err := f.service.Create(context.Background(), accountID, "Delta", "#445566"); !errors.Is(err, character.ErrLimitReached) {
		t.Fatalf("fourth character error = %v, want ErrLimitReached", err)
	}
	if got := countRows(t, f, `SELECT COUNT(*) FROM living_characters WHERE account_id = ?`, accountID); got != 3 {
		t.Fatalf("character count = %d, want 3", got)
	}
}

func TestListAndSelectPersistTheSavedCharacter(t *testing.T) {
	f := newFixture(t)
	accountID := f.account(t, "player@example.com")

	first := f.create(t, accountID, "Alpha", "#112233")
	second := f.create(t, accountID, "Beta", "#445566")

	roster, err := f.service.List(context.Background(), accountID)
	if err != nil {
		t.Fatalf("List() error = %v", err)
	}
	if len(roster.Characters) != 2 || roster.Limit != character.MaxCharacters {
		t.Fatalf("roster = %+v", roster)
	}
	if roster.SelectedID != first.ID {
		t.Fatalf("initial selection = %d, want first character %d", roster.SelectedID, first.ID)
	}

	selected, err := f.service.Select(context.Background(), accountID, second.ID)
	if err != nil {
		t.Fatalf("Select() error = %v", err)
	}
	if selected.ID != second.ID {
		t.Fatalf("selected = %+v", selected)
	}

	roster, err = f.service.List(context.Background(), accountID)
	if err != nil {
		t.Fatalf("List() error = %v", err)
	}
	if roster.SelectedID != second.ID {
		t.Fatalf("saved selection = %d, want %d", roster.SelectedID, second.ID)
	}
}

func TestSelectRejectsAnotherAccountsCharacter(t *testing.T) {
	f := newFixture(t)
	mine := f.account(t, "mine@example.com")
	theirs := f.account(t, "theirs@example.com")
	other := f.create(t, theirs, "Aragorn", "#112233")

	if _, err := f.service.Select(context.Background(), mine, other.ID); !errors.Is(err, character.ErrNotFound) {
		t.Fatalf("Select() error = %v, want ErrNotFound", err)
	}
}

func TestDeleteRequiresTheTypedName(t *testing.T) {
	f := newFixture(t)
	accountID := f.account(t, "player@example.com")
	created := f.create(t, accountID, "Aragorn", "#112233")

	if _, err := f.service.Delete(context.Background(), accountID, created.ID, "Boromir"); !errors.Is(err, character.ErrNameMismatch) {
		t.Fatalf("wrong typed name error = %v, want ErrNameMismatch", err)
	}
	if _, err := f.service.Delete(context.Background(), accountID, created.ID, ""); !errors.Is(err, character.ErrNameMismatch) {
		t.Fatalf("empty typed name error = %v, want ErrNameMismatch", err)
	}
	if got := countRows(t, f, `SELECT COUNT(*) FROM living_characters`); got != 1 {
		t.Fatalf("character count = %d, want 1 after failed deletion", got)
	}
	if got := countRows(t, f, `SELECT COUNT(*) FROM character_audit_log`); got != 0 {
		t.Fatalf("audit rows = %d, want 0 after failed deletion", got)
	}
}

func TestDeleteFreesTheSlotAuditsAndSkipsTheArchive(t *testing.T) {
	f := newFixture(t)
	accountID := f.account(t, "player@example.com")

	f.create(t, accountID, "Alpha", "#112233")
	beta := f.create(t, accountID, "Beta", "#445566")
	f.create(t, accountID, "Gamma", "#778899")
	if _, err := f.service.Select(context.Background(), accountID, beta.ID); err != nil {
		t.Fatalf("Select() error = %v", err)
	}

	// Typing the name with different case is still deliberate confirmation and
	// matches the stored display name.
	deleted, err := f.service.Delete(context.Background(), accountID, beta.ID, "beta")
	if err != nil {
		t.Fatalf("Delete() error = %v", err)
	}
	if deleted.Name != "Beta" {
		t.Fatalf("deleted character = %+v", deleted)
	}

	roster, err := f.service.List(context.Background(), accountID)
	if err != nil {
		t.Fatalf("List() error = %v", err)
	}
	if len(roster.Characters) != 2 {
		t.Fatalf("roster size = %d, want 2", len(roster.Characters))
	}
	for _, value := range roster.Characters {
		if value.ID == beta.ID {
			t.Fatal("deleted character is still listed")
		}
	}

	// Selection pointed at Beta; the cascade removes it instead of dangling.
	if roster.SelectedID != 0 {
		t.Fatalf("selection after deleting the selected character = %d, want 0", roster.SelectedID)
	}

	// The freed slot can be reused.
	delta := f.create(t, accountID, "Delta", "#aabbcc")
	if delta.ID == 0 {
		t.Fatal("replacement character has no id")
	}

	var (
		auditAccount   int64
		auditCharacter int64
		auditName      string
		auditAction    string
	)
	if err := f.db.QueryRow(
		`SELECT account_id, character_id, character_name, action FROM character_audit_log`,
	).Scan(&auditAccount, &auditCharacter, &auditName, &auditAction); err != nil {
		t.Fatalf("read audit row: %v", err)
	}
	if auditAccount != accountID || auditCharacter != beta.ID || auditName != "Beta" || auditAction != "delete" {
		t.Fatalf("audit row = %d/%d/%q/%q", auditAccount, auditCharacter, auditName, auditAction)
	}

	if got := countRows(t, f, `SELECT COUNT(*) FROM dead_characters`); got != 0 {
		t.Fatalf("dead archive rows = %d, want 0 for a deliberate deletion", got)
	}
}

func TestDeleteRejectsAnotherAccountsCharacter(t *testing.T) {
	f := newFixture(t)
	mine := f.account(t, "mine@example.com")
	theirs := f.account(t, "theirs@example.com")
	other := f.create(t, theirs, "Aragorn", "#112233")

	if _, err := f.service.Delete(context.Background(), mine, other.ID, "Aragorn"); !errors.Is(err, character.ErrNotFound) {
		t.Fatalf("Delete() error = %v, want ErrNotFound", err)
	}
	if got := countRows(t, f, `SELECT COUNT(*) FROM living_characters`); got != 1 {
		t.Fatalf("character count = %d, want 1", got)
	}
}

func TestCharacterMutationsAreRateLimitedPerAccount(t *testing.T) {
	f := newFixture(t)
	accountID := f.account(t, "player@example.com")
	created := f.create(t, accountID, "Alpha", "#112233")

	// The first create consumed one of the window's allowances. Spend the rest
	// on selections, then expect the next mutation to be limited.
	for i := 0; i < 29; i++ {
		if _, err := f.service.Select(context.Background(), accountID, created.ID); err != nil {
			t.Fatalf("Select() call %d error = %v", i+1, err)
		}
	}
	if _, err := f.service.Select(context.Background(), accountID, created.ID); !errors.Is(err, character.ErrRateLimited) {
		t.Fatalf("rate-limited error = %v, want ErrRateLimited", err)
	}
}

func TestTimestampsAreUTC(t *testing.T) {
	f := newFixture(t)
	accountID := f.account(t, "player@example.com")
	created := f.create(t, accountID, "Alpha", "#112233")
	if !created.CreatedAt.Equal(baseTime) {
		t.Fatalf("created at = %s, want %s", created.CreatedAt, baseTime)
	}
}

func TestNormalizeNameDoesNotAccumulateWhitespace(t *testing.T) {
	if got := character.NormalizeName("  Aria  "); badWhitespace(got) {
		t.Fatalf("NormalizeName() kept surrounding whitespace: %q", got)
	}
}

func badWhitespace(value string) bool {
	return strings.TrimSpace(value) != value
}
