package health_test

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"

	"github.com/bestusecase/rpg-godot/services/auth/internal/database"
	"github.com/bestusecase/rpg-godot/services/auth/internal/health"
)

func migratedDB(t *testing.T) *database.DB {
	t.Helper()

	db, err := database.Open(context.Background(), filepath.Join(t.TempDir(), "auth.db"))
	if err != nil {
		t.Fatalf("Open() error = %v", err)
	}
	t.Cleanup(func() {
		_ = db.Close()
	})
	if _, err := db.Migrate(context.Background()); err != nil {
		t.Fatalf("Migrate() error = %v", err)
	}
	return db
}

func getHealth(t *testing.T, handler http.Handler) (*http.Response, health.Response) {
	t.Helper()

	server := httptest.NewTLSServer(handler)
	t.Cleanup(server.Close)

	response, err := server.Client().Get(server.URL + "/health")
	if err != nil {
		t.Fatalf("GET /health: %v", err)
	}
	t.Cleanup(func() {
		_ = response.Body.Close()
	})

	var body health.Response
	if err := json.NewDecoder(response.Body).Decode(&body); err != nil {
		t.Fatalf("decode health response: %v", err)
	}
	return response, body
}

func TestHealthOverHTTPSReportsServiceDatabaseAndSchema(t *testing.T) {
	db := migratedDB(t)
	handler := health.NewHandler(db, health.Service{
		Name:    "auth-portal",
		Version: "test-version",
	}, nil)

	response, body := getHealth(t, handler)

	if response.StatusCode != http.StatusOK {
		t.Fatalf("status = %d, want %d", response.StatusCode, http.StatusOK)
	}
	if response.TLS == nil {
		t.Fatal("health response was not served over TLS")
	}
	if got := response.Header.Get("Cache-Control"); got != "no-store" {
		t.Fatalf("Cache-Control = %q, want no-store", got)
	}

	if body.Status != "ok" {
		t.Errorf("overall status = %q, want ok", body.Status)
	}
	if body.Liveness != "ok" {
		t.Errorf("liveness = %q, want ok", body.Liveness)
	}
	if body.Readiness.Status != "ok" {
		t.Errorf("readiness = %q, want ok", body.Readiness.Status)
	}
	for _, check := range []string{"service", "database", "schema"} {
		if body.Readiness.Checks[check] != "ok" {
			t.Errorf("readiness check %s = %q, want ok", check, body.Readiness.Checks[check])
		}
	}
	if body.Service.Name != "auth-portal" || body.Service.Version != "test-version" || body.Service.Status != "ok" {
		t.Errorf("service = %+v", body.Service)
	}
	if body.Database.Status != "ok" {
		t.Errorf("database status = %q, want ok", body.Database.Status)
	}
	if body.Schema.Status != "ok" {
		t.Errorf("schema status = %q, want ok", body.Schema.Status)
	}
	if body.Schema.CurrentVersion != database.LatestVersion() {
		t.Errorf("current schema version = %d, want %d", body.Schema.CurrentVersion, database.LatestVersion())
	}
	if body.Schema.LatestVersion != database.LatestVersion() {
		t.Errorf("latest schema version = %d, want %d", body.Schema.LatestVersion, database.LatestVersion())
	}
}

func TestHealthReportsUnavailableDatabase(t *testing.T) {
	db := migratedDB(t)
	handler := health.NewHandler(db, health.Service{Name: "auth-portal", Version: "test"}, nil)

	if err := db.Close(); err != nil {
		t.Fatalf("close database: %v", err)
	}

	response, body := getHealth(t, handler)

	if response.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("status = %d, want %d", response.StatusCode, http.StatusServiceUnavailable)
	}
	if body.Status != "degraded" {
		t.Errorf("overall status = %q, want degraded", body.Status)
	}
	if body.Readiness.Status != "degraded" {
		t.Errorf("readiness = %q, want degraded", body.Readiness.Status)
	}
	if body.Readiness.Checks["database"] != "error" {
		t.Errorf("database readiness = %q, want error", body.Readiness.Checks["database"])
	}
	if body.Database.Status != "error" {
		t.Errorf("database status = %q, want error", body.Database.Status)
	}
	if body.Schema.Status != "unavailable" {
		t.Errorf("schema status = %q, want unavailable", body.Schema.Status)
	}
}

func TestHealthReportsSchemaBehind(t *testing.T) {
	db := migratedDB(t)
	handler := health.NewHandler(db, health.Service{Name: "auth-portal", Version: "test"}, nil)

	if _, err := db.ExecContext(context.Background(),
		`DELETE FROM schema_migrations WHERE version = ?`, database.LatestVersion(),
	); err != nil {
		t.Fatalf("simulate older schema: %v", err)
	}

	response, body := getHealth(t, handler)

	if response.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("status = %d, want %d", response.StatusCode, http.StatusServiceUnavailable)
	}
	if body.Status != "degraded" {
		t.Errorf("overall status = %q, want degraded", body.Status)
	}
	if body.Database.Status != "ok" {
		t.Errorf("database status = %q, want ok", body.Database.Status)
	}
	if body.Schema.Status != "behind" {
		t.Errorf("schema status = %q, want behind", body.Schema.Status)
	}
	if body.Schema.CurrentVersion >= body.Schema.LatestVersion {
		t.Errorf("schema versions current=%d latest=%d, want current < latest", body.Schema.CurrentVersion, body.Schema.LatestVersion)
	}
}

func TestHealthReportsSchemaGap(t *testing.T) {
	db := migratedDB(t)
	handler := health.NewHandler(db, health.Service{Name: "auth-portal", Version: "test"}, nil)

	if _, err := db.ExecContext(context.Background(),
		`DELETE FROM schema_migrations WHERE version = 2`,
	); err != nil {
		t.Fatalf("simulate schema gap: %v", err)
	}

	response, body := getHealth(t, handler)

	if response.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("status = %d, want %d", response.StatusCode, http.StatusServiceUnavailable)
	}
	if body.Schema.Status != "unavailable" {
		t.Errorf("schema status = %q, want unavailable", body.Schema.Status)
	}
}

func TestHealthRejectsOtherMethods(t *testing.T) {
	db := migratedDB(t)
	handler := health.NewHandler(db, health.Service{Name: "auth-portal", Version: "test"}, nil)

	server := httptest.NewTLSServer(handler)
	t.Cleanup(server.Close)

	request, err := http.NewRequest(http.MethodPost, server.URL+"/health", nil)
	if err != nil {
		t.Fatalf("build request: %v", err)
	}
	response, err := server.Client().Do(request)
	if err != nil {
		t.Fatalf("POST /health: %v", err)
	}
	defer response.Body.Close()

	if response.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("status = %d, want %d", response.StatusCode, http.StatusMethodNotAllowed)
	}
	if got := response.Header.Get("Allow"); got != "GET, HEAD" {
		t.Fatalf("Allow = %q", got)
	}
}

func TestLivenessDoesNotTouchTheDatabase(t *testing.T) {
	store := &closedStore{}
	handler := health.NewLivenessHandler(health.Service{Name: "auth-portal", Version: "test"})
	server := httptest.NewTLSServer(handler)
	t.Cleanup(server.Close)

	response, err := server.Client().Get(server.URL + "/health/live")
	if err != nil {
		t.Fatalf("GET /health/live: %v", err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		t.Fatalf("status = %d, want 200", response.StatusCode)
	}
	var body health.LivenessResponse
	if err := json.NewDecoder(response.Body).Decode(&body); err != nil {
		t.Fatal(err)
	}
	if body.Liveness != "ok" || body.Status != "ok" {
		t.Fatalf("body = %+v", body)
	}
	if store.pinged {
		t.Fatal("liveness handler touched the database")
	}
}

type closedStore struct {
	pinged bool
}

func (s *closedStore) Ping(context.Context) error {
	s.pinged = true
	return context.Canceled
}

func (s *closedStore) SchemaStatus(context.Context) (int, int, error) {
	return 0, 0, context.Canceled
}
