package character

import (
	"fmt"
	"strings"
	"unicode"
)

// ValidateName applies the roster name rules. The returned display name is
// trimmed and retains the player's chosen casing. The normalized name is the
// case-folded form used for the uniqueness constraint.
//
// Rules: 3 to 16 characters after trimming, Unicode letters, numbers, ASCII
// space, hyphen, and apostrophe only. Control characters are rejected outright,
// including in the untrimmed input.
func ValidateName(raw string) (display, normalized string, err error) {
	for _, r := range raw {
		if unicode.IsControl(r) {
			return "", "", fmt.Errorf("%w: control characters are not allowed", ErrInvalidName)
		}
	}

	display = strings.TrimSpace(raw)
	count := 0
	for _, r := range display {
		count++
		switch {
		case unicode.IsLetter(r), unicode.IsNumber(r):
		case r == ' ', r == '-', r == '\'', r == '\u2019':
		default:
			return "", "", fmt.Errorf("%w: only letters, numbers, spaces, hyphens, and apostrophes are allowed", ErrInvalidName)
		}
	}
	if count < MinNameLength || count > MaxNameLength {
		return "", "", fmt.Errorf("%w: use %d to %d characters", ErrInvalidName, MinNameLength, MaxNameLength)
	}

	return display, NormalizeName(display), nil
}

// NormalizeName trims surrounding whitespace and folds Unicode case with
// unicode.SimpleFold. Folding picks the smallest rune in each case orbit, which
// makes the result stable for uniqueness comparisons (for example "K", "k",
// and the Kelvin sign share a value). It is not a full Unicode case fold, so
// characters such as the German sharp s keep their own orbit.
func NormalizeName(raw string) string {
	trimmed := strings.TrimSpace(raw)
	var builder strings.Builder
	builder.Grow(len(trimmed))
	for _, r := range trimmed {
		builder.WriteRune(foldRune(r))
	}
	return builder.String()
}

func foldRune(r rune) rune {
	smallest := r
	next := unicode.SimpleFold(r)
	// Case-folding orbits have at most four members; the bound protects
	// against a malformed fold table.
	for i := 0; i < 8 && next != r; i++ {
		if next < smallest {
			smallest = next
		}
		next = unicode.SimpleFold(next)
	}
	return smallest
}

// ValidateBodyColor accepts a trimmed hex colour (#rgb, #rrggbb, #rrggbbaa) or
// a named colour of 4 to 24 ASCII letters. The result is lowercased so the
// stored value is stable for the launcher and the game client.
func ValidateBodyColor(raw string) (string, error) {
	for _, r := range raw {
		if unicode.IsControl(r) {
			return "", fmt.Errorf("%w: control characters are not allowed", ErrInvalidBodyColor)
		}
	}

	value := strings.TrimSpace(raw)
	if len(value) < 4 || len(value) > 32 {
		return "", fmt.Errorf("%w: use a hex colour or a colour name", ErrInvalidBodyColor)
	}

	if strings.HasPrefix(value, "#") {
		digits := value[1:]
		switch len(digits) {
		case 3, 6, 8:
		default:
			return "", fmt.Errorf("%w: hex colours have 3, 6, or 8 digits", ErrInvalidBodyColor)
		}
		for _, r := range digits {
			if !isHexDigit(r) {
				return "", fmt.Errorf("%w: hex colours only contain 0-9 and a-f", ErrInvalidBodyColor)
			}
		}
		return strings.ToLower(value), nil
	}

	if len(value) < 4 || len(value) > 24 {
		return "", fmt.Errorf("%w: colour names contain 4 to 24 letters", ErrInvalidBodyColor)
	}
	for _, r := range value {
		if !isASCIILetter(r) {
			return "", fmt.Errorf("%w: colour names contain only letters", ErrInvalidBodyColor)
		}
	}
	return strings.ToLower(value), nil
}

func isHexDigit(r rune) bool {
	return (r >= '0' && r <= '9') || (r >= 'a' && r <= 'f') || (r >= 'A' && r <= 'F')
}

func isASCIILetter(r rune) bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z')
}
