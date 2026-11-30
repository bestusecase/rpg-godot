// Package portal runs the auth/portal HTTPS server with graceful shutdown.
package portal

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"time"
)

// Server owns the HTTP server lifecycle.
type Server struct {
	server          *http.Server
	certFile        string
	keyFile         string
	shutdownTimeout time.Duration
	logger          *slog.Logger
}

// New builds a server. A non-empty certFile/keyFile pair enables direct TLS;
// callers are responsible for validating that pairing (see config.Load).
// Online mode normally runs plaintext on loopback behind Caddy, which
// terminates public TLS.
func New(
	addr string,
	certFile string,
	keyFile string,
	handler http.Handler,
	shutdownTimeout time.Duration,
	logger *slog.Logger,
) *Server {
	if shutdownTimeout <= 0 {
		shutdownTimeout = 10 * time.Second
	}
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}

	return &Server{
		server: &http.Server{
			Addr:              addr,
			Handler:           handler,
			ReadHeaderTimeout: 5 * time.Second,
			ReadTimeout:       15 * time.Second,
			WriteTimeout:      15 * time.Second,
			IdleTimeout:       60 * time.Second,
			TLSConfig: &tls.Config{
				MinVersion: tls.VersionTLS12,
			},
		},
		certFile:        certFile,
		keyFile:         keyFile,
		shutdownTimeout: shutdownTimeout,
		logger:          logger,
	}
}

// Run serves until ctx is canceled or the listener fails. Cancellation drains
// in-flight requests before Run returns.
func (s *Server) Run(ctx context.Context) error {
	serveErr := make(chan error, 1)
	go func() {
		var err error
		if s.certFile != "" && s.keyFile != "" {
			err = s.server.ListenAndServeTLS(s.certFile, s.keyFile)
		} else {
			err = s.server.ListenAndServe()
		}
		serveErr <- err
	}()

	select {
	case err := <-serveErr:
		return normalizeServeError(err)
	case <-ctx.Done():
		s.logger.Info("shutting down auth portal")
		shutdownCtx, cancel := context.WithTimeout(context.Background(), s.shutdownTimeout)
		defer cancel()

		if err := s.server.Shutdown(shutdownCtx); err != nil {
			_ = s.server.Close()
			return fmt.Errorf("graceful shutdown: %w", err)
		}

		return normalizeServeError(<-serveErr)
	}
}

func normalizeServeError(err error) error {
	if err == nil || errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}
