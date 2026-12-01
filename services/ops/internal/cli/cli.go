// Package cli is the ops command-line surface.
package cli

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"strings"

	"github.com/bestusecase/rpg-godot/services/ops/internal/config"
	"github.com/bestusecase/rpg-godot/services/ops/internal/control"
	"github.com/bestusecase/rpg-godot/services/ops/internal/status"
)

// Run executes one command and returns the process exit code. It never calls
// os.Exit so tests can drive the real argument parser and output renderers.
func Run(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	command := "status"
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		command = args[0]
		args = args[1:]
	}

	flags := flag.NewFlagSet("ops", flag.ContinueOnError)
	flags.SetOutput(stderr)

	var (
		configPath    = flags.String("config", "", "ops JSON config (env "+config.EnvConfig+")")
		jsonOutput    = flags.Bool("json", false, "print machine-readable JSON")
		authURL       = flags.String("auth-url", "", "auth base URL (env "+config.EnvAuthURL+")")
		gameAdmin     = flags.String("game-admin", "", "game admin loopback address (env "+config.EnvGameAdmin+")")
		databasePath  = flags.String("db", "", "auth SQLite path (env "+config.EnvDatabasePath+")")
		deployDir     = flags.String("deploy-data-dir", "", "data-deploy data directory (env "+config.EnvDeployDataDir+")")
		deployBinary  = flags.String("deploy-binary", "", "data-deploy executable (env "+config.EnvDeployBinary+")")
		workerStale   = flags.String("worker-stale-after", "", "data-deploy poll freshness budget")
		autosaveStale = flags.String("autosave-stale-after", "", "character autosave freshness budget")
		force         = flags.Bool("force", false, "force-kill a service that ignores graceful stop")
		showVersion   = flags.Bool("version", false, "print version and exit")
	)
	flags.Usage = func() { writeUsage(stderr) }

	// Go's flag package stops at the first positional argument. Operators
	// naturally write `ops start auth --config ops.json`, so split flags from
	// positionals first and let flags appear on either side of the service or
	// rollback target.
	flagArgs, positional := splitArgs(args, map[string]bool{
		"json": true, "force": true, "version": true, "h": true, "help": true,
	})
	if err := flags.Parse(flagArgs); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return status.ExitOK
		}
		return status.ExitUsage
	}
	if *showVersion || command == "version" {
		fmt.Fprintln(stdout, Version)
		return status.ExitOK
	}
	if command == "help" {
		writeUsage(stdout)
		return status.ExitOK
	}

	overrides := config.Overrides{Status: config.Status{
		AuthURL:            *authURL,
		GameAdmin:          *gameAdmin,
		DatabasePath:       *databasePath,
		DeployDataDir:      *deployDir,
		DeployBinary:       *deployBinary,
		WorkerStaleAfter:   *workerStale,
		AutosaveStaleAfter: *autosaveStale,
	}}
	cfg, err := config.Load(*configPath, overrides)
	if err != nil {
		fmt.Fprintf(stderr, "ops: %v\n", err)
		return status.ExitUsage
	}

	switch command {
	case "status":
		if len(positional) != 0 {
			fmt.Fprintf(stderr, "ops status: unexpected argument %q\n", positional[0])
			return status.ExitUsage
		}
		report, code := status.Collect(ctx, status.Options{
			Status:   cfg.Status,
			Services: cfg.Services,
		})
		if *jsonOutput {
			if err := writeJSON(stdout, report); err != nil {
				fmt.Fprintf(stderr, "ops: encode status: %v\n", err)
				return status.ExitUsage
			}
		} else {
			status.WriteText(stdout, report)
		}
		return code
	case "start", "stop", "restart":
		if len(positional) != 1 {
			fmt.Fprintf(stderr, "ops %s: exactly one service name is required\n", command)
			return status.ExitUsage
		}
		return runControl(ctx, command, positional[0], cfg, *force, *jsonOutput, stdout, stderr)
	case "rollback":
		if len(positional) > 1 {
			fmt.Fprintf(stderr, "ops rollback: unexpected argument %q\n", positional[1])
			return status.ExitUsage
		}
		if len(positional) == 1 && positional[0] != "content" {
			fmt.Fprintf(stderr, "ops rollback: unknown target %q (want content)\n", positional[0])
			return status.ExitUsage
		}
		output, err := control.RollbackContent(
			ctx, cfg.Status.DeployDataDir, cfg.Status.DeployBinary, *jsonOutput,
		)
		if err != nil {
			fmt.Fprintf(stderr, "ops rollback: %v\n", err)
			return status.ExitControlFailed
		}
		_, _ = stdout.Write(output)
		return status.ExitOK
	default:
		fmt.Fprintf(stderr, "ops: unknown command %q\n\n", command)
		writeUsage(stderr)
		return status.ExitUsage
	}
}

// Version is replaced by -ldflags at release time.
var Version = "dev"

func runControl(
	ctx context.Context,
	action, name string,
	cfg config.Config,
	force, jsonOutput bool,
	stdout, stderr io.Writer,
) int {
	if len(cfg.Services) == 0 {
		fmt.Fprintln(stderr, "ops: no services configured; pass --config with a services map")
		return status.ExitUsage
	}
	manager := control.New(cfg.Services)

	var (
		result control.Result
		err    error
	)
	switch action {
	case "start":
		result, err = manager.Start(ctx, name)
	case "stop":
		result, err = manager.Stop(ctx, name, force)
	case "restart":
		result, err = manager.Restart(ctx, name, force)
	}
	if err != nil {
		fmt.Fprintf(stderr, "ops %s %s: %v\n", action, name, err)
		return status.ExitControlFailed
	}

	if jsonOutput {
		if err := writeJSON(stdout, result); err != nil {
			fmt.Fprintf(stderr, "ops: encode result: %v\n", err)
			return status.ExitUsage
		}
		return status.ExitOK
	}
	switch {
	case result.AlreadyRunning:
		fmt.Fprintf(stdout, "%s: already running (pid %d)\n", name, deref(result.PID))
	case result.AlreadyStopped:
		fmt.Fprintf(stdout, "%s: already stopped\n", name)
	default:
		state := "stopped"
		if result.Running {
			state = "running"
		}
		fmt.Fprintf(stdout, "%s: %s %s (pid %d)\n", name, action, state, deref(result.PID))
		if result.Forced {
			fmt.Fprintln(stdout, "  forced kill was required")
		}
	}
	return status.ExitOK
}

func deref(value *int) int {
	if value == nil {
		return 0
	}
	return *value
}

func writeJSON(writer io.Writer, value any) error {
	encoder := json.NewEncoder(writer)
	encoder.SetIndent("", "  ")
	return encoder.Encode(value)
}

// splitArgs separates flags from positionals so a service name or rollback
// target can appear before or after its flags. boolFlags names flags that do
// not consume the next argument.
func splitArgs(args []string, boolFlags map[string]bool) ([]string, []string) {
	flags := make([]string, 0, len(args))
	positional := make([]string, 0, len(args))
	for index := 0; index < len(args); index++ {
		argument := args[index]
		if argument == "--" {
			positional = append(positional, args[index+1:]...)
			break
		}
		if !strings.HasPrefix(argument, "-") || argument == "-" {
			positional = append(positional, argument)
			continue
		}
		flags = append(flags, argument)
		name := strings.TrimLeft(argument, "-")
		if strings.Contains(name, "=") || boolFlags[name] {
			continue
		}
		if index+1 < len(args) {
			index++
			flags = append(flags, args[index])
		}
	}
	return flags, positional
}

func writeUsage(writer io.Writer) {
	fmt.Fprint(writer, `Usage: ops [command] [flags]

Commands:
  status                 Probe auth, game server, database, and deploy state
  start <service>        Start a locally supervised service
  stop <service>         Stop a locally supervised service (--force to kill)
  restart <service>      Stop then start a service
  rollback [content]     Ask data-deploy to restore the previous pack
  help                   Print this help
  version                Print the build version

Status flags:
  --config <path>              ops JSON config (services and defaults)
  --json                       machine-readable JSON
  --auth-url <url>             auth base URL (default http://127.0.0.1:8081)
  --game-admin <host:port>     game loopback admin socket (default 127.0.0.1:9101)
  --db <path>                  auth SQLite path (read-only probe)
  --deploy-data-dir <path>     data-deploy state directory
  --deploy-binary <path>       data-deploy executable for rollback
  --worker-stale-after <dur>   data-deploy poll freshness budget (default 2m)
  --autosave-stale-after <dur> character autosave freshness budget (default 45s)

Exit codes:
  0  healthy
  1  degraded surface but the connected-player count is known
  2  connected-player count unknown/unavailable (fail closed)
  3  usage or configuration error
  4  service-control command failed
`)
}
