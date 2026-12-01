// Package deploy exposes the pull-only data-deploy worker as an in-process
// library.
//
// The `data-deploy` command and the offline player launcher both run this same
// Service. The CLI points it at the VPS world; the launcher points it at the
// offline data directory. Polling, Git mirroring, Godot validation, monotonic
// activation, staging, rejection, rollback, and locking are therefore one code
// path with different configuration rather than two implementations.
package deploy

import (
	"context"
	"errors"
	"log/slog"
	"path/filepath"
	"time"

	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/state"
	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/validate"
	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/worker"
)

const (
	// DefaultMainBranch is the only branch a poll may activate.
	DefaultMainBranch = "main"
	// DefaultManifestPath is the manifest inside the repository.
	DefaultManifestPath = "content/manifest.json"
	// DefaultPollInterval matches the VPS worker's initial cadence.
	DefaultPollInterval = 30 * time.Second
	// DefaultValidateTimeout bounds each Godot validation step.
	DefaultValidateTimeout = 2 * time.Minute
	// DefaultFeaturePrefixes is the feature branches that are staged only.
	DefaultFeaturePrefixes = "feat/"
)

// Validator validates one extracted candidate project. It is the seam used by
// tests and embedders; production callers leave Options.Validator nil, which
// builds the same Godot CLI validator the VPS worker uses.
type Validator interface {
	Validate(ctx context.Context, projectDir, manifestRel string) (valid bool, errors []string)
}

// ValidatorFunc adapts a function to Validator.
type ValidatorFunc func(ctx context.Context, projectDir, manifestRel string) (bool, []string)

// Validate calls the wrapped function.
func (f ValidatorFunc) Validate(ctx context.Context, projectDir, manifestRel string) (bool, []string) {
	return f(ctx, projectDir, manifestRel)
}

// Options configures one worker pointed at one data directory.
type Options struct {
	// RepoURL is the Git repository to mirror and poll. It may be a local path.
	RepoURL string
	// DataDir owns repo.git, state.json, and the immutable packs.
	DataDir string
	// MainBranch is the only branch that may become active.
	MainBranch string
	// StagePrefixes lists feature branch prefixes that are staged but never
	// activated.
	StagePrefixes []string
	// ManifestPath is the content manifest inside the repository.
	ManifestPath string
	// GodotBinary runs the import and validator when Validator is nil.
	GodotBinary string
	// ValidateTimeout bounds each Godot step.
	ValidateTimeout time.Duration
	// PollInterval is the delay between polls in Run; it does not affect Poll.
	PollInterval time.Duration
	// Logger receives poll results and failures. Nil uses slog's default.
	Logger *slog.Logger
	// Validator overrides the Godot validator. Nil uses the Godot CLI.
	Validator Validator
}

// Service polls one repository into one data directory.
type Service struct {
	worker   *worker.Worker
	interval time.Duration
}

// Status is the public, read-only summary of the worker's state document.
// The JSON on disk remains the authoritative contract; this is a convenience
// for in-process callers that must not import the internal state package.
type Status struct {
	DataDir       string
	Sequence      uint64
	ActiveVersion string
	ActiveCommit  string
	ActivePath    string
	MainOutcome   string
	LastError     string
}

// Start prepares the state directory and Git mirror. It performs no poll and
// does not validate anything yet; call Poll or Run for that.
func Start(ctx context.Context, options Options) (*Service, error) {
	if options.RepoURL == "" {
		return nil, errors.New("repository URL is required")
	}
	if options.DataDir == "" {
		return nil, errors.New("data directory is required")
	}
	options = withDefaults(options)

	validator := resolveValidator(options)
	logger := options.Logger
	if logger == nil {
		logger = slog.Default()
	}

	instance, err := worker.New(ctx, worker.Options{
		RepoURL:       options.RepoURL,
		DataDir:       options.DataDir,
		MainBranch:    options.MainBranch,
		StagePrefixes: options.StagePrefixes,
		ManifestPath:  options.ManifestPath,
		Validator:     validator,
		Logger:        logger,
	})
	if err != nil {
		return nil, err
	}
	return &Service{worker: instance, interval: options.PollInterval}, nil
}

// Poll fetches and validates every candidate, then applies one locked state
// transition. Invalid or older main candidates leave the active pack unchanged.
func (s *Service) Poll(ctx context.Context) (Status, error) {
	report, err := s.worker.Poll(ctx)
	return statusOf(report), err
}

// Run polls immediately and then on every interval until ctx is cancelled.
func (s *Service) Run(ctx context.Context) error {
	return s.worker.Run(ctx, s.interval)
}

// Status reads the persisted status without touching Git.
func (s *Service) Status() Status {
	return statusOf(s.worker.Status())
}

// DataDir is the absolute data directory owned by this worker.
func (s *Service) DataDir() string {
	return s.worker.DataDir()
}

// StatePath is the state.json the game server follows with --content-state.
func (s *Service) StatePath() string {
	return filepath.Join(s.worker.DataDir(), "state.json")
}

func withDefaults(options Options) Options {
	if options.MainBranch == "" {
		options.MainBranch = DefaultMainBranch
	}
	if options.ManifestPath == "" {
		options.ManifestPath = DefaultManifestPath
	}
	if len(options.StagePrefixes) == 0 {
		options.StagePrefixes = []string{DefaultFeaturePrefixes}
	}
	if options.PollInterval <= 0 {
		options.PollInterval = DefaultPollInterval
	}
	if options.ValidateTimeout <= 0 {
		options.ValidateTimeout = DefaultValidateTimeout
	}
	return options
}

func resolveValidator(options Options) validate.Validator {
	if options.Validator != nil {
		return validatorAdapter{inner: options.Validator}
	}
	return validate.GodotValidator{
		Binary:  options.GodotBinary,
		Timeout: options.ValidateTimeout,
	}
}

type validatorAdapter struct {
	inner Validator
}

func (a validatorAdapter) Validate(ctx context.Context, projectDir, manifestRel string) validate.Result {
	valid, errors := a.inner.Validate(ctx, projectDir, manifestRel)
	return validate.Result{Valid: valid, Errors: errors}
}

func statusOf(report state.Report) Status {
	status := Status{
		DataDir:     report.DataDir,
		Sequence:    report.Sequence,
		MainOutcome: string(report.MainOutcome),
		LastError:   report.LastError,
	}
	if report.Active != nil {
		status.ActiveVersion = report.Active.Version
		status.ActiveCommit = report.Active.Commit
		status.ActivePath = report.Active.Path
	}
	return status
}
