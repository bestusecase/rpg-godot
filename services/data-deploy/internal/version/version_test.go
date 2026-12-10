package version

import "testing"

func TestParseAndCompare(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name  string
		a     string
		b     string
		order int
	}{
		{name: "equal", a: "1.6.0", b: "1.6.0", order: 0},
		{name: "newer minor", a: "1.7.0", b: "1.6.0", order: 1},
		{name: "older major", a: "1.9.0", b: "2.0.0", order: -1},
		{name: "numeric not lexical", a: "1.10.0", b: "1.9.0", order: 1},
		{name: "missing component is zero", a: "1.6", b: "1.6.0", order: 0},
		{name: "extra zero component", a: "1.6.0.0", b: "1.6", order: 0},
		{name: "release beats prerelease", a: "2.0.0", b: "2.0.0-rc.1", order: 1},
		{name: "prerelease ordering", a: "2.0.0-rc.2", b: "2.0.0-rc.10", order: -1},
		{name: "numeric prerelease beats text", a: "2.0.0-1", b: "2.0.0-alpha", order: -1},
		{name: "build metadata ignored", a: "1.6.0+build.9", b: "1.6.0", order: 0},
		{name: "candidate suffix is a prerelease", a: "1.6.0-candidate", b: "1.6.0", order: -1},
	}

	for _, test := range tests {
		test := test
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()
			got, err := CompareStrings(test.a, test.b)
			if err != nil {
				t.Fatalf("CompareStrings(%q, %q): %v", test.a, test.b, err)
			}
			if got != test.order {
				t.Fatalf("CompareStrings(%q, %q) = %d, want %d", test.a, test.b, got, test.order)
			}
			reverse, err := CompareStrings(test.b, test.a)
			if err != nil {
				t.Fatalf("reverse CompareStrings: %v", err)
			}
			if reverse != -test.order {
				t.Fatalf("reverse compare = %d, want %d", reverse, -test.order)
			}
		})
	}
}

func TestParseRejectsUnusableVersions(t *testing.T) {
	t.Parallel()

	for _, raw := range []string{
		"",
		".",
		"1..0",
		"1.6.",
		"v1.6.0",
		"release-1",
		"1.6.0-",
		"1.6.0-rc..1",
		"1.6.0+",
	} {
		raw := raw
		t.Run(raw, func(t *testing.T) {
			t.Parallel()
			if _, err := Parse(raw); err == nil {
				t.Fatalf("Parse(%q) succeeded, want an error", raw)
			}
		})
	}
}

func TestStringPreservesOriginal(t *testing.T) {
	t.Parallel()
	const raw = "1.6.0-rc.1+build.2"
	parsed, err := Parse(raw)
	if err != nil {
		t.Fatalf("Parse: %v", err)
	}
	if got := parsed.String(); got != raw {
		t.Fatalf("String() = %q, want %q", got, raw)
	}
}
