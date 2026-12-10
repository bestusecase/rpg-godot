package deploy

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"github.com/bestusecase/rpg-godot/services/ops/internal/config"
	"github.com/bestusecase/rpg-godot/services/ops/internal/status"
)

type fakeRunner struct {
	mu      sync.Mutex
	calls   [][]string
	outputs map[string][]byte
	err     error
}

func (f *fakeRunner) Run(_ context.Context, name string, args ...string) ([]byte, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	call := append([]string{name}, args...)
	f.calls = append(f.calls, call)
	if output, ok := f.outputs[strings.Join(call, " ")]; ok {
		return output, f.err
	}
	return nil, f.err
}

func (f *fakeRunner) snapshotCalls() [][]string {
	f.mu.Lock()
	defer f.mu.Unlock()
	cloned := make([][]string, len(f.calls))
	for index, call := range f.calls {
		cloned[index] = append([]string(nil), call...)
	}
	return cloned
}

func TestSystemdSupervisorStopsAndStartsUnits(t *testing.T) {
	runner := &fakeRunner{}
	supervisor := NewSystemdSupervisor(runner, "rpg-godot-auth.service", "rpg-godot-server.service")
	if err := supervisor.Stop(context.Background(), RoleGame); err != nil {
		t.Fatal(err)
	}
	if err := supervisor.Start(context.Background(), RoleAuth); err != nil {
		t.Fatal(err)
	}
	calls := runner.snapshotCalls()
	want := [][]string{
		{"systemctl", "stop", "rpg-godot-server.service"},
		{"systemctl", "start", "rpg-godot-auth.service"},
	}
	if len(calls) != len(want) {
		t.Fatalf("calls = %v", calls)
	}
	for index := range want {
		if !equalStrings(calls[index], want[index]) {
			t.Fatalf("call %d = %v, want %v", index, calls[index], want[index])
		}
	}
}

func TestSystemdSupervisorRejectsMissingUnit(t *testing.T) {
	supervisor := NewSystemdSupervisor(&fakeRunner{}, "", "")
	if err := supervisor.Stop(context.Background(), RoleAuth); err == nil {
		t.Fatal("expected missing unit error")
	}
}

func TestCommandMigratorUsesNewAuthBinary(t *testing.T) {
	runner := &fakeRunner{}
	migrator := CommandMigrator{
		Runner: runner, AuthBinary: "/new/portal", DatabasePath: "/data/auth.db",
	}
	if err := migrator.Migrate(context.Background()); err != nil {
		t.Fatal(err)
	}
	calls := runner.snapshotCalls()
	want := []string{"/new/portal", "-migrate-only", "-db", "/data/auth.db"}
	if len(calls) != 1 || !equalStrings(calls[0], want) {
		t.Fatalf("calls = %v, want %v", calls, want)
	}

	runner.err = errors.New("migration failed")
	if err := migrator.Migrate(context.Background()); err == nil {
		t.Fatal("expected migration error")
	}
}

func TestStatusHealthReadsAuthAndAdminIdentity(t *testing.T) {
	auth := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		fmt.Fprint(writer, `{
  "status": "ok",
  "service": {"name": "auth-portal", "version": "0.2.0", "status": "ok"},
  "database": {"status": "ok"},
  "schema": {"status": "ok", "current_version": 8, "latest_version": 8}
}`)
	}))
	defer auth.Close()

	admin := startGameAdmin(t, map[string]any{
		"players":  0,
		"build":    "0.2.0",
		"protocol": 1,
		"content":  map[string]any{"status": "ok", "version": "1.9.0", "schema_version": 1},
	})

	checker := StatusHealth{Status: config.Status{
		AuthURL:         auth.URL,
		GameAdmin:       admin,
		AuthTimeout:     "1s",
		GameTimeout:     "1s",
		DatabaseTimeout: "1s",
	}}
	expect := Expectation{Build: "0.2.0", Protocol: 1, ContentVersion: "1.9.0"}
	if err := checker.Check(context.Background(), expect); err != nil {
		t.Fatalf("Check: %v", err)
	}
	if err := checker.Check(context.Background(), Expectation{Build: "0.3.0"}); err == nil {
		t.Fatal("wrong build passed the health check")
	}
}

func startGameAdmin(t *testing.T, payload map[string]any) string {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				if _, err := bufio.NewReader(conn).ReadString('\n'); err != nil {
					return
				}
				body := map[string]any{"ok": true, "command": "status", "status": payload}
				raw, _ := json.Marshal(body)
				fmt.Fprintf(conn, "RPG_GODOT_ADMIN %s\n", raw)
			}(conn)
		}
	}()
	t.Cleanup(func() {
		_ = listener.Close()
		<-done
	})
	return listener.Addr().String()
}

func TestExpectationVerifyBuildProtocolContent(t *testing.T) {
	protocol := 1
	game := status.GameReport{
		Build:    "0.2.0",
		Protocol: &protocol,
		Content:  status.ContentVersion{Status: "ok", Version: "1.9.0"},
	}
	expect := Expectation{Build: "0.2.0", Protocol: 1, ContentVersion: "1.9.0"}
	if err := expect.Verify(game); err != nil {
		t.Fatalf("Verify: %v", err)
	}

	if err := (Expectation{Build: "0.3.0"}).Verify(game); err == nil {
		t.Fatal("build mismatch accepted")
	}
	if err := (Expectation{Protocol: 2}).Verify(game); err == nil {
		t.Fatal("protocol mismatch accepted")
	}
	if err := (Expectation{ContentVersion: "2.0.0"}).Verify(game); err == nil {
		t.Fatal("content mismatch accepted")
	}
}
