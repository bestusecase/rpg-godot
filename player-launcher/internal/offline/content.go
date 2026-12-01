package offline

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"

	"github.com/bestusecase/rpg-godot/services/data-deploy/deploy"
)

// contentPoller is the owned lifecycle of the offline content worker. The
// launcher only needs to stop it when the client exits; polling, validation,
// activation, and hot-reload pointers belong to the shared deploy package.
type contentPoller interface {
	Close() error
}

// contentWorker owns one in-process data-deploy worker.
type contentWorker struct {
	cancel    context.CancelFunc
	done      chan struct{}
	closeOnce sync.Once
}

// discoverContentRepo resolves the repository from the game checkout's origin
// remote. A packaged install without a Git checkout can still set
// RPG_GODOT_CONTENT_REPO or --offline-content-repo explicitly.
func discoverContentRepo(gameDir string) string {
	gameDir = strings.TrimSpace(gameDir)
	if gameDir == "" {
		return ""
	}
	output, err := exec.Command("git", "-C", gameDir, "config", "--get", "remote.origin.url").Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(output))
}

// withDiscoveredContentRepo returns a copy with ContentRepo resolved from the
// game checkout when the caller did not configure one.
func (c Config) withDiscoveredContentRepo() Config {
	if strings.TrimSpace(c.ContentRepo) == "" {
		c.ContentRepo = discoverContentRepo(c.GameDir)
	}
	return c
}

// contentOptions maps the offline launcher configuration onto the shared
// worker. The data directory is the directory that owns state.json, so the
// local server and the worker always agree on one offline-only pointer.
func contentOptions(cfg Config) deploy.Options {
	log := cfg.Log
	if log == nil {
		log = io.Discard
	}
	logger := slog.New(slog.NewTextHandler(log, &slog.HandlerOptions{Level: slog.LevelInfo}))
	return deploy.Options{
		RepoURL:         strings.TrimSpace(cfg.ContentRepo),
		DataDir:         filepath.Dir(cfg.ContentStatePath),
		MainBranch:      cfg.ContentMainBranch,
		StagePrefixes:   cfg.ContentStagePrefixes,
		ManifestPath:    deploy.DefaultManifestPath,
		GodotBinary:     cfg.GodotBinary,
		ValidateTimeout: cfg.ContentValidateTimeout,
		PollInterval:    cfg.ContentPollInterval,
		Logger:          logger,
		Validator:       cfg.contentValidator,
	}
}

// startContentWorker launches the shared worker in the background. It never
// blocks local gameplay: a missing git executable, an unreachable mirror, or
// a slow clone only logs a failure while checked-in content and any previously
// activated pack keep working.
func startContentWorker(ctx context.Context, options deploy.Options, log io.Writer) contentPoller {
	if strings.TrimSpace(options.RepoURL) == "" {
		logContent(log, "offline content: polling disabled (no repository configured)")
		return nil
	}

	workerContext, cancel := context.WithCancel(ctx)
	worker := &contentWorker{cancel: cancel, done: make(chan struct{})}
	go func() {
		defer close(worker.done)
		service, err := deploy.Start(workerContext, options)
		if err != nil {
			if workerContext.Err() == nil {
				logContent(log, "offline content: worker unavailable: %v", err)
			}
			return
		}
		logContent(log, "offline content: polling %s into %s every %s",
			options.RepoURL, service.DataDir(), options.PollInterval)
		if err := service.Run(workerContext); err != nil && workerContext.Err() == nil {
			logContent(log, "offline content: worker stopped: %v", err)
		}
	}()
	return worker
}

// Close stops the worker and waits for its in-flight Git or Godot child to
// exit. It is idempotent and safe on a nil receiver.
func (w *contentWorker) Close() error {
	if w == nil {
		return nil
	}
	w.closeOnce.Do(func() {
		w.cancel()
		<-w.done
	})
	return nil
}

func (c Config) startContent(ctx context.Context) contentPoller {
	starter := c.contentStarter
	if starter == nil {
		starter = startContentWorker
	}
	return starter(ctx, contentOptions(c), c.Log)
}

func logContent(writer io.Writer, format string, arguments ...any) {
	if writer == nil {
		return
	}
	_, _ = fmt.Fprintf(writer, format+"\n", arguments...)
}
