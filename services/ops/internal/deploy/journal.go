package deploy

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Deploy stages. They are persisted verbatim so an operator can reconstruct
// exactly how far an interrupted deploy advanced.
const (
	StagePreflight  = "preflight"
	StageGuard      = "guard"
	StageAutosave   = "autosave"
	StageSnapshot   = "snapshot"
	StageOffsite    = "offsite_backup"
	StageStop       = "stop"
	StageBackup     = "backup"
	StageInstall    = "install"
	StageMigrate    = "migrate"
	StageStart      = "start"
	StageHealth     = "health"
	StageComplete   = "complete"
	StageRefused    = "refused"
	StageAborted    = "aborted"
	StageRollback   = "rollback"
	StageRolledBack = "rolled_back"
	StageFailed     = "failed"
)

// JournalEntry is one append-only JSON line. Data carries the paths an
// operator (or `ops deploy recover`) needs after a crash.
type JournalEntry struct {
	At        time.Time         `json:"at"`
	Operation string            `json:"operation"`
	Stage     string            `json:"stage"`
	Action    string            `json:"action"`
	Detail    string            `json:"detail,omitempty"`
	Data      map[string]string `json:"data,omitempty"`
}

// Journal is an append-only on-disk record. Every destructive step is written
// and fsynced before it runs, so an interrupted process leaves a recoverable
// trail instead of only a final error.
type Journal struct {
	path string
	now  func() time.Time
}

// OpenJournal prepares the journal directory. The file itself is created on
// the first append.
func OpenJournal(path string, now func() time.Time) (*Journal, error) {
	path = strings.TrimSpace(path)
	if path == "" {
		return nil, errors.New("deploy journal path is not configured")
	}
	absolute, err := filepath.Abs(path)
	if err != nil {
		return nil, fmt.Errorf("resolve deploy journal: %w", err)
	}
	if err := os.MkdirAll(filepath.Dir(absolute), 0o750); err != nil {
		return nil, fmt.Errorf("create deploy journal directory: %w", err)
	}
	if now == nil {
		now = time.Now
	}
	return &Journal{path: absolute, now: now}, nil
}

// Path returns the absolute journal path.
func (j *Journal) Path() string {
	if j == nil {
		return ""
	}
	return j.path
}

// Append writes one line and fsyncs it before returning. A deploy aborts when
// this fails: without the trail, automatic recovery is guesswork.
func (j *Journal) Append(entry JournalEntry) error {
	if j == nil {
		return errors.New("deploy journal is not open")
	}
	if entry.At.IsZero() {
		entry.At = j.now().UTC()
	}
	raw, err := json.Marshal(entry)
	if err != nil {
		return fmt.Errorf("encode deploy journal entry: %w", err)
	}
	file, err := os.OpenFile(j.path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o640)
	if err != nil {
		return fmt.Errorf("open deploy journal: %w", err)
	}
	defer file.Close()
	if _, err := file.Write(append(raw, '\n')); err != nil {
		return fmt.Errorf("write deploy journal: %w", err)
	}
	if err := file.Sync(); err != nil {
		return fmt.Errorf("sync deploy journal: %w", err)
	}
	return nil
}

// ReadJournal returns every valid entry. A torn final line from a crash is
// ignored so recovery can still read the steps that were fully written.
func ReadJournal(path string) ([]JournalEntry, error) {
	path = strings.TrimSpace(path)
	if path == "" {
		return nil, nil
	}
	file, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("open deploy journal: %w", err)
	}
	defer file.Close()

	entries := make([]JournalEntry, 0, 16)
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		var entry JournalEntry
		if err := json.Unmarshal([]byte(line), &entry); err != nil {
			// A partially written trailing line is expected after a crash.
			continue
		}
		entries = append(entries, entry)
	}
	if err := scanner.Err(); err != nil {
		return nil, fmt.Errorf("read deploy journal: %w", err)
	}
	return entries, nil
}

// LatestOperation returns the entries of the most recent operation. The
// boolean is false when the journal has never recorded a deploy.
func LatestOperation(entries []JournalEntry) (string, []JournalEntry, bool) {
	last := ""
	start := 0
	for index, entry := range entries {
		if entry.Operation != "" && entry.Operation != last {
			last = entry.Operation
			start = index
		}
	}
	if last == "" {
		return "", nil, false
	}
	return last, entries[start:], true
}

// TerminalStage reports whether an operation no longer needs recovery.
func TerminalStage(stage string) bool {
	switch stage {
	case StageComplete, StageRefused, StageAborted, StageRolledBack:
		return true
	}
	return false
}

// MergeData flattens every Data map in an operation. Later entries win.
func MergeData(entries []JournalEntry) map[string]string {
	merged := map[string]string{}
	for _, entry := range entries {
		for key, value := range entry.Data {
			merged[key] = value
		}
	}
	return merged
}
