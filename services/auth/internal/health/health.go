// Package health exposes the public auth/portal health endpoint.
//
// The response is intentionally small and contains no paths, driver errors, or
// account data. Operators get enough to distinguish a dead service, a dead
// database, and a schema that is behind (or ahead of) the binary.
package health

import (
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
)

const (
	statusOK          = "ok"
	statusDegraded    = "degraded"
	statusError       = "error"
	statusUnavailable = "unavailable"
	statusBehind      = "behind"
	statusAhead       = "ahead"
)

// Store is the persistence surface the health check needs.
type Store interface {
	Ping(ctx context.Context) error
	SchemaStatus(ctx context.Context) (current, latest int, err error)
}

// Service identifies the running binary.
type Service struct {
	Name    string
	Version string
}

// Response is the public JSON body.
type Response struct {
	Status    string          `json:"status"`
	Liveness  string          `json:"liveness"`
	Readiness ReadinessStatus `json:"readiness"`
	Service   ServiceStatus   `json:"service"`
	Database  DatabaseStatus  `json:"database"`
	Schema    SchemaStatus    `json:"schema"`
}

// ReadinessStatus is the fail-closed dependency verdict. Liveness only says
// the process is serving; readiness says every dependency needed to accept
// work is healthy.
type ReadinessStatus struct {
	Status string            `json:"status"`
	Checks map[string]string `json:"checks"`
}

// ServiceStatus reports whether the process is serving requests.
type ServiceStatus struct {
	Name    string `json:"name"`
	Version string `json:"version"`
	Status  string `json:"status"`
}

// DatabaseStatus reports whether SQLite answers a ping.
type DatabaseStatus struct {
	Status string `json:"status"`
}

// SchemaStatus reports the applied and embedded migration versions.
type SchemaStatus struct {
	Status         string `json:"status"`
	CurrentVersion int    `json:"current_version"`
	LatestVersion  int    `json:"latest_version"`
}

type handler struct {
	store   Store
	service Service
	logger  *slog.Logger
}

// NewHandler returns a handler suitable for GET /health and GET /healthz.
func NewHandler(store Store, service Service, logger *slog.Logger) http.Handler {
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}
	return &handler{store: store, service: service, logger: logger}
}

func (h *handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		writeJSON(w, http.StatusMethodNotAllowed, Response{
			Status:   statusDegraded,
			Liveness: statusOK,
			Readiness: ReadinessStatus{
				Status: statusUnavailable,
				Checks: map[string]string{"method": statusUnavailable},
			},
			Service:  ServiceStatus{Name: h.service.Name, Version: h.service.Version, Status: statusOK},
			Database: DatabaseStatus{Status: statusUnavailable},
			Schema:   SchemaStatus{Status: statusUnavailable},
		})
		return
	}

	response := Response{
		Status:   statusOK,
		Liveness: statusOK,
		Readiness: ReadinessStatus{
			Status: statusOK,
			Checks: map[string]string{
				"service":  statusOK,
				"database": statusOK,
				"schema":   statusOK,
			},
		},
		Service: ServiceStatus{
			Name:    h.service.Name,
			Version: h.service.Version,
			Status:  statusOK,
		},
		Database: DatabaseStatus{Status: statusOK},
		Schema:   SchemaStatus{Status: statusOK},
	}

	if err := h.store.Ping(r.Context()); err != nil {
		h.logger.Warn("health database ping failed", "error", err)
		response.Status = statusDegraded
		response.Database.Status = statusError
		response.Schema.Status = statusUnavailable
		response.Readiness.Status = statusDegraded
		response.Readiness.Checks["database"] = statusError
		response.Readiness.Checks["schema"] = statusUnavailable
		writeJSON(w, http.StatusServiceUnavailable, response)
		return
	}

	current, latest, err := h.store.SchemaStatus(r.Context())
	response.Schema.CurrentVersion = current
	response.Schema.LatestVersion = latest

	switch {
	case err != nil:
		h.logger.Warn("health schema check failed", "error", err)
		response.Status = statusDegraded
		response.Schema.Status = statusUnavailable
		response.Readiness.Status = statusDegraded
		response.Readiness.Checks["schema"] = statusUnavailable
	case current < latest:
		response.Status = statusDegraded
		response.Schema.Status = statusBehind
		response.Readiness.Status = statusDegraded
		response.Readiness.Checks["schema"] = statusBehind
	case current > latest:
		response.Status = statusDegraded
		response.Schema.Status = statusAhead
		response.Readiness.Status = statusDegraded
		response.Readiness.Checks["schema"] = statusAhead
	}

	if response.Status != statusOK {
		writeJSON(w, http.StatusServiceUnavailable, response)
		return
	}

	writeJSON(w, http.StatusOK, response)
}

// LivenessResponse never touches the database. A process that can serve this
// response is alive even when its readiness probe is failing closed.
type LivenessResponse struct {
	Status   string        `json:"status"`
	Liveness string        `json:"liveness"`
	Service  ServiceStatus `json:"service"`
}

// NewLivenessHandler returns GET /health/live.
func NewLivenessHandler(service Service) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			w.Header().Set("Allow", "GET, HEAD")
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		writeJSONValue(w, http.StatusOK, LivenessResponse{
			Status:   statusOK,
			Liveness: statusOK,
			Service: ServiceStatus{
				Name:    service.Name,
				Version: service.Version,
				Status:  statusOK,
			},
		})
	})
}

func writeJSON(w http.ResponseWriter, status int, body Response) {
	writeJSONValue(w, status, body)
}

func writeJSONValue(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}
