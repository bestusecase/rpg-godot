// Package worker polls Git, validates candidates, and applies the deploy state
// machine. It is pull-only: it never listens for a webhook or accepts inbound
// deployment requests.
package worker

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/gitrepo"
	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/manifest"
	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/state"
	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/validate"
)

const (
	// DefaultPackRetention keeps unreferenced pack trees around long enough for
	// an operator to inspect a failed candidate.
	DefaultPackRetention = 24 * time.Hour
)

// Options configures a Worker.
type Options struct {
	RepoURL       string
	DataDir       string
	MainBranch    string
	StagePrefixes []string
	ManifestPath  string
	Validator     validate.Validator
	Logger        *slog.Logger
	Now           func() time.Time
	PackRetention time.Duration
}

// Worker polls one mirrored repository and owns the deploy state transitions.
type Worker struct {
	store         *state.Store
	repo          *gitrepo.Repo
	validator     validate.Validator
	logger        *slog.Logger
	now           func() time.Time
	mainBranch    string
	stagePrefixes []string
	manifestPath  string
	retention     time.Duration
}

// New prepares the mirror clone and state directory.
func New(ctx context.Context, options Options) (*Worker, error) {
	if options.Validator == nil {
		return nil, errors.New("validator is required")
	}
	if options.MainBranch == "" {
		return nil, errors.New("main branch is required")
	}
	if options.ManifestPath == "" {
		return nil, errors.New("manifest path is required")
	}
	if options.RepoURL == "" {
		return nil, errors.New("repository URL is required")
	}

	store, err := state.Open(options.DataDir)
	if err != nil {
		return nil, err
	}
	repo, err := gitrepo.Open(ctx, filepath.Join(store.Dir(), "repo.git"), options.RepoURL)
	if err != nil {
		return nil, err
	}

	logger := options.Logger
	if logger == nil {
		logger = slog.Default()
	}
	now := options.Now
	if now == nil {
		now = time.Now
	}
	retention := options.PackRetention
	if retention <= 0 {
		retention = DefaultPackRetention
	}

	return &Worker{
		store:         store,
		repo:          repo,
		validator:     options.Validator,
		logger:        logger,
		now:           now,
		mainBranch:    options.MainBranch,
		stagePrefixes: append([]string(nil), options.StagePrefixes...),
		manifestPath:  options.ManifestPath,
		retention:     retention,
	}, nil
}

// DataDir is the absolute data directory this worker owns.
func (w *Worker) DataDir() string {
	return w.store.Dir()
}

// Run polls immediately and then on every interval until ctx is cancelled.
func (w *Worker) Run(ctx context.Context, interval time.Duration) error {
	if interval <= 0 {
		return errors.New("poll interval must be positive")
	}
	for {
		report, err := w.Poll(ctx)
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			w.logger.Error("data deploy poll failed", "error", err)
		} else {
			w.logReport(report)
		}

		timer := time.NewTimer(interval)
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil
		case <-timer.C:
		}
	}
}

// Poll fetches the mirror, validates main and every matching feature branch,
// then applies one locked state transition. Invalid or older main candidates
// leave the active pack untouched.
func (w *Worker) Poll(ctx context.Context) (state.Report, error) {
	if err := w.repo.Fetch(ctx); err != nil {
		w.recordPollError(err)
		return w.Status(), err
	}

	mainCommit, err := w.repo.Resolve(ctx, "refs/heads/"+w.mainBranch)
	if err != nil {
		w.recordPollError(err)
		return w.Status(), err
	}
	branches, err := w.repo.Branches(ctx, w.stagePrefixes, w.mainBranch)
	if err != nil {
		w.recordPollError(err)
		return w.Status(), err
	}

	mainCandidate := w.candidate(ctx, w.mainBranch, mainCommit)
	if err := ctx.Err(); err != nil {
		return w.Status(), err
	}

	stagedCandidates := make([]state.Pack, 0, len(branches))
	for _, branch := range branches {
		stagedCandidates = append(stagedCandidates, w.candidate(ctx, branch.Name, branch.Commit))
		if err := ctx.Err(); err != nil {
			return w.Status(), err
		}
	}

	updated, err := w.store.WithLock(ctx, func(current *state.State) error {
		now := w.now()
		current.LastPollAt = &now
		current.LastError = ""

		outcome, reason := current.Activate(mainCandidate, now)
		current.MainOutcome = outcome
		current.MainReason = reason
		if outcome == state.OutcomeActivated {
			current.Main = current.Active
		} else {
			candidate := mainCandidate
			current.Main = &candidate
		}
		if outcome == state.OutcomeRejected {
			current.LastError = rejectionDetail(mainCandidate, reason)
		}

		keep := make(map[string]bool, len(stagedCandidates))
		for _, candidate := range stagedCandidates {
			current.Stage(candidate, now)
			keep[candidate.Branch] = true
		}
		for branch := range current.Staged {
			if !keep[branch] {
				delete(current.Staged, branch)
			}
		}
		return nil
	})
	if err != nil {
		return w.Status(), err
	}

	report := updated.Report(w.store.Dir())
	w.prunePacks(report)
	return report, nil
}

// Rollback swaps the retained previous pack back into active. It refuses when
// no previous pack exists.
func (w *Worker) Rollback(ctx context.Context) (state.Report, error) {
	updated, err := w.store.WithLock(ctx, func(current *state.State) error {
		if _, ok := current.Rollback(w.now()); !ok {
			return errors.New("no previous pack is available for rollback")
		}
		current.MainOutcome = ""
		current.MainReason = ""
		current.LastError = ""
		return nil
	})
	if err != nil {
		return w.Status(), err
	}
	report := updated.Report(w.store.Dir())
	return report, nil
}

// Status reads the persisted status without touching Git.
func (w *Worker) Status() state.Report {
	loaded, err := w.store.Load()
	if err != nil {
		return state.Report{DataDir: w.store.Dir(), LastError: err.Error()}
	}
	return loaded.Report(w.store.Dir())
}

func (w *Worker) candidate(ctx context.Context, branch, commit string) state.Pack {
	candidate := state.Pack{Branch: branch, Commit: commit}
	directory := filepath.Join(w.store.PacksDir(), commit)
	candidate.Path = directory

	if err := w.materialize(ctx, commit, directory); err != nil {
		candidate.Valid = false
		candidate.Errors = []string{err.Error()}
		return candidate
	}

	manifestPath := filepath.Join(directory, filepath.FromSlash(w.manifestPath))
	info, err := manifest.Read(manifestPath)
	if err != nil {
		candidate.Valid = false
		candidate.Errors = []string{err.Error()}
		return candidate
	}
	candidate.Version = info.ContentVersion

	result := w.validator.Validate(ctx, directory, w.manifestPath)
	candidate.Valid = result.Valid
	candidate.Errors = append([]string(nil), result.Errors...)
	if !result.Valid && len(candidate.Errors) == 0 {
		candidate.Errors = []string{"content validation failed"}
	}
	return candidate
}

func (w *Worker) materialize(ctx context.Context, commit, directory string) error {
	manifestPath := filepath.Join(directory, filepath.FromSlash(w.manifestPath))
	if _, err := os.Stat(directory); err == nil {
		if _, manifestErr := os.Stat(manifestPath); manifestErr == nil {
			// The commit is immutable; only re-stamp provenance.
			return manifest.Stamp(manifestPath, commit)
		}
		if err := os.RemoveAll(directory); err != nil {
			return fmt.Errorf("remove incomplete pack: %w", err)
		}
	}

	if err := w.repo.Extract(ctx, commit, directory); err != nil {
		return err
	}
	if err := manifest.Stamp(manifestPath, commit); err != nil {
		_ = os.RemoveAll(directory)
		return err
	}
	return nil
}

func (w *Worker) recordPollError(pollErr error) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if _, err := w.store.WithLock(ctx, func(current *state.State) error {
		now := w.now()
		current.LastPollAt = &now
		current.LastError = pollErr.Error()
		return nil
	}); err != nil {
		w.logger.Error("record deploy poll error", "poll_error", pollErr, "error", err)
	}
}

func (w *Worker) prunePacks(report state.Report) {
	keep := map[string]bool{}
	for _, pack := range []*state.Pack{report.Active, report.Previous, report.Main} {
		if pack != nil && pack.Path != "" {
			keep[filepath.Clean(pack.Path)] = true
		}
	}
	for _, pack := range report.Staged {
		if pack.Path != "" {
			keep[filepath.Clean(pack.Path)] = true
		}
	}

	entries, err := os.ReadDir(w.store.PacksDir())
	if err != nil {
		return
	}
	cutoff := w.now().Add(-w.retention)
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		directory := filepath.Join(w.store.PacksDir(), entry.Name())
		if keep[filepath.Clean(directory)] {
			continue
		}
		info, err := entry.Info()
		if err != nil || info.ModTime().After(cutoff) {
			continue
		}
		if err := os.RemoveAll(directory); err != nil {
			w.logger.Warn("remove old pack", "path", directory, "error", err)
		}
	}
}

func (w *Worker) logReport(report state.Report) {
	active := "none"
	if report.Active != nil {
		active = report.Active.Version + "@" + shortCommit(report.Active.Commit)
	}
	previous := "none"
	if report.Previous != nil {
		previous = report.Previous.Version + "@" + shortCommit(report.Previous.Commit)
	}
	staged := make([]string, 0, len(report.Staged))
	for _, pack := range report.Staged {
		staged = append(staged, pack.Branch+"="+pack.Version)
	}
	sort.Strings(staged)

	w.logger.Info("data deploy poll complete",
		"active", active,
		"previous", previous,
		"staged", strings.Join(staged, ","),
		"main_outcome", report.MainOutcome,
		"sequence", report.Sequence,
	)
}

func rejectionDetail(candidate state.Pack, reason string) string {
	version := candidate.Version
	if version == "" {
		version = candidate.Commit
	}
	detail := fmt.Sprintf("main %s: %s", version, reason)
	if len(candidate.Errors) > 0 {
		detail += ": " + strings.Join(candidate.Errors, "; ")
	}
	return detail
}

func shortCommit(commit string) string {
	if len(commit) > 12 {
		return commit[:12]
	}
	return commit
}
