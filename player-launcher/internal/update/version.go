package update

import (
	"fmt"
	"strconv"
	"strings"
)

// version is the parsed form of a release/manifest version such as 0.2.0 or
// 0.2.0-rc.1. It is deliberately small: the launcher only needs ordering and
// equality, not full semver range syntax.
type version struct {
	major int
	minor int
	patch int
	pre   string
}

func parseVersion(value string) (version, error) {
	text := strings.TrimSpace(value)
	text = strings.TrimPrefix(text, "v")
	if text == "" {
		return version{}, fmt.Errorf("version is empty")
	}
	core := text
	if index := strings.IndexByte(text, '+'); index >= 0 {
		core = text[:index]
	}
	pre := ""
	if index := strings.IndexByte(core, '-'); index >= 0 {
		pre = core[index+1:]
		core = core[:index]
		if pre == "" {
			return version{}, fmt.Errorf("version %q has an empty pre-release", value)
		}
	}
	parts := strings.Split(core, ".")
	if len(parts) != 3 {
		return version{}, fmt.Errorf("version %q must have major.minor.patch", value)
	}
	numbers := make([]int, 3)
	for i, part := range parts {
		if part == "" {
			return version{}, fmt.Errorf("version %q has an empty component", value)
		}
		number, err := strconv.Atoi(part)
		if err != nil || number < 0 {
			return version{}, fmt.Errorf("version %q has a non-numeric component %q", value, part)
		}
		numbers[i] = number
	}
	parsed := version{major: numbers[0], minor: numbers[1], patch: numbers[2], pre: pre}
	return parsed, nil
}

// compareVersions returns -1, 0, or 1 as a is older than, equal to, or newer
// than b. Pre-release identifiers sort before the matching release.
func compareVersions(a, b string) (int, error) {
	left, err := parseVersion(a)
	if err != nil {
		return 0, err
	}
	right, err := parseVersion(b)
	if err != nil {
		return 0, err
	}
	for _, pair := range [][2]int{{left.major, right.major}, {left.minor, right.minor}, {left.patch, right.patch}} {
		switch {
		case pair[0] < pair[1]:
			return -1, nil
		case pair[0] > pair[1]:
			return 1, nil
		}
	}
	switch {
	case left.pre == "" && right.pre == "":
		return 0, nil
	case left.pre == "":
		return 1, nil
	case right.pre == "":
		return -1, nil
	}
	return comparePrerelease(left.pre, right.pre), nil
}

func comparePrerelease(a, b string) int {
	left := strings.Split(a, ".")
	right := strings.Split(b, ".")
	for i := 0; i < len(left) && i < len(right); i++ {
		leftNumber, leftErr := strconv.Atoi(left[i])
		rightNumber, rightErr := strconv.Atoi(right[i])
		switch {
		case leftErr == nil && rightErr == nil:
			if leftNumber < rightNumber {
				return -1
			}
			if leftNumber > rightNumber {
				return 1
			}
		case leftErr == nil:
			return -1 // numeric identifiers sort below alphanumeric ones
		case rightErr == nil:
			return 1
		default:
			if left[i] < right[i] {
				return -1
			}
			if left[i] > right[i] {
				return 1
			}
		}
	}
	switch {
	case len(left) < len(right):
		return -1
	case len(left) > len(right):
		return 1
	}
	return 0
}
