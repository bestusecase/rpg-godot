// Package version compares content versions for monotonic activation.
//
// Content versions are intentionally opaque strings in the manifest, but the
// deploy worker needs a total order so a delayed fetch can never replace a
// newer active pack. This package accepts a dotted numeric core with an
// optional semver-style prerelease and build metadata:
//
//	1.6.0
//	1.7.0-rc.1
//	2.0.0+build.7
//
// The numeric core is compared component by component (so 1.10.0 is newer
// than 1.9.0). A version without a prerelease is newer than the same core with
// one. Build metadata is ignored, matching semantic versioning precedence.
package version

import (
	"errors"
	"fmt"
	"strconv"
	"strings"
)

// Version is a parsed, comparable content version.
type Version struct {
	core []uint64
	pre  []string
	raw  string
}

// Parse turns a content_version string into a comparable Version. An empty
// string, an empty numeric component, or a non-numeric core is an error.
func Parse(raw string) (Version, error) {
	if raw == "" {
		return Version{}, errors.New("content version is empty")
	}
	original := raw

	// Build metadata never affects precedence.
	if index := strings.IndexByte(raw, '+'); index >= 0 {
		if index == len(raw)-1 {
			return Version{}, fmt.Errorf("content version %q has empty build metadata", original)
		}
		raw = raw[:index]
		if raw == "" {
			return Version{}, fmt.Errorf("content version %q has empty core", original)
		}
	}

	var prerelease []string
	if index := strings.IndexByte(raw, '-'); index >= 0 {
		raw, prerelease = raw[:index], strings.Split(raw[index+1:], ".")
		if raw == "" {
			return Version{}, fmt.Errorf("content version %q has empty core", original)
		}
		for _, identifier := range prerelease {
			if identifier == "" {
				return Version{}, fmt.Errorf("content version %q has an empty prerelease identifier", original)
			}
		}
	}

	parts := strings.Split(raw, ".")
	core := make([]uint64, 0, len(parts))
	for _, part := range parts {
		if part == "" {
			return Version{}, fmt.Errorf("content version %q has an empty component", original)
		}
		number, err := strconv.ParseUint(part, 10, 64)
		if err != nil {
			return Version{}, fmt.Errorf("content version %q component %q is not a number", original, part)
		}
		core = append(core, number)
	}

	return Version{core: core, pre: prerelease, raw: original}, nil
}

// String returns the original version text.
func (v Version) String() string {
	return v.raw
}

// Compare returns -1 when a is older than b, 0 when they have equal
// precedence, and 1 when a is newer than b.
func Compare(a, b Version) int {
	length := len(a.core)
	if len(b.core) > length {
		length = len(b.core)
	}
	for index := 0; index < length; index++ {
		left := uint64(0)
		if index < len(a.core) {
			left = a.core[index]
		}
		right := uint64(0)
		if index < len(b.core) {
			right = b.core[index]
		}
		if left < right {
			return -1
		}
		if left > right {
			return 1
		}
	}

	switch {
	case len(a.pre) == 0 && len(b.pre) == 0:
		return 0
	case len(a.pre) == 0:
		return 1
	case len(b.pre) == 0:
		return -1
	}

	length = len(a.pre)
	if len(b.pre) < length {
		length = len(b.pre)
	}
	for index := 0; index < length; index++ {
		if compared := compareIdentifier(a.pre[index], b.pre[index]); compared != 0 {
			return compared
		}
	}
	switch {
	case len(a.pre) < len(b.pre):
		return -1
	case len(a.pre) > len(b.pre):
		return 1
	}
	return 0
}

// CompareStrings parses and compares two content versions.
func CompareStrings(a, b string) (int, error) {
	left, err := Parse(a)
	if err != nil {
		return 0, err
	}
	right, err := Parse(b)
	if err != nil {
		return 0, err
	}
	return Compare(left, right), nil
}

func compareIdentifier(a, b string) int {
	aNumber, aErr := strconv.ParseUint(a, 10, 64)
	bNumber, bErr := strconv.ParseUint(b, 10, 64)
	switch {
	case aErr == nil && bErr == nil:
		if aNumber < bNumber {
			return -1
		}
		if aNumber > bNumber {
			return 1
		}
		return 0
	case aErr == nil:
		return -1
	case bErr == nil:
		return 1
	}
	return strings.Compare(a, b)
}
