//go:build !windows

package control

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/ops/internal/config"
	"github.com/bestusecase/rpg-godot/services/ops/internal/proc"
)

// TestHelperProcess is the stubborn child for TestStopForceKills. It ignores
// SIGTERM and blocks, so a graceful stop must time out and --force must kill
// it. Using this test binary avoids depending on a shell's signal or child
// handling.
func TestHelperProcess(t *testing.T) {
	if os.Getenv("RPG_OPS_STUBBORN_HELPER") != "1" {
		return
	}
	signal.Ignore(syscall.SIGTERM)
	fmt.Println("stubborn helper ready")
	for {
		time.Sleep(time.Hour)
	}
}

func TestStartStopRestart(t *testing.T) {
	dir := t.TempDir()
	service := config.Service{
		Command:     []string{"/bin/sh", "-c", "sleep 30"},
		PIDFile:     filepath.Join(dir, "dummy.pid"),
		LogFile:     filepath.Join(dir, "dummy.log"),
		StopTimeout: "2s",
	}
	manager := New(map[string]config.Service{"dummy": service})
	ctx := context.Background()
	t.Cleanup(func() { _, _ = manager.Stop(ctx, "dummy", true) })

	started, err := manager.Start(ctx, "dummy")
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	if !started.Running || started.PID == nil || !proc.Alive(*started.PID) {
		t.Fatalf("started = %+v", started)
	}
	firstPID := *started.PID

	again, err := manager.Start(ctx, "dummy")
	if err != nil {
		t.Fatalf("second Start: %v", err)
	}
	if !again.AlreadyRunning || *again.PID != firstPID {
		t.Fatalf("second start = %+v", again)
	}

	restarted, err := manager.Restart(ctx, "dummy", false)
	if err != nil {
		t.Fatalf("Restart: %v", err)
	}
	if !restarted.Running || restarted.PID == nil {
		t.Fatalf("restarted = %+v", restarted)
	}
	if *restarted.PID == firstPID {
		t.Fatal("restart reused the old pid")
	}
	secondPID := *restarted.PID

	stopped, err := manager.Stop(ctx, "dummy", false)
	if err != nil {
		t.Fatalf("Stop: %v", err)
	}
	if stopped.Running || proc.Alive(secondPID) {
		t.Fatalf("stopped = %+v", stopped)
	}
	if _, err := os.Stat(service.PIDFile); !os.IsNotExist(err) {
		t.Fatalf("pid file still exists: %v", err)
	}

	againStop, err := manager.Stop(ctx, "dummy", false)
	if err != nil {
		t.Fatalf("second Stop: %v", err)
	}
	if !againStop.AlreadyStopped {
		t.Fatalf("second stop = %+v", againStop)
	}
}

func TestStopForceKills(t *testing.T) {
	dir := t.TempDir()
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	service := config.Service{
		Command:     []string{executable, "-test.run=TestHelperProcess"},
		Env:         map[string]string{"RPG_OPS_STUBBORN_HELPER": "1"},
		PIDFile:     filepath.Join(dir, "stubborn.pid"),
		LogFile:     filepath.Join(dir, "stubborn.log"),
		StopTimeout: "300ms",
	}
	manager := New(map[string]config.Service{"stubborn": service})
	ctx := context.Background()
	t.Cleanup(func() { _, _ = manager.Stop(ctx, "stubborn", true) })

	started, err := manager.Start(ctx, "stubborn")
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	pid := *started.PID

	if _, err := manager.Stop(ctx, "stubborn", false); err == nil {
		t.Fatal("expected graceful stop to time out")
	}
	stopped, err := manager.Stop(ctx, "stubborn", true)
	if err != nil {
		t.Fatalf("forced Stop: %v", err)
	}
	if !stopped.Forced {
		t.Fatalf("stopped = %+v", stopped)
	}
	deadline := time.Now().Add(2 * time.Second)
	for proc.Alive(pid) && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if proc.Alive(pid) {
		t.Fatal("process survived forced stop")
	}
}

func TestUnknownService(t *testing.T) {
	manager := New(nil)
	if _, err := manager.Start(context.Background(), "nope"); err == nil {
		t.Fatal("expected unknown service error")
	}
}

func TestRollbackContentDelegates(t *testing.T) {
	dir := t.TempDir()
	argsFile := filepath.Join(dir, "args.txt")
	binary := filepath.Join(dir, "data-deploy")
	script := "#!/bin/sh\nprintf '%s\\n' \"$@\" > " + argsFile + "\nprintf '{\"sequence\":5}\\n'\n"
	if err := os.WriteFile(binary, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	output, err := RollbackContent(context.Background(), dir, binary, true)
	if err != nil {
		t.Fatalf("RollbackContent: %v", err)
	}
	if !strings.Contains(string(output), "\"sequence\":5") {
		t.Fatalf("output = %q", output)
	}
	raw, err := os.ReadFile(argsFile)
	if err != nil {
		t.Fatal(err)
	}
	args := string(raw)
	for _, want := range []string{"rollback", "--data-dir", dir, "--json"} {
		if !strings.Contains(args, want) {
			t.Fatalf("args %q missing %q", args, want)
		}
	}
}

func TestRollbackContentRequiresDataDir(t *testing.T) {
	if _, err := RollbackContent(context.Background(), "", "data-deploy", false); err == nil {
		t.Fatal("expected missing data dir error")
	}
}
