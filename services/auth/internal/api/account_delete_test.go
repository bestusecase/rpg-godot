package api_test

import (
	"net/http"
	"testing"
)

// Account deletion and administration are operator-only. The public auth API
// must never grow a self-service deletion or admin route; the only paths are
// `ops admin` commands on the host, guarded by an explicit owner grant, --yes,
// and an audit row. The game RPC surface is unchanged.
func TestNoSelfServiceDeletionOrAdminRoute(t *testing.T) {
	fixture := newFixture(t)
	for _, path := range []string{
		"/api/v1/account/delete",
		"/api/v1/account/delete-request",
		"/api/v1/account",
		"/api/v1/delete-account",
		"/api/v1/admin/grants",
		"/api/v1/admin/account/delete",
		"/api/v1/admin/audit",
		"/api/v1/game/admin",
	} {
		status, _, _ := fixture.post(t, path, map[string]any{"email": "player@example.com"}, nil)
		if status != http.StatusNotFound {
			t.Fatalf("POST %s = %d, want 404 (no self-service deletion route)", path, status)
		}
	}
}
