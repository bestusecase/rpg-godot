package deploytest

// Minimal systemd unit parser for the checked-in service files. It supports the
// syntax the repository actually uses: [Section] headers, repeated keys,
// comments, and backslash line continuations. Tests assert the security and
// lifecycle contract of each unit rather than starting real services.

import (
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
)

// Unit is a parsed systemd unit file.
type Unit struct {
	Name     string
	Sections map[string]map[string][]string
}

// LoadUnit reads and parses a unit file.
func LoadUnit(path string) (*Unit, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	unit, err := ParseUnit(string(raw))
	if err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	unit.Name = path
	return unit, nil
}

// ParseUnit parses unit text.
func ParseUnit(source string) (*Unit, error) {
	unit := &Unit{Sections: map[string]map[string][]string{}}
	section := ""
	lines := strings.Split(strings.ReplaceAll(source, "\r\n", "\n"), "\n")

	var pending string
	for index, line := range lines {
		line = strings.TrimSpace(line)
		if pending != "" {
			line = pending + " " + line
			pending = ""
		}
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
			continue
		}
		if strings.HasSuffix(line, "\\") {
			pending = strings.TrimSuffix(line, "\\")
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			section = strings.TrimSuffix(strings.TrimPrefix(line, "["), "]")
			if section == "" {
				return nil, fmt.Errorf("line %d: empty section", index+1)
			}
			if _, ok := unit.Sections[section]; !ok {
				unit.Sections[section] = map[string][]string{}
			}
			continue
		}
		if section == "" {
			return nil, fmt.Errorf("line %d: key outside a section", index+1)
		}
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			return nil, fmt.Errorf("line %d: expected key=value", index+1)
		}
		key = strings.TrimSpace(key)
		unit.Sections[section][key] = append(unit.Sections[section][key], strings.TrimSpace(value))
	}
	if pending != "" {
		return nil, fmt.Errorf("unterminated line continuation")
	}
	return unit, nil
}

// Values returns every value for key in section.
func (u *Unit) Values(section, key string) []string {
	values, ok := u.Sections[section]
	if !ok {
		return nil
	}
	return values[key]
}

// Value returns the last value for key in section.
func (u *Unit) Value(section, key string) string {
	values := u.Values(section, key)
	if len(values) == 0 {
		return ""
	}
	return values[len(values)-1]
}

// Has reports whether key exists in section.
func (u *Unit) Has(section, key string) bool {
	return len(u.Values(section, key)) > 0
}

// HasDirective reports whether value is one of the whitespace-separated words
// in key's value.
func (u *Unit) HasDirective(section, key, value string) bool {
	for _, field := range strings.Fields(u.Value(section, key)) {
		if field == value {
			return true
		}
	}
	return false
}

// RestartSec parses the RestartSec duration, defaulting to systemd's 100ms.
func (u *Unit) RestartSec() time.Duration {
	raw := u.Value("Service", "RestartSec")
	if raw == "" {
		return 100 * time.Millisecond
	}
	d, err := parseDuration(raw)
	if err != nil {
		return -1
	}
	return d
}

// StartLimitInterval parses StartLimitIntervalSec, defaulting to 10s.
func (u *Unit) StartLimitInterval() time.Duration {
	raw := u.Value("Unit", "StartLimitIntervalSec")
	if raw == "" {
		// systemd's current default when the key is absent.
		return 10 * time.Second
	}
	d, err := parseDuration(raw)
	if err != nil {
		return -1
	}
	return d
}

// StartLimitBurst parses StartLimitBurst, defaulting to 5.
func (u *Unit) StartLimitBurst() int {
	raw := u.Value("Unit", "StartLimitBurst")
	if raw == "" {
		return 5
	}
	n, err := strconv.Atoi(raw)
	if err != nil {
		return -1
	}
	return n
}

func parseDuration(raw string) (time.Duration, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return 0, fmt.Errorf("empty duration")
	}
	// systemd accepts bare integers as seconds.
	if n, err := strconv.Atoi(raw); err == nil {
		return time.Duration(n) * time.Second, nil
	}
	return time.ParseDuration(raw)
}
