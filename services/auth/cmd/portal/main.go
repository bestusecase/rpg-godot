// Command portal runs the auth/portal service.
//
// It owns the auth SQLite database, applies versioned migrations at startup,
// and exposes an HTTPS health endpoint. Account, token, session, and character
// HTTP operations land in later tickets (91-93); the schema and seams they need
// are already in place here.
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

	"github.com/bestusecase/rpg-godot/services/auth/internal/config"
	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
	"github.com/bestusecase/rpg-godot/services/auth/internal/health"
	"github.com/bestusecase/rpg-godot/services/auth/internal/portal"
)

var version = "dev"

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelInfo}))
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

	handler := health.NewHandler(db, health.Service{
		Name:    "auth-portal",
		Version: version,
	}, logger)

	mux := http.NewServeMux()
	mux.Handle("/health", handler)
	mux.Handle("/healthz", handler)

	server := portal.New(
		cfg.Address,
		cfg.TLSCertFile,
		cfg.TLSKeyFile,
		mux,
		cfg.ShutdownTimeout,
		logger,
	)

	logger.Info("auth portal starting",
		"mode", cfg.Mode,
		"address", cfg.Address,
		"database", cfg.DatabasePath,
		"schema_version", schemaVersion,
		"tls", cfg.TLSEnabled(),
	)

	if err := server.Run(ctx); err != nil {
		return err
	}

	logger.Info("auth portal stopped")
	return nil
}
