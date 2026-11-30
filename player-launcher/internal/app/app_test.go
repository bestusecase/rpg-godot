package app

import (
	"bytes"
	"context"
	"strings"
	"testing"
)

func TestSelfTestPasses(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := Main([]string{"--self-test"}, &stdout, &stderr)
	if code != ExitOK {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
	}
	if !strings.Contains(stdout.String(), "SELF-TEST PASS") {
		t.Fatalf("self-test did not report success:\n%s", stdout.String())
	}
	if strings.Contains(strings.ToLower(stdout.String()), "token=") ||
		strings.Contains(strings.ToLower(stdout.String()), "password=") {
		t.Fatalf("self-test output contains credential-shaped text:\n%s", stdout.String())
	}
}

func TestVersion(t *testing.T) {
	var stdout, stderr bytes.Buffer
	if code := Main([]string{"--version"}, &stdout, &stderr); code != ExitOK {
		t.Fatalf("exit = %d, stderr = %s", code, stderr.String())
	}
	if !strings.Contains(stdout.String(), "player-launcher "+Version) {
		t.Fatalf("version output = %q", stdout.String())
	}
}

func TestScreenRenderingAndNavigation(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := Main([]string{
		"--screen", "account",
		"--action", "continue",
		"--action", "online",
		"--action", "start",
	}, &stdout, &stderr)
	if code != ExitOK {
		t.Fatalf("exit = %d, stderr = %s", code, stderr.String())
	}
	out := stdout.String()
	for _, want := range []string{
		"Action: continue -> screen character",
		"Action: online -> screen online",
		"Screen: online",
		"Selected mode: online",
		"player-launcher run --mode online",
	} {
		if !strings.Contains(out, want) {
			t.Fatalf("output is missing %q:\n%s", want, out)
		}
	}
}

func TestDiagnosticsScreenRenders(t *testing.T) {
	var stdout, stderr bytes.Buffer
	if code := Main([]string{"--screen", "diagnostics"}, &stdout, &stderr); code != ExitOK {
		t.Fatalf("exit = %d, stderr = %s", code, stderr.String())
	}
	out := stdout.String()
	for _, want := range []string{"Screen: diagnostics", "Handoff: loopback-only", "Available actions: back"} {
		if !strings.Contains(out, want) {
			t.Fatalf("output is missing %q:\n%s", want, out)
		}
	}
}

func TestInvalidScreenAndAction(t *testing.T) {
	var stdout, stderr bytes.Buffer
	if code := Main([]string{"--screen", "settings"}, &stdout, &stderr); code != ExitUsage {
		t.Fatalf("invalid screen exit = %d, want %d", code, ExitUsage)
	}
	stdout.Reset()
	stderr.Reset()
	if code := Main([]string{"--screen", "account", "--action", "start"}, &stdout, &stderr); code != ExitUsage {
		t.Fatalf("invalid action exit = %d, want %d", code, ExitUsage)
	}
}

func TestRunRejectsUnknownModeBeforeStarting(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := MainContext(context.Background(), []string{"run", "--godot", "godot", "--mode", "lan"}, &stdout, &stderr)
	if code != ExitUsage {
		t.Fatalf("exit = %d, want %d", code, ExitUsage)
	}
	if !strings.Contains(stderr.String(), "unknown mode") {
		t.Fatalf("stderr = %q", stderr.String())
	}
}

func TestActionListAcceptsCommaSeparatedValues(t *testing.T) {
	var actions actionList
	if err := actions.Set("continue,online"); err != nil {
		t.Fatalf("Set: %v", err)
	}
	if len(actions) != 2 || actions[0] != "continue" || actions[1] != "online" {
		t.Fatalf("actions = %#v", actions)
	}
	if err := actions.Set(" "); err == nil {
		t.Fatal("Set accepted an empty action")
	}
}
