package deploytest

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func loadUnit(t *testing.T, name string) *Unit {
	t.Helper()
	unit, err := LoadUnit(repoFile(t, "deploy", "systemd", name))
	if err != nil {
		t.Fatalf("load %s: %v", name, err)
	}
	return unit
}

func TestEveryServiceStartsAtBootAndRestarts(t *testing.T) {
	for _, name := range []string{
		"rpg-godot-auth.service",
		"rpg-godot-server.service",
		"rpg-godot-deploy.service",
	} {
		t.Run(name, func(t *testing.T) {
			unit := loadUnit(t, name)

			if !unit.HasDirective("Unit", "After", "network-online.target") {
				t.Error("service must start after network-online.target")
			}
			if !unit.HasDirective("Unit", "Wants", "network-online.target") {
				t.Error("service must pull in network-online.target")
			}
			if !unit.HasDirective("Install", "WantedBy", "multi-user.target") {
				t.Error("service must be enabled at boot")
			}
			if unit.Value("Service", "Type") != "simple" {
				t.Errorf("Type = %q, want simple", unit.Value("Service", "Type"))
			}
			restart := unit.Value("Service", "Restart")
			if restart != "on-failure" && restart != "always" {
				t.Errorf("Restart = %q, want on-failure or always", restart)
			}
			if d := unit.RestartSec(); d <= 0 || d > 60*time.Second {
				t.Errorf("RestartSec = %v, want (0, 60s]", d)
			}
			burst := unit.StartLimitBurst()
			if burst < 2 || burst > 10 {
				t.Errorf("StartLimitBurst = %d, want 2..10", burst)
			}
			if d := unit.StartLimitInterval(); d <= 0 || d > 5*time.Minute {
				t.Errorf("StartLimitIntervalSec = %v, want (0, 5m]", d)
			}
			if unit.Value("Service", "StandardOutput") != "journal" ||
				unit.Value("Service", "StandardError") != "journal" {
				t.Error("both stdout and stderr must go to journald")
			}
			if unit.Value("Service", "SyslogIdentifier") == "" {
				t.Error("journald identifier must be set")
			}
			if unit.Value("Service", "TimeoutStopSec") == "" {
				t.Error("a graceful stop timeout is required")
			}
		})
	}
}

func TestServicesRunUnprivilegedAndHardened(t *testing.T) {
	cases := map[string]string{
		"rpg-godot-auth.service":   "rpg-godot",
		"rpg-godot-server.service": "rpg-godot",
		"rpg-godot-deploy.service": "rpg-godot-client",
	}
	for name, wantUser := range cases {
		t.Run(name, func(t *testing.T) {
			unit := loadUnit(t, name)
			user := unit.Value("Service", "User")
			if user == "" || user == "root" {
				t.Fatalf("User = %q, want an unprivileged account", user)
			}
			if user != wantUser {
				t.Errorf("User = %q, want %q", user, wantUser)
			}
			if unit.Value("Service", "Group") == "" {
				t.Error("Group must be explicit")
			}
			if unit.Value("Service", "NoNewPrivileges") != "yes" {
				t.Error("NoNewPrivileges=yes is required")
			}
			if unit.Value("Service", "PrivateTmp") != "yes" {
				t.Error("PrivateTmp=yes is required")
			}
			if unit.Value("Service", "ProtectSystem") != "strict" {
				t.Error("ProtectSystem=strict is required")
			}
			if unit.Value("Service", "ProtectHome") != "yes" {
				t.Error("ProtectHome=yes is required")
			}
			if !strings.Contains(unit.Value("Service", "RestrictAddressFamilies"), "AF_UNIX") {
				t.Error("network syscall surface should be restricted")
			}
			if unit.Value("Service", "EnvironmentFile") == "" {
				t.Error("a runtime env file is required")
			}
		})
	}
}

func TestGameServerBindsLoopbackOnly(t *testing.T) {
	unit := loadUnit(t, "rpg-godot-server.service")
	execStart := unit.Value("Service", "ExecStart")

	for _, want := range []string{
		"--server",
		"--bind=127.0.0.1",
		"--admin-bind=127.0.0.1",
		"--port=${RPG_GODOT_PORT}",
		"--admin-port=${RPG_GODOT_ADMIN_PORT}",
		"--auth-url=${RPG_GODOT_AUTH_URL}",
		"--require-auth",
		"--content-state=${RPG_GODOT_CONTENT_STATE}",
	} {
		if !strings.Contains(execStart, want) {
			t.Errorf("ExecStart is missing %q:\n%s", want, execStart)
		}
	}
	if strings.Contains(execStart, "--bind=0.0.0.0") {
		t.Error("game server must not bind a public address")
	}
	if strings.Contains(execStart, "--path") {
		t.Error("the exported server embeds its PCK and must not be given --path")
	}
	if !strings.Contains(execStart, "/usr/bin/stdbuf -oL -eL") {
		t.Error("server output should be line-buffered so journal events appear immediately")
	}
	if !unit.HasDirective("Unit", "After", "rpg-godot-auth.service") {
		t.Error("game server must wait for the auth service")
	}
	if unit.Value("Service", "StateDirectory") != "rpg-godot-server" {
		t.Error("game server needs its own writable HOME/cache state directory")
	}
	if !strings.Contains(unit.Value("Service", "ReadWritePaths"), "/srv/rpg-godot/.godot") {
		t.Error("only the Godot import cache should be writable in the checkout")
	}
}

func TestAuthBindsLoopbackOnly(t *testing.T) {
	unit := loadUnit(t, "rpg-godot-auth.service")
	execStart := unit.Value("Service", "ExecStart")
	if !strings.Contains(execStart, "-addr ${AUTH_ADDR}") {
		t.Fatalf("ExecStart must take the listen address from the env file: %s", execStart)
	}

	env := loadEnv(t, "auth.env.example")
	if got := env["AUTH_ADDR"]; got != "127.0.0.1:8081" {
		t.Errorf("AUTH_ADDR = %q, want 127.0.0.1:8081", got)
	}
	if got := env["AUTH_MODE"]; got != "online" {
		t.Errorf("AUTH_MODE = %q, want online", got)
	}
	if got := env["AUTH_JOIN_CODE"]; !strings.Contains(got, "REPLACE") {
		t.Errorf("AUTH_JOIN_CODE must stay a placeholder, got %q", got)
	}
	if _, ok := env["AUTH_TLS_CERT_FILE"]; !ok {
		t.Error("TLS env pair should be documented as a commented option")
	}
}

func TestDeployWorkerHasNoPublicListenerOrWebhook(t *testing.T) {
	unit := loadUnit(t, "rpg-godot-deploy.service")
	execStart := unit.Value("Service", "ExecStart")
	for _, forbidden := range []string{"--listen", "--http", "--webhook", "--addr", "--bind"} {
		if strings.Contains(execStart, forbidden) {
			t.Errorf("data-deploy must not expose %q: %s", forbidden, execStart)
		}
	}
	if !strings.Contains(execStart, " run ") {
		t.Errorf("worker must run the poll loop: %s", execStart)
	}
	// The build user writes the pack directory; the runtime user only reads it.
	if unit.Value("Service", "StateDirectory") != "rpg-deploy" {
		t.Error("worker must own its StateDirectory")
	}
	env := loadEnv(t, "deploy.env.example")
	if _, ok := env["DATA_DEPLOY_DATA_DIR"]; !ok {
		t.Error("DATA_DEPLOY_DATA_DIR must be configured")
	}
}

func TestHealthcheckTimerCallsOps(t *testing.T) {
	service := loadUnit(t, "rpg-godot-healthcheck.service")
	if service.Value("Service", "Type") != "oneshot" {
		t.Errorf("healthcheck Type = %q, want oneshot", service.Value("Service", "Type"))
	}
	if !strings.Contains(service.Value("Service", "ExecStart"), "/usr/local/bin/rpg-godot-healthcheck") {
		t.Error("healthcheck must run the ops wrapper")
	}
	if service.Value("Service", "EnvironmentFile") == "" {
		t.Error("healthcheck needs the ops env file")
	}

	timer := loadUnit(t, "rpg-godot-healthcheck.timer")
	if timer.Value("Timer", "Unit") != "rpg-godot-healthcheck.service" {
		t.Errorf("timer Unit = %q", timer.Value("Timer", "Unit"))
	}
	if timer.Value("Timer", "OnBootSec") == "" || timer.Value("Timer", "OnUnitActiveSec") == "" {
		t.Error("timer must run after boot and then periodically")
	}
	if !timer.HasDirective("Install", "WantedBy", "timers.target") {
		t.Error("timer must be enabled")
	}
}

func TestHealthcheckWrapperFailsClosed(t *testing.T) {
	script := repoFile(t, "deploy", "bin", "rpg-godot-healthcheck")
	raw, err := os.ReadFile(script)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), "--notify") {
		t.Error("healthcheck wrapper must enable deduplicated alerting")
	}
	config := filepath.Join(t.TempDir(), "ops.json")
	if err := os.WriteFile(config, []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}

	run := func(t *testing.T, body string) int {
		t.Helper()
		dir := t.TempDir()
		ops := filepath.Join(dir, "ops")
		if err := os.WriteFile(ops, []byte("#!/bin/sh\n"+body+"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		cmd := exec.Command("sh", script)
		cmd.Env = append(os.Environ(),
			"RPG_OPS_CONFIG="+config,
			"RPG_OPS_BINARY="+ops,
		)
		output, err := cmd.CombinedOutput()
		if err == nil {
			return 0
		}
		exit, ok := err.(*exec.ExitError)
		if !ok {
			t.Fatalf("run healthcheck: %v: %s", err, output)
		}
		return exit.ExitCode()
	}

	if code := run(t, "echo healthy; exit 0"); code != 0 {
		t.Errorf("healthy ops exit = %d, want 0", code)
	}
	if code := run(t, "echo degraded; exit 2"); code != 2 {
		t.Errorf("unknown-player exit = %d, want 2 (fail closed)", code)
	}

	cmd := exec.Command("sh", script)
	cmd.Env = append(os.Environ(),
		"RPG_OPS_CONFIG="+filepath.Join(t.TempDir(), "missing.json"),
		"RPG_OPS_BINARY=/bin/true",
	)
	if err := cmd.Run(); err == nil {
		t.Error("missing config must fail")
	} else if exit, ok := err.(*exec.ExitError); !ok || exit.ExitCode() != 3 {
		t.Errorf("missing config exit = %v, want 3", err)
	}
}

func TestServicesRaiseDedupedEmailOnFailure(t *testing.T) {
	for _, name := range []string{
		"rpg-godot-auth.service",
		"rpg-godot-server.service",
		"rpg-godot-deploy.service",
	} {
		t.Run(name, func(t *testing.T) {
			unit := loadUnit(t, name)
			if got := unit.Value("Unit", "OnFailure"); got != "rpg-godot-alert@%N.service" {
				t.Fatalf("OnFailure = %q, want rpg-godot-alert@%%N.service", got)
			}
		})
	}

	template := loadUnit(t, "rpg-godot-alert@.service")
	if template.Value("Service", "Type") != "oneshot" {
		t.Errorf("alert Type = %q, want oneshot", template.Value("Service", "Type"))
	}
	execStart := template.Value("Service", "ExecStart")
	if !strings.Contains(execStart, "ops alert crash %i") {
		t.Errorf("alert ExecStart = %q", execStart)
	}
	joined := strings.Join(template.Values("Service", "EnvironmentFile"), " ")
	for _, want := range []string{"ops.env", "alert.env"} {
		if !strings.Contains(joined, want) {
			t.Errorf("alert unit must load %s", want)
		}
	}
	if template.Value("Service", "User") != "rpg-godot" {
		t.Errorf("alert User = %q, want rpg-godot", template.Value("Service", "User"))
	}
}

func TestAlertEnvIsSecretCarrier(t *testing.T) {
	env := loadEnv(t, "alert.env.example")
	if env["RPG_ALERT_EMAIL"] == "" || !strings.Contains(env["RPG_ALERT_EMAIL"], "REPLACE") {
		t.Error("alert recipient must stay a placeholder")
	}
	if env["RPG_ALERT_STATE_FILE"] == "" {
		t.Error("alert state file must be configured for crash-loop dedupe")
	}
	if env["RPG_SMTP_PASSWORD"] == "" || !strings.Contains(env["RPG_SMTP_PASSWORD"], "REPLACE") {
		t.Error("SMTP password must stay a placeholder")
	}
}

func TestBackupTimerRunsDaily(t *testing.T) {
	service := loadUnit(t, "rpg-godot-backup.service")
	if service.Value("Service", "Type") != "oneshot" {
		t.Errorf("backup Type = %q, want oneshot", service.Value("Service", "Type"))
	}
	if !strings.Contains(service.Value("Service", "ExecStart"), "/usr/local/bin/ops backup") {
		t.Error("backup must run the ops backup command")
	}
	if !strings.Contains(service.Value("Service", "ExecStart"), "--json") {
		t.Error("backup should emit the machine-readable report to journald")
	}
	if service.Value("Service", "User") != "rpg-godot" {
		t.Errorf("backup User = %q, want rpg-godot", service.Value("Service", "User"))
	}
	if !strings.Contains(service.Value("Service", "ReadWritePaths"), "/var/lib/rpg-godot") {
		t.Error("backup needs write access to its staging directory")
	}
	envFiles := service.Values("Service", "EnvironmentFile")
	joined := strings.Join(envFiles, " ")
	if !strings.Contains(joined, "/etc/rpg-godot/backup.env") {
		t.Error("backup must load the secret carrier env file")
	}

	timer := loadUnit(t, "rpg-godot-backup.timer")
	if timer.Value("Timer", "Unit") != "rpg-godot-backup.service" {
		t.Errorf("timer Unit = %q", timer.Value("Timer", "Unit"))
	}
	if timer.Value("Timer", "OnCalendar") != "daily" {
		t.Errorf("OnCalendar = %q, want daily", timer.Value("Timer", "OnCalendar"))
	}
	if timer.Value("Timer", "Persistent") != "true" {
		t.Error("backup timer must be persistent across downtime")
	}
	if !timer.HasDirective("Install", "WantedBy", "timers.target") {
		t.Error("backup timer must be enabled")
	}
}

func TestBackupEnvIsSecretCarrier(t *testing.T) {
	env := loadEnv(t, "backup.env.example")
	if env["RPG_BACKUP_KEY_FILE"] == "" {
		t.Error("backup.env.example must document a key file")
	}
	if _, ok := env["RPG_BACKUP_KEY"]; ok {
		t.Error("backup.env.example must not ship an inline key value")
	}
}

func TestOpsConfigMatchesSystemdSupervision(t *testing.T) {
	raw, err := os.ReadFile(repoFile(t, "deploy", "ops", "ops.json.example"))
	if err != nil {
		t.Fatal(err)
	}
	var document map[string]any
	if err := json.Unmarshal(raw, &document); err != nil {
		t.Fatalf("parse ops.json.example: %v", err)
	}
	// systemd owns these processes and writes no PID files. A services map
	// would make the health timer report a false degradation.
	if _, ok := document["services"]; ok {
		t.Error("deployed ops.json must omit the PID-file services map")
	}
	status, ok := document["status"].(map[string]any)
	if !ok {
		t.Fatal("ops.json.example is missing status")
	}
	for _, key := range []string{"auth_url", "game_admin", "database_path", "deploy_data_dir"} {
		if status[key] == nil || status[key] == "" {
			t.Errorf("status.%s must be configured", key)
		}
	}
	deployment, ok := document["deployment"].(map[string]any)
	if !ok {
		t.Fatal("ops.json.example is missing deployment")
	}
	backup, ok := deployment["backup"].(map[string]any)
	if !ok {
		t.Fatal("ops.json.example is missing deployment.backup")
	}
	if retention, _ := backup["retention_days"].(float64); retention != 30 {
		t.Errorf("backup retention_days = %v, want 30", backup["retention_days"])
	}
	if backup["key_file"] == nil || backup["key_file"] == "" {
		t.Error("backup key_file must be configured")
	}
	if destination, _ := backup["destination"].(string); destination != "s3" {
		t.Errorf("backup destination = %q, want s3 for the deployed config", destination)
	}
}

func TestInstallScriptSyntax(t *testing.T) {
	for _, rel := range [][]string{
		{"deploy", "install.sh"},
		{"deploy", "bin", "rpg-godot-healthcheck"},
	} {
		path := repoFile(t, rel...)
		if output, err := exec.Command("sh", "-n", path).CombinedOutput(); err != nil {
			t.Errorf("sh -n %s: %v: %s", path, err, output)
		}
	}
}

// fakeSupervisor implements the subset of systemd restart policy the units
// rely on. It lets the tests prove the parsed values have the intended effect
// without launching real processes.
type fakeSupervisor struct {
	unit         *Unit
	starts       int
	failures     []time.Duration
	failed       bool
	lastStart    time.Duration
	restartDelay time.Duration
}

func newFakeSupervisor(unit *Unit) *fakeSupervisor {
	return &fakeSupervisor{unit: unit, restartDelay: unit.RestartSec()}
}

// crash records a process exit at time t and reports whether the supervisor
// starts it again.
func (s *fakeSupervisor) crash(t time.Duration, failed bool) bool {
	if s.failed {
		return false
	}
	s.starts++
	if !failed {
		// Restart=on-failure does not restart a clean exit.
		return false
	}
	interval := s.unit.StartLimitInterval()
	burst := s.unit.StartLimitBurst()
	cutoff := t - interval
	kept := s.failures[:0]
	for _, failure := range s.failures {
		if failure > cutoff {
			kept = append(kept, failure)
		}
	}
	s.failures = append(kept, t)
	if len(s.failures) >= burst {
		s.failed = true
		return false
	}
	s.lastStart = t + s.restartDelay
	return true
}

func TestFakeSupervisionHonoursRestartPolicy(t *testing.T) {
	unit := loadUnit(t, "rpg-godot-server.service")
	if unit.Value("Service", "Restart") != "on-failure" {
		t.Fatalf("test expects Restart=on-failure, got %q", unit.Value("Service", "Restart"))
	}

	burst := unit.StartLimitBurst()
	delay := unit.RestartSec()

	t.Run("clean exit is not restarted", func(t *testing.T) {
		supervisor := newFakeSupervisor(unit)
		if supervisor.crash(0, false) {
			t.Fatal("clean exit was restarted")
		}
		if supervisor.starts != 1 {
			t.Fatalf("starts = %d, want 1", supervisor.starts)
		}
	})

	t.Run("crash loop hits the start limit", func(t *testing.T) {
		supervisor := newFakeSupervisor(unit)
		now := time.Duration(0)
		for i := 0; i < burst; i++ {
			restarted := supervisor.crash(now, true)
			if i < burst-1 && !restarted {
				t.Fatalf("crash %d was not restarted", i+1)
			}
			now += delay
		}
		if !supervisor.failed {
			t.Fatalf("supervisor did not stop after %d crashes", burst)
		}
		if supervisor.starts != burst {
			t.Errorf("starts = %d, want %d", supervisor.starts, burst)
		}
	})

	t.Run("spaced crashes keep restarting", func(t *testing.T) {
		supervisor := newFakeSupervisor(unit)
		now := time.Duration(0)
		for i := 0; i < burst+3; i++ {
			if !supervisor.crash(now, true) {
				t.Fatalf("spaced crash %d stopped the service", i+1)
			}
			now += unit.StartLimitInterval() + delay
		}
		if supervisor.failed {
			t.Fatal("spaced crashes must not exhaust the burst window")
		}
	})
}

func loadEnv(t *testing.T, name string) map[string]string {
	t.Helper()
	raw, err := os.ReadFile(repoFile(t, "deploy", "env", name))
	if err != nil {
		t.Fatal(err)
	}
	env := map[string]string{}
	for _, line := range strings.Split(string(raw), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			// Keep commented-out keys visible to the test that checks the TLS
			// pair is documented.
			if strings.HasPrefix(line, "# AUTH_TLS_") {
				key, _, _ := strings.Cut(strings.TrimPrefix(line, "# "), "=")
				env[key] = ""
			}
			continue
		}
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			t.Fatalf("%s: malformed line %q", name, line)
		}
		env[strings.TrimSpace(key)] = strings.TrimSpace(value)
	}
	return env
}
