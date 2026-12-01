// Package state owns the persisted deploy status and the monotonic activation
// rules. The active, previous, and staged packs live in one JSON document that
// is replaced atomically under an operating-system file lock.
package state

import (
	"fmt"
	"sort"
	"time"

	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/version"
)

// CurrentSchemaVersion is the on-disk state shape understood by this build.
const CurrentSchemaVersion = 1

// Pack describes one materialised candidate pack.
type Pack struct {
	// Branch is the Git branch the candidate came from.
	Branch string `json:"branch,omitempty"`
	// Version is the manifest content_version.
	Version string `json:"version,omitempty"`
	// Commit is the full Git commit SHA.
	Commit string `json:"commit,omitempty"`
	// Path is the absolute path to the extracted project.
	Path string `json:"path,omitempty"`
	// Valid is the validator verdict. Invalid candidates are never activated.
	Valid bool `json:"valid"`
	// Errors are deterministic validator messages; empty for a valid pack.
	Errors []string `json:"errors,omitempty"`
	// StagedAt records when a feature branch was last staged.
	StagedAt *time.Time `json:"staged_at,omitempty"`
	// ActivatedAt records when this pack most recently became active.
	ActivatedAt *time.Time `json:"activated_at,omitempty"`
}

// Outcome is the result of considering a candidate for activation.
type Outcome string

const (
	// OutcomeActivated means the candidate replaced the active pack.
	OutcomeActivated Outcome = "activated"
	// OutcomeUpToDate means the candidate has the same content version as the
	// active pack, so nothing changed.
	OutcomeUpToDate Outcome = "up_to_date"
	// OutcomeRejected means the candidate is invalid or older than the active
	// pack. The active pack is unchanged.
	OutcomeRejected Outcome = "rejected"
)

// State is the persisted deploy status.
type State struct {
	SchemaVersion int             `json:"schema_version"`
	Sequence      uint64          `json:"sequence"`
	Active        *Pack           `json:"active,omitempty"`
	Previous      *Pack           `json:"previous,omitempty"`
	Staged        map[string]Pack `json:"staged,omitempty"`
	Main          *Pack           `json:"main,omitempty"`
	MainOutcome   Outcome         `json:"main_outcome,omitempty"`
	MainReason    string          `json:"main_reason,omitempty"`
	LastPollAt    *time.Time      `json:"last_poll_at,omitempty"`
	LastError     string          `json:"last_error,omitempty"`
}

// Report is the stable, machine-readable status contract. Staged is sorted by
// branch so output does not depend on map iteration order.
type Report struct {
	SchemaVersion int        `json:"schema_version"`
	DataDir       string     `json:"data_dir"`
	Sequence      uint64     `json:"sequence"`
	Active        *Pack      `json:"active"`
	Previous      *Pack      `json:"previous"`
	Staged        []Pack     `json:"staged"`
	Main          *Pack      `json:"main"`
	MainOutcome   Outcome    `json:"main_outcome,omitempty"`
	MainReason    string     `json:"main_reason,omitempty"`
	LastPollAt    *time.Time `json:"last_poll_at,omitempty"`
	LastError     string     `json:"last_error,omitempty"`
}

// New returns an empty state with the current schema version.
func New() State {
	return State{
		SchemaVersion: CurrentSchemaVersion,
		Staged:        map[string]Pack{},
	}
}

// Normalize fills defaults for documents written by older or partial writers.
func (s *State) Normalize() {
	if s.SchemaVersion == 0 {
		s.SchemaVersion = CurrentSchemaVersion
	}
	if s.Staged == nil {
		s.Staged = map[string]Pack{}
	}
}

// Activate applies the monotonic activation rule: a valid candidate must be
// newer than the active content version. An equal version is a no-op, and an
// older version is rejected so a delayed or replayed poll cannot move content
// backwards. Rollback is the only operation allowed to go backwards.
func (s *State) Activate(candidate Pack, now time.Time) (Outcome, string) {
	if !candidate.Valid {
		return OutcomeRejected, "candidate is not valid"
	}
	if candidate.Version == "" {
		return OutcomeRejected, "candidate has no content version"
	}
	next, err := version.Parse(candidate.Version)
	if err != nil {
		return OutcomeRejected, err.Error()
	}

	if s.Active != nil {
		current, err := version.Parse(s.Active.Version)
		if err != nil {
			return OutcomeRejected, fmt.Sprintf("active content version %q is not comparable: %v", s.Active.Version, err)
		}
		switch order := version.Compare(next, current); {
		case order < 0:
			return OutcomeRejected, fmt.Sprintf(
				"content version %s is older than active %s (out-of-order activation refused)",
				candidate.Version, s.Active.Version,
			)
		case order == 0:
			return OutcomeUpToDate, ""
		}
	}

	instant := now
	candidate.ActivatedAt = &instant
	s.Previous = s.Active
	s.Active = &candidate
	s.Sequence++
	return OutcomeActivated, ""
}

// Stage records a feature-branch candidate without touching active or previous.
func (s *State) Stage(candidate Pack, now time.Time) {
	if s.Staged == nil {
		s.Staged = map[string]Pack{}
	}
	instant := now
	candidate.StagedAt = &instant
	s.Staged[candidate.Branch] = candidate
}

// Rollback swaps the retained previous pack back into active and increments
// the sequence. The replaced pack is retained as the new previous, so a
// rollback can itself be rolled forward.
func (s *State) Rollback(now time.Time) (Pack, bool) {
	if s.Previous == nil {
		return Pack{}, false
	}

	replaced := s.Active
	s.Active = s.Previous
	s.Previous = replaced
	s.Sequence++

	if s.Active != nil {
		instant := now
		s.Active.ActivatedAt = &instant
		return *s.Active, true
	}
	return Pack{}, false
}

// Report returns a copy suitable for status output.
func (s State) Report(dataDir string) Report {
	report := Report{
		SchemaVersion: s.SchemaVersion,
		DataDir:       dataDir,
		Sequence:      s.Sequence,
		MainOutcome:   s.MainOutcome,
		MainReason:    s.MainReason,
		LastPollAt:    s.LastPollAt,
		LastError:     s.LastError,
		Staged:        make([]Pack, 0, len(s.Staged)),
	}
	if s.Active != nil {
		active := *s.Active
		report.Active = &active
	}
	if s.Previous != nil {
		previous := *s.Previous
		report.Previous = &previous
	}
	if s.Main != nil {
		main := *s.Main
		report.Main = &main
	}
	for _, pack := range s.Staged {
		report.Staged = append(report.Staged, pack)
	}
	sort.Slice(report.Staged, func(i, j int) bool {
		return report.Staged[i].Branch < report.Staged[j].Branch
	})
	return report
}
