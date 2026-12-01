//go:build !windows

package ops_test

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/ops/internal/cli"
	"github.com/bestusecase/rpg-godot/services/ops/internal/status"
)

// TestOpsAgainstRealServices starts the real auth/portal service and the real
// Godot dedicated server through the ops control commands, then proves the
// status contract against their live state and the real SQLite database.
func TestOpsAgainstRealServices(t *testing.T) {
	if testing.Short() {
		t.Skip("integration test starts the real auth service and Godot server")
	}
	root := repoRoot(t)
	godot := findGodot(t)
	ensureImported(t, godot, root)
	work := t.TempDir()

	authBinary := buildBinary(t, filepath.Join(root, "services", "auth"), filepath.Join(work, "portal"), "./cmd/portal")
	deployBinary := buildBinary(t, filepath.Join(root, "services", "data-deploy"), filepath.Join(work, "data-deploy"), "./cmd/data-deploy")

	authPort := freePort(t)
	adminPort := freePort(t)
	authAddress := fmt.Sprintf("127.0.0.1:%d", authPort)
	adminAddress := fmt.Sprintf("127.0.0.1:%d", adminPort)
	dbPath := filepath.Join(work, "auth.db")
	deployDir := filepath.Join(work, "deploy")
	if err := os.MkdirAll(deployDir, 0o755); err != nil {
		t.Fatal(err)
	}
	writeDeployState(t, deployDir)

	configPath := filepath.Join(work, "ops.json")
	writeOpsConfig(t, configPath, opsConfig{
		authURL:      "http://" + authAddress,
		gameAdmin:    adminAddress,
		dbPath:       dbPath,
		deployDir:    deployDir,
		deployBinary: deployBinary,
		services: map[string]serviceConfig{
			"auth": {
				command: []string{
					authBinary, "-mode", "offline", "-addr", authAddress, "-db", dbPath,
				},
				pidFile: filepath.Join(work, "auth.pid"),
				logFile: filepath.Join(work, "auth.log"),
			},
			"server": {
				command: []string{
					godot, "--headless", "--path", root, "--",
					"--server", "--port=0", "--admin-port=" + fmt.Sprint(adminPort),
					"--server-id=ops-integration",
				},
				workdir: root,
				pidFile: filepath.Join(work, "server.pid"),
				logFile: filepath.Join(work, "server.log"),
			},
		},
	})

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	t.Cleanup(func() {
		_, _, _ = runCLI(context.Background(), "stop", "--force", "--config", configPath, "server")
		_, _, _ = runCLI(context.Background(), "stop", "--force", "--config", configPath, "auth")
	})

	if code, _, stderr := runCLI(ctx, "start", "--config", configPath, "auth"); code != 0 {
		t.Fatalf("start auth: exit %d: %s", code, stderr)
	}
	waitHTTP(t, "http://"+authAddress+"/health", 60*time.Second)

	if code, _, stderr := runCLI(ctx, "start", "--config", configPath, "server"); code != 0 {
		t.Fatalf("start server: exit %d: %s", code, stderr)
	}
	waitAdmin(t, adminAddress, 90*time.Second)

	// Healthy path: every surface is reachable and the real server reports a
	// known zero player count.
	report := runStatus(t, ctx, configPath, status.ExitOK)
	if !report.ConnectedPlayersKnown || report.ConnectedPlayers == nil {
		t.Fatal("connected player count must be known")
	}
	if *report.ConnectedPlayers != 0 {
		t.Fatalf("connected players = %d, want 0", *report.ConnectedPlayers)
	}
	if report.Auth.Status != "ok" {
		t.Fatalf("auth status = %q (%s)", report.Auth.Status, report.Auth.Error)
	}
	if report.GameServer.Status != "ok" {
		t.Fatalf("game status = %q (%s)", report.GameServer.Status, report.GameServer.Error)
	}
	if report.Database.Status != "ok" {
		t.Fatalf("database status = %q (%s)", report.Database.Status, report.Database.Error)
	}
	if report.Database.Schema.CurrentVersion == nil || report.Auth.Schema.LatestVersion == nil {
		t.Fatal("migration versions must be reported")
	}
	if *report.Database.Schema.CurrentVersion != *report.Auth.Schema.LatestVersion {
		t.Fatalf(
			"database schema %d != binary latest %d",
			*report.Database.Schema.CurrentVersion, *report.Auth.Schema.LatestVersion,
		)
	}
	if report.Migrations.Status != "ok" {
		t.Fatalf("migrations = %q", report.Migrations.Status)
	}
	if report.Autosave.Status != "ok" || report.Autosave.Character.Status != "idle" {
		t.Fatalf("autosave = %+v", report.Autosave)
	}
	if report.Content.Status != "ok" || report.Content.Source != "game_server" {
		t.Fatalf("content = %+v", report.Content)
	}
	if report.Deploy.Status != "ok" || report.Deploy.Active == nil {
		t.Fatalf("deploy = %+v", report.Deploy)
	}
	if report.Worker.Status != "ok" {
		t.Fatalf("worker = %+v", report.Worker)
	}
	if !report.Services["auth"].Running || !report.Services["server"].Running {
		t.Fatalf("services = %+v", report.Services)
	}

	// Fail closed: a bogus admin address yields nowhere to read the count.
	unknown := runStatusWithArgs(t, ctx,
		"status", "--config", configPath, "--json",
		"--game-admin", fmt.Sprintf("127.0.0.1:%d", freePort(t)),
	)
	if unknown.ExitCode != status.ExitUnknownPlayers {
		t.Fatalf("unknown-grid exit = %d, want %d", unknown.ExitCode, status.ExitUnknownPlayers)
	}
	if unknown.ConnectedPlayersKnown || unknown.ConnectedPlayers != nil {
		t.Fatalf("unknown count must be nil: %+v", unknown)
	}
	textCode, text, _ := runCLI(ctx, "status", "--config", configPath,
		"--game-admin", fmt.Sprintf("127.0.0.1:%d", freePort(t)))
	if textCode != status.ExitUnknownPlayers {
		t.Fatalf("text unknown exit = %d", textCode)
	}
	if !strings.Contains(text, "connected players: unknown (fail closed)") {
		t.Fatalf("text output did not fail closed:\n%s", text)
	}

	// Control: stop the real game server, observe the fail-closed status, then
	// start it again and confirm the count returns.
	if code, _, stderr := runCLI(ctx, "stop", "--config", configPath, "server"); code != 0 {
		t.Fatalf("stop server: exit %d: %s", code, stderr)
	}
	stopped := runStatus(t, ctx, configPath, status.ExitUnknownPlayers)
	if stopped.ConnectedPlayers != nil || stopped.ConnectedPlayersKnown {
		t.Fatalf("stopped server reported players: %+v", stopped.ConnectedPlayers)
	}
	if code, _, stderr := runCLI(ctx, "start", "--config", configPath, "server"); code != 0 {
		t.Fatalf("start server again: exit %d: %s", code, stderr)
	}
	waitAdmin(t, adminAddress, 90*time.Second)
	beforeRestart := runStatus(t, ctx, configPath, status.ExitOK)
	beforePID := *beforeRestart.GameServer.PID

	if code, _, stderr := runCLI(ctx, "restart", "--config", configPath, "server"); code != 0 {
		t.Fatalf("restart server: exit %d: %s", code, stderr)
	}
	waitAdmin(t, adminAddress, 90*time.Second)
	afterRestart := runStatus(t, ctx, configPath, status.ExitOK)
	if afterRestart.GameServer.PID == nil || *afterRestart.GameServer.PID == beforePID {
		t.Fatalf("restart did not replace the pid: before=%d after=%v",
			beforePID, afterRestart.GameServer.PID)
	}

	// Auth health is a real degraded-surface probe, not a player-count failure.
	if code, _, stderr := runCLI(ctx, "stop", "--config", configPath, "auth"); code != 0 {
		t.Fatalf("stop auth: exit %d: %s", code, stderr)
	}
	degraded := runStatus(t, ctx, configPath, status.ExitDegraded)
	if degraded.Auth.Status == "ok" {
		t.Fatalf("auth status = %q after stop", degraded.Auth.Status)
	}
	if !degraded.ConnectedPlayersKnown {
		t.Fatal("player count must still be known while auth is down")
	}
	if code, _, stderr := runCLI(ctx, "start", "--config", configPath, "auth"); code != 0 {
		t.Fatalf("restart auth: exit %d: %s", code, stderr)
	}
	waitHTTP(t, "http://"+authAddress+"/health", 60*time.Second)

	// Content rollback delegates to the real data-deploy binary and swaps the
	// documented state document.
	code, output, stderr := runCLI(ctx, "rollback", "content", "--config", configPath, "--json")
	if code != 0 {
		t.Fatalf("rollback content: exit %d: %s", code, stderr)
	}
	if !strings.Contains(output, "\"sequence\"") {
		t.Fatalf("rollback output is not a deploy report:\n%s", output)
	}
	state := readDeployStateFile(t, deployDir)
	if state.Active == nil || state.Active.Version != "1.8.0" {
		t.Fatalf("active after rollback = %+v", state.Active)
	}
	if state.Previous == nil || state.Previous.Version != "1.9.0" {
		t.Fatalf("previous after rollback = %+v", state.Previous)
	}
	afterRollback := runStatus(t, ctx, configPath, status.ExitOK)
	if afterRollback.Deploy.Active == nil || afterRollback.Deploy.Active.Version != "1.8.0" {
		t.Fatalf("deploy status after rollback = %+v", afterRollback.Deploy)
	}
}

type opsConfig struct {
	authURL      string
	gameAdmin    string
	dbPath       string
	deployDir    string
	deployBinary string
	services     map[string]serviceConfig
}

type serviceConfig struct {
	command []string
	workdir string
	pidFile string
	logFile string
}

func writeOpsConfig(t *testing.T, path string, values opsConfig) {
	t.Helper()
	services := map[string]any{}
	for name, service := range values.services {
		services[name] = map[string]any{
			"command":      service.command,
			"workdir":      service.workdir,
			"pid_file":     service.pidFile,
			"log_file":     service.logFile,
			"stop_timeout": "10s",
		}
	}
	document := map[string]any{
		"schema_version": 1,
		"status": map[string]any{
			"auth_url":             values.authURL,
			"game_admin":           values.gameAdmin,
			"database_path":        values.dbPath,
			"deploy_data_dir":      values.deployDir,
			"deploy_binary":        values.deployBinary,
			"worker_stale_after":   "5m",
			"autosave_stale_after": "45s",
		},
		"services": services,
	}
	raw, err := json.MarshalIndent(document, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		t.Fatal(err)
	}
}

func writeDeployState(t *testing.T, dir string) {
	t.Helper()
	now := time.Now().UTC().Format(time.RFC3339)
	document := fmt.Sprintf(`{
  "schema_version": 1,
  "sequence": 3,
  "active": {"branch":"main","version":"1.9.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","path":"%s","valid":true,"activated_at":"%s"},
  "previous": {"branch":"main","version":"1.8.0","commit":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","path":"%s","valid":true,"activated_at":"%s"},
  "staged": {"feat/next": {"branch":"feat/next","version":"2.0.0","commit":"cccccccccccccccccccccccccccccccccccccccc","path":"%s","valid":true,"staged_at":"%s"}},
  "main_outcome": "activated",
  "last_poll_at": "%s"
}`, dir, now, dir, now, dir, now, now)
	if err := os.WriteFile(filepath.Join(dir, "state.json"), []byte(document), 0o600); err != nil {
		t.Fatal(err)
	}
}

type deployStateFile struct {
	Sequence uint64 `json:"sequence"`
	Active   *struct {
		Version string `json:"version"`
	} `json:"active"`
	Previous *struct {
		Version string `json:"version"`
	} `json:"previous"`
}

func readDeployStateFile(t *testing.T, dir string) deployStateFile {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(dir, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	var state deployStateFile
	if err := json.Unmarshal(raw, &state); err != nil {
		t.Fatal(err)
	}
	return state
}

func runStatus(t *testing.T, ctx context.Context, configPath string, wantCode int) status.Report {
	t.Helper()
	report := runStatusWithArgs(t, ctx, "status", "--config", configPath, "--json")
	if report.ExitCode != wantCode {
		t.Fatalf("status exit = %d, want %d; errors=%v", report.ExitCode, wantCode, report.Errors)
	}
	return report
}

func runStatusWithArgs(t *testing.T, ctx context.Context, args ...string) status.Report {
	t.Helper()
	code, stdout, stderr := runCLI(ctx, args...)
	var report status.Report
	if err := json.Unmarshal([]byte(stdout), &report); err != nil {
		t.Fatalf("decode status JSON (exit %d): %v\nstdout:\n%s\nstderr:\n%s",
			code, err, stdout, stderr)
	}
	if report.ExitCode != code {
		t.Fatalf("report exit_code %d != process exit %d", report.ExitCode, code)
	}
	return report
}

func runCLI(ctx context.Context, args ...string) (int, string, string) {
	var stdout, stderr bytes.Buffer
	code := cli.Run(ctx, args, &stdout, &stderr)
	return code, stdout.String(), stderr.String()
}

func repoRoot(t *testing.T) string {
	t.Helper()
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	for {
		if _, err := os.Stat(filepath.Join(dir, "project.godot")); err == nil {
			return dir
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			t.Fatal("could not locate repository root (project.godot)")
		}
		dir = parent
	}
}

func findGodot(t *testing.T) string {
	t.Helper()
	candidates := []string{os.Getenv("GODOT_BIN"), "godot"}
	if home, err := os.UserHomeDir(); err == nil {
		candidates = append(candidates, filepath.Join(home, ".local", "bin", "godot"))
	}
	for _, candidate := range candidates {
		if strings.TrimSpace(candidate) == "" {
			continue
		}
		if path, err := exec.LookPath(candidate); err == nil {
			return path
		}
	}
	t.Skip("godot executable not found; set GODOT_BIN to run the real-server test")
	return ""
}

func ensureImported(t *testing.T, godot, root string) {
	t.Helper()
	cache := filepath.Join(root, ".godot", "global_script_class_cache.cfg")
	if _, err := os.Stat(cache); err == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Minute)
	defer cancel()
	command := exec.CommandContext(ctx, godot, "--headless", "--path", root, "--import")
	output, err := command.CombinedOutput()
	if err != nil {
		t.Fatalf("godot import: %v\n%s", err, output)
	}
}

func buildBinary(t *testing.T, dir, output, pkg string) string {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	defer cancel()
	command := exec.CommandContext(ctx, "go", "build", "-o", output, pkg)
	command.Dir = dir
	combined, err := command.CombinedOutput()
	if err != nil {
		t.Fatalf("build %s: %v\n%s", pkg, err, combined)
	}
	return output
}

func freePort(t *testing.T) int {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	return listener.Addr().(*net.TCPAddr).Port
}

func waitHTTP(t *testing.T, url string, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	client := &http.Client{Timeout: 2 * time.Second}
	for time.Now().Before(deadline) {
		response, err := client.Get(url)
		if err == nil {
			response.Body.Close()
			if response.StatusCode == http.StatusOK {
				return
			}
		}
		time.Sleep(200 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", url)
}

func waitAdmin(t *testing.T, address string, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		conn, err := net.DialTimeout("tcp", address, 500*time.Millisecond)
		if err == nil {
			_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
			_, _ = conn.Write([]byte("{\"command\":\"status\"}\n"))
			buffer := make([]byte, 64)
			_, _ = conn.Read(buffer)
			conn.Close()
			return
		}
		time.Sleep(200 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for game admin %s", address)
}
