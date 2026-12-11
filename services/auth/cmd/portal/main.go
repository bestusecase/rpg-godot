// Command portal runs the auth/portal service.
//
// It owns the auth SQLite database, applies versioned migrations at startup,
// exposes an HTTPS health endpoint, and serves registration, verification,
// resend, password reset, login, logout, session validation, game handoff
// token, and living-character roster operations.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"

	"github.com/bestusecase/rpg-godot/services/auth/internal/account"
	"github.com/bestusecase/rpg-godot/services/auth/internal/alerts"
	"github.com/bestusecase/rpg-godot/services/auth/internal/api"
	"github.com/bestusecase/rpg-godot/services/auth/internal/character"
	"github.com/bestusecase/rpg-godot/services/auth/internal/clock"
	"github.com/bestusecase/rpg-godot/services/auth/internal/config"
	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
	"github.com/bestusecase/rpg-godot/services/auth/internal/email"
	"github.com/bestusecase/rpg-godot/services/auth/internal/gamesession"
	"github.com/bestusecase/rpg-godot/services/auth/internal/health"
	"github.com/bestusecase/rpg-godot/services/auth/internal/password"
	"github.com/bestusecase/rpg-godot/services/auth/internal/portal"
	"github.com/bestusecase/rpg-godot/services/auth/internal/releases"
	"github.com/bestusecase/rpg-godot/services/auth/internal/townstate"
	"github.com/bestusecase/rpg-godot/services/observability/logging"
)

var version = "dev"

func main() {
	logger := logging.New("rpg-godot-auth", os.Stderr, logging.LevelFromEnv())
	if err := run(os.Args[1:], logger); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return
		}
		logger.Error("auth portal failed", "error", err)
		os.Exit(1)
	}
}

func run(args []string, logger *slog.Logger) error {
	flags := flag.NewFlagSet("portal", flag.ContinueOnError)
	flags.SetOutput(os.Stderr)

	var (
		mode        = flags.String("mode", "", "online or offline (env AUTH_MODE; default offline)")
		address     = flags.String("addr", "", "listen address (env AUTH_ADDR)")
		dbPath      = flags.String("db", "", "SQLite path (env AUTH_DB_PATH)")
		tlsCert     = flags.String("tls-cert", "", "TLS certificate file (env AUTH_TLS_CERT_FILE)")
		tlsKey      = flags.String("tls-key", "", "TLS key file (env AUTH_TLS_KEY_FILE)")
		joinCode    = flags.String("join-code", "", "private registration join code (env AUTH_JOIN_CODE; required online)")
		releaseDir  = flags.String("release-dir", "", "directory of signed release assets to serve (env AUTH_RELEASE_DIR)")
		publicURL   = flags.String("public-url", "", "public portal base URL for verification links (env AUTH_PUBLIC_URL)")
		migrateOnly = flags.Bool("migrate-only", false, "apply pending migrations and exit (code deploy)")
		showVersion = flags.Bool("version", false, "print version and exit")
	)

	if err := flags.Parse(args); err != nil {
		return err
	}
	if *showVersion {
		fmt.Println(version)
		return nil
	}

	cfg, err := config.Load(config.Overrides{
		Mode:         *mode,
		Address:      *address,
		DatabasePath: *dbPath,
		TLSCertFile:  *tlsCert,
		TLSKeyFile:   *tlsKey,
		JoinCode:     *joinCode,
		ReleaseDir:   *releaseDir,
		PublicURL:    *publicURL,
		DatabaseOnly: *migrateOnly,
	})
	if err != nil {
		return err
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	db, err := database.Open(ctx, cfg.DatabasePath)
	if err != nil {
		return err
	}
	defer func() {
		if err := db.Close(); err != nil {
			logger.Warn("close database", "error", err)
		}
	}()

	schemaVersion, err := db.Migrate(ctx)
	if err != nil {
		return fmt.Errorf("migrate database: %w", err)
	}
	if *migrateOnly {
		// The code-deploy orchestrator migrates the stopped deployment before
		// starting the new build. Nothing else is opened and no listener binds.
		fmt.Printf("schema_version=%d\n", schemaVersion)
		return nil
	}

	healthHandler := health.NewHandler(db, health.Service{
		Name:    "auth-portal",
		Version: version,
	}, logger)

	mailer, err := email.FromEnv()
	if err != nil {
		return fmt.Errorf("configure email transport: %w", err)
	}
	alertManager, err := alerts.NewFromEnv(mailer, logger)
	if err != nil {
		return fmt.Errorf("configure alerting: %w", err)
	}

	// The email transport is a deployment choice; until one is configured,
	// registration still succeeds and reports delayed delivery so the launcher
	// can offer resend instead of losing the account. Operational alerts use
	// the same provider but a separate recipient/state configuration.
	accounts, err := account.New(account.Options{
		DB:              db,
		Mail:            mailer,
		Clock:           clock.Real{},
		Hasher:          password.New(),
		Logger:          logger,
		JoinCode:        cfg.JoinCode,
		RequireJoinCode: cfg.RequireJoinCode(),
		PublicURL:       cfg.PublicURL,
	})
	if err != nil {
		return fmt.Errorf("configure account service: %w", err)
	}
	characters, err := character.New(character.Options{
		DB:     db,
		Clock:  clock.Real{},
		Logger: logger,
	})
	if err != nil {
		return fmt.Errorf("configure character service: %w", err)
	}
	games, err := gamesession.New(gamesession.Options{
		DB:     db,
		Clock:  clock.Real{},
		Logger: logger,
	})
	if err != nil {
		return fmt.Errorf("configure game session service: %w", err)
	}
	towns, err := townstate.New(townstate.Options{
		DB:    db,
		Clock: clock.Real{},
	})
	if err != nil {
		return fmt.Errorf("configure town state service: %w", err)
	}
	accountAPI := api.New(accounts, characters, games, towns, clock.Real{}, logger, alertManager)

	mux := http.NewServeMux()
	mux.Handle("/health", healthHandler)
	mux.Handle("/healthz", healthHandler)
	mux.Handle("/health/ready", healthHandler)
	mux.Handle("/health/live", health.NewLivenessHandler(health.Service{
		Name:    "auth-portal",
		Version: version,
	}))
	mux.Handle("/api/v1/", accountAPI)
	mux.Handle("/verify", api.VerifyPage(accounts, logger))

	if cfg.ReleaseDir != "" {
		releaseHandler, err := releases.New(cfg.ReleaseDir, logger)
		if err != nil {
			return fmt.Errorf("configure release serving: %w", err)
		}
		mux.Handle(releases.URLPrefix, releaseHandler)
	}

	server := portal.New(
		cfg.Address,
		cfg.TLSCertFile,
		cfg.TLSKeyFile,
		alertManager.RecoverPanics(mux, logger),
		cfg.ShutdownTimeout,
		logger,
	)

	logger.Info("auth portal starting",
		"mode", cfg.Mode,
		"address", cfg.Address,
		"database", cfg.DatabasePath,
		"schema_version", schemaVersion,
		"tls", cfg.TLSEnabled(),
		"registration_gated", cfg.RequireJoinCode(),
		"release_dir", cfg.ReleaseDir,
		"structured_logs", true,
	)

	if err := server.Run(ctx); err != nil {
		return err
	}

	logger.Info("auth portal stopped")
	return nil
}
