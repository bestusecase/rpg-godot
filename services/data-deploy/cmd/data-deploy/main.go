// Command data-deploy is the pull-only content deployment worker.
//
// It polls a Git repository, validates candidate content packs with the Godot
// CLI, activates newer main packs atomically, stages feature branches without
// activating them, and exposes status or rollback through the same data
// directory. It never runs an HTTP server and needs no deployment webhook.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/config"
	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/state"
	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/validate"
	"github.com/bestusecase/rpg-godot/services/data-deploy/internal/worker"
	"github.com/bestusecase/rpg-godot/services/observability/logging"
)

var version = "dev"

func main() {
	logger := logging.New("rpg-godot-deploy", os.Stderr, logging.LevelFromEnv())
	if err := run(os.Args[1:], os.Stdout, os.Stderr, logger); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return
		}
		logger.Error("data deploy worker failed", "error", err)
		os.Exit(1)
	}
}

func run(args []string, stdout, stderr io.Writer, logger *slog.Logger) error {
	command := "run"
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		command = args[0]
		args = args[1:]
	}

	flags := flag.NewFlagSet("data-deploy", flag.ContinueOnError)
	flags.SetOutput(stderr)

	var overrides config.Overrides
	flags.StringVar(&overrides.RepoURL, "repo", "", "Git repository to poll (env DATA_DEPLOY_REPO)")
	flags.StringVar(&overrides.DataDir, "data-dir", "", "state and pack directory (env DATA_DEPLOY_DATA_DIR; default data/data-deploy)")
	flags.StringVar(&overrides.MainBranch, "main-branch", "", "branch that may activate (env DATA_DEPLOY_MAIN_BRANCH; default main)")
	flags.StringVar(&overrides.StagePrefixes, "stage-prefix", "", "comma-separated feature branch prefixes (env DATA_DEPLOY_STAGE_PREFIXES; default feat/)")
	flags.StringVar(&overrides.PollInterval, "poll-interval", "", "poll interval (env DATA_DEPLOY_POLL_INTERVAL; default 30s)")
	flags.StringVar(&overrides.GodotBinary, "godot", "", "Godot executable (env DATA_DEPLOY_GODOT; default godot)")
	flags.StringVar(&overrides.ValidateTimeout, "validate-timeout", "", "per-step Godot timeout (env DATA_DEPLOY_VALIDATE_TIMEOUT; default 2m)")
	flags.StringVar(&overrides.ManifestPath, "manifest", "", "manifest path inside the repository (env DATA_DEPLOY_MANIFEST; default content/manifest.json)")
	once := flags.Bool("once", false, "run one poll instead of looping (run command)")
	jsonOutput := flags.Bool("json", false, "print machine-readable JSON")
	showVersion := flags.Bool("version", false, "print version and exit")

	if err := flags.Parse(args); err != nil {
		return err
	}
	if *showVersion {
		fmt.Fprintln(stdout, version)
		return nil
	}
	if flags.NArg() > 0 {
		if command != "run" || flags.NArg() > 1 {
			return fmt.Errorf("unexpected arguments: %s", strings.Join(flags.Args(), " "))
		}
		command = flags.Arg(0)
	}

	cfg, err := config.Load(overrides)
	if err != nil {
		return err
	}

	switch command {
	case "run", "poll":
		return runWorker(command, *once, *jsonOutput, cfg, stdout, logger)
	case "status":
		return showStatus(cfg.DataDir, *jsonOutput, stdout)
	case "rollback":
		return rollback(cfg.DataDir, *jsonOutput, stdout)
	case "help":
		flags.Usage()
		return nil
	default:
		return fmt.Errorf("unknown command %q (want run, poll, status, rollback, or help)", command)
	}
}

func runWorker(command string, once, jsonOutput bool, cfg config.Config, stdout io.Writer, logger *slog.Logger) error {
	if err := cfg.RequireRepo(); err != nil {
		return err
	}
	logger.Info("data_deploy_starting",
		"command", command,
		"data_dir", cfg.DataDir,
		"main_branch", cfg.MainBranch,
		"poll_interval", cfg.PollInterval.String(),
		"once", once,
	)

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	instance, err := worker.New(ctx, worker.Options{
		RepoURL:       cfg.RepoURL,
		DataDir:       cfg.DataDir,
		MainBranch:    cfg.MainBranch,
		StagePrefixes: cfg.StagePrefixes,
		ManifestPath:  cfg.ManifestPath,
		Validator: validate.GodotValidator{
			Binary:  cfg.GodotBinary,
			Timeout: cfg.ValidateTimeout,
		},
		Logger: logger,
	})
	if err != nil {
		return err
	}

	if command == "poll" || once {
		report, err := instance.Poll(ctx)
		if err != nil {
			return err
		}
		return printReport(stdout, report, jsonOutput)
	}
	return instance.Run(ctx, cfg.PollInterval)
}

func showStatus(dataDir string, jsonOutput bool, stdout io.Writer) error {
	store, err := state.Open(dataDir)
	if err != nil {
		return err
	}
	loaded, err := store.Load()
	if err != nil {
		return err
	}
	return printReport(stdout, loaded.Report(store.Dir()), jsonOutput)
}

func rollback(dataDir string, jsonOutput bool, stdout io.Writer) error {
	store, err := state.Open(dataDir)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	updated, err := store.WithLock(ctx, func(current *state.State) error {
		if _, ok := current.Rollback(time.Now()); !ok {
			return errors.New("no previous pack is available for rollback")
		}
		current.MainOutcome = ""
		current.MainReason = ""
		current.LastError = ""
		return nil
	})
	if err != nil {
		return err
	}
	return printReport(stdout, updated.Report(store.Dir()), jsonOutput)
}

func printReport(writer io.Writer, report state.Report, jsonOutput bool) error {
	if jsonOutput {
		encoder := json.NewEncoder(writer)
		encoder.SetIndent("", "  ")
		return encoder.Encode(report)
	}

	fmt.Fprintf(writer, "data dir: %s\n", report.DataDir)
	fmt.Fprintf(writer, "sequence: %d\n", report.Sequence)
	printPack(writer, "active", report.Active)
	printPack(writer, "previous", report.Previous)
	printPack(writer, "main", report.Main)
	if report.MainOutcome != "" {
		fmt.Fprintf(writer, "main outcome: %s", report.MainOutcome)
		if report.MainReason != "" {
			fmt.Fprintf(writer, " (%s)", report.MainReason)
		}
		fmt.Fprintln(writer)
	}
	if len(report.Staged) == 0 {
		fmt.Fprintln(writer, "staged: none")
	} else {
		fmt.Fprintln(writer, "staged:")
		for _, pack := range report.Staged {
			fmt.Fprintf(writer, "  %s: %s commit %s valid=%t\n",
				pack.Branch, pack.Version, shortCommit(pack.Commit), pack.Valid)
			if len(pack.Errors) > 0 {
				fmt.Fprintf(writer, "    errors: %s\n", strings.Join(pack.Errors, "; "))
			}
		}
	}
	if report.LastPollAt != nil {
		fmt.Fprintf(writer, "last poll: %s\n", report.LastPollAt.Format(time.RFC3339))
	}
	if report.LastError != "" {
		fmt.Fprintf(writer, "last error: %s\n", report.LastError)
	}
	return nil
}

func printPack(writer io.Writer, label string, pack *state.Pack) {
	if pack == nil {
		fmt.Fprintf(writer, "%s: none\n", label)
		return
	}
	fmt.Fprintf(writer, "%s: %s commit %s\n", label, pack.Version, shortCommit(pack.Commit))
	if pack.Path != "" {
		fmt.Fprintf(writer, "  path: %s\n", pack.Path)
	}
	if pack.ActivatedAt != nil {
		fmt.Fprintf(writer, "  activated: %s\n", pack.ActivatedAt.Format(time.RFC3339))
	}
	if !pack.Valid && len(pack.Errors) > 0 {
		fmt.Fprintf(writer, "  errors: %s\n", strings.Join(pack.Errors, "; "))
	}
}

func shortCommit(commit string) string {
	if len(commit) > 12 {
		return commit[:12]
	}
	if commit == "" {
		return "unknown"
	}
	return commit
}
