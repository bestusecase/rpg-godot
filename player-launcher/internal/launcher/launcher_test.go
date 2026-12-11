package launcher

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/handoff"
)

type helperCapture struct {
	Args           []string `json:"args"`
	Env            []string `json:"env"`
	Descriptor     []byte   `json:"descriptor"`
	DescriptorMode uint32   `json:"descriptor_mode"`
	DirectoryMode  uint32   `json:"directory_mode"`
}

// TestLauncherHelperProcess is the fake Godot executable. It only performs the
// handshake when explicitly selected; otherwise it is a no-op test.
func TestLauncherHelperProcess(t *testing.T) {
	if os.Getenv("GO_WANT_LAUNCHER_HELPER") != "1" {
		return
	}

	capturePath := os.Getenv("LAUNCHER_HELPER_CAPTURE")
	if capturePath == "" {
		t.Fatal("LAUNCHER_HELPER_CAPTURE is not set")
	}

	descriptorPath := ""
	for _, arg := range os.Args {
		if strings.HasPrefix(arg, "--handoff-file=") {
			descriptorPath = strings.TrimPrefix(arg, "--handoff-file=")
		}
	}
	if descriptorPath == "" {
		t.Fatal("handoff descriptor argument is missing")
	}

	descriptorRaw, err := os.ReadFile(descriptorPath)
	if err != nil {
		t.Fatalf("helper read descriptor: %v", err)
	}
	var descriptor handoff.Descriptor
	if err := json.Unmarshal(descriptorRaw, &descriptor); err != nil {
		t.Fatalf("helper decode descriptor: %v", err)
	}

	capture := helperCapture{Args: os.Args, Env: os.Environ(), Descriptor: descriptorRaw}
	if info, err := os.Stat(descriptorPath); err == nil {
		capture.DescriptorMode = uint32(info.Mode().Perm())
	}
	if info, err := os.Stat(filepath.Dir(descriptorPath)); err == nil {
		capture.DirectoryMode = uint32(info.Mode().Perm())
	}
	encoded, err := json.Marshal(capture)
	if err != nil {
		t.Fatalf("encode helper capture: %v", err)
	}
	if err := os.WriteFile(capturePath, encoded, 0o600); err != nil {
		t.Fatalf("write helper capture: %v", err)
	}

	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", descriptor.Port), 5*time.Second)
	if err != nil {
		t.Fatalf("helper dial handoff: %v", err)
	}
	defer conn.Close()
	if _, err := fmt.Fprintf(conn, "HELLO %s %s\n", descriptor.Protocol, descriptor.Token); err != nil {
		t.Fatalf("helper write hello: %v", err)
	}
	if err := conn.SetReadDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatalf("helper set deadline: %v", err)
	}
	reply := make([]byte, 16)
	n, err := conn.Read(reply)
	if err != nil {
		t.Fatalf("helper read reply: %v", err)
	}
	if got := strings.TrimSpace(string(reply[:n])); got != "OK" {
		t.Fatalf("helper reply = %q, want OK", got)
	}

	// Wait until the server removes the descriptor, then pause so the parent
	// observes the handshake result before this process exits.
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(descriptorPath); errors.Is(err, os.ErrNotExist) {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	time.Sleep(50 * time.Millisecond)
}

func TestRunHandsOffWithoutExposingTheToken(t *testing.T) {
	capturePath := filepath.Join(t.TempDir(), "helper-capture.json")
	t.Setenv("GO_WANT_LAUNCHER_HELPER", "1")
	t.Setenv("LAUNCHER_HELPER_CAPTURE", capturePath)

	var logs bytes.Buffer
	err := Run(context.Background(), Config{
		Executable: os.Args[0],
		Mode:       "online",
		ExtraArgs:  []string{"-test.run=TestLauncherHelperProcess"},
		Stdout:     io.Discard,
		Stderr:     io.Discard,
		Log:        &logs,
		Env:        environmentWithoutCredentialNames(),
	})
	if err != nil {
		t.Fatalf("Run: %v\nlogs:\n%s", err, logs.String())
	}

	raw, err := os.ReadFile(capturePath)
	if err != nil {
		t.Fatalf("read helper capture: %v", err)
	}
	var capture helperCapture
	if err := json.Unmarshal(raw, &capture); err != nil {
		t.Fatalf("decode helper capture: %v", err)
	}
	var descriptor handoff.Descriptor
	if err := json.Unmarshal(capture.Descriptor, &descriptor); err != nil {
		t.Fatalf("decode captured descriptor: %v", err)
	}
	if descriptor.Token == "" {
		t.Fatal("captured descriptor has no token")
	}
	if descriptor.Protocol != handoff.Protocol {
		t.Fatalf("captured protocol = %q", descriptor.Protocol)
	}

	assertNoSecret(t, "child argv", capture.Args, descriptor.Token)
	assertNoSecret(t, "child environment", capture.Env, descriptor.Token)
	assertNoSecret(t, "launcher log", []string{logs.String()}, descriptor.Token)
	assertNoCredentialNames(t, capture.Env)
	if strings.Contains(strings.ToLower(logs.String()), "password") {
		t.Fatalf("launcher log mentions a password:\n%s", logs.String())
	}

	joinedArgs := strings.Join(capture.Args, "\n")
	if !strings.Contains(joinedArgs, "--handoff-file=") {
		t.Fatalf("child argv is missing the descriptor path:\n%s", joinedArgs)
	}
	if !strings.Contains(joinedArgs, "--launcher-mode=online") {
		t.Fatalf("child argv is missing the mode argument:\n%s", joinedArgs)
	}
	if strings.Contains(joinedArgs, "--token") || strings.Contains(joinedArgs, "--password") {
		t.Fatalf("child argv contains a credential-shaped flag:\n%s", joinedArgs)
	}

	if runtime.GOOS != "windows" {
		if capture.DescriptorMode != 0o600 {
			t.Fatalf("descriptor mode = %04o, want 0600", capture.DescriptorMode)
		}
		if capture.DirectoryMode != 0o700 {
			t.Fatalf("handoff directory mode = %04o, want 0700", capture.DirectoryMode)
		}
	}
}

func TestRunDeliversTheGameTokenOnlyInTheDescriptor(t *testing.T) {
	capturePath := filepath.Join(t.TempDir(), "helper-capture.json")
	t.Setenv("GO_WANT_LAUNCHER_HELPER", "1")
	t.Setenv("LAUNCHER_HELPER_CAPTURE", capturePath)

	gameToken := "game-handoff-token-" + strings.Repeat("g", 24)
	gameTokenExpiry := time.Now().Add(60 * time.Second).Truncate(time.Second)

	var logs bytes.Buffer
	err := Run(context.Background(), Config{
		Executable: os.Args[0],
		Mode:       "online",
		ExtraArgs:  []string{"-test.run=TestLauncherHelperProcess"},
		Stdout:     io.Discard,
		Stderr:     io.Discard,
		Log:        &logs,
		Env:        environmentWithoutCredentialNames(),
		Handoff: handoff.Options{
			GameToken:          gameToken,
			GameTokenExpiresAt: gameTokenExpiry,
		},
	})
	if err != nil {
		t.Fatalf("Run: %v\nlogs:\n%s", err, logs.String())
	}

	raw, err := os.ReadFile(capturePath)
	if err != nil {
		t.Fatalf("read helper capture: %v", err)
	}
	var capture helperCapture
	if err := json.Unmarshal(raw, &capture); err != nil {
		t.Fatalf("decode helper capture: %v", err)
	}
	var descriptor handoff.Descriptor
	if err := json.Unmarshal(capture.Descriptor, &descriptor); err != nil {
		t.Fatalf("decode captured descriptor: %v", err)
	}
	if descriptor.GameToken != gameToken {
		t.Fatalf("descriptor game token = %q, want the issued token", descriptor.GameToken)
	}
	if descriptor.GameTokenExpiresAt != gameTokenExpiry.Unix() {
		t.Fatalf("descriptor game token expiry = %d, want %d", descriptor.GameTokenExpiresAt, gameTokenExpiry.Unix())
	}

	assertNoSecret(t, "child argv", capture.Args, gameToken)
	assertNoSecret(t, "child environment", capture.Env, gameToken)
	assertNoSecret(t, "launcher log", []string{logs.String()}, gameToken)
	if strings.Contains(strings.ToLower(string(capture.Descriptor)), "password") {
		t.Fatal("descriptor mentions a password")
	}
}

func TestRunPlacesUserArgsAfterTheSeparator(t *testing.T) {
	capturePath := filepath.Join(t.TempDir(), "helper-capture.json")
	t.Setenv("GO_WANT_LAUNCHER_HELPER", "1")
	t.Setenv("LAUNCHER_HELPER_CAPTURE", capturePath)

	var logs bytes.Buffer
	err := Run(context.Background(), Config{
		Executable: os.Args[0],
		Mode:       "offline",
		ExtraArgs:  []string{"-test.run=TestLauncherHelperProcess"},
		UserArgs:   []string{"--connect=ws://127.0.0.1:12345"},
		Stdout:     io.Discard,
		Stderr:     io.Discard,
		Log:        &logs,
		Env:        environmentWithoutCredentialNames(),
	})
	if err != nil {
		t.Fatalf("Run: %v\nlogs:\n%s", err, logs.String())
	}

	raw, err := os.ReadFile(capturePath)
	if err != nil {
		t.Fatalf("read helper capture: %v", err)
	}
	var capture helperCapture
	if err := json.Unmarshal(raw, &capture); err != nil {
		t.Fatalf("decode helper capture: %v", err)
	}
	separator, connect, handoff := -1, -1, -1
	for index, argument := range capture.Args {
		switch {
		case argument == "--":
			separator = index
		case argument == "--connect=ws://127.0.0.1:12345":
			connect = index
		case strings.HasPrefix(argument, "--handoff-file="):
			handoff = index
		}
	}
	if separator < 0 || connect < 0 || handoff < 0 {
		t.Fatalf("argv lacks the separator, connect URL, or handoff: %v", capture.Args)
	}
	if !(separator < connect && connect < handoff) {
		t.Fatalf("user args are not before the launcher bootstrap after the separator: %v", capture.Args)
	}
}

func TestRunRejectsAnUnknownMode(t *testing.T) {
	err := Run(context.Background(), Config{Executable: os.Args[0], Mode: "lan"})
	if err == nil || !strings.Contains(err.Error(), "unknown mode") {
		t.Fatalf("Run error = %v, want unknown mode", err)
	}
}

func TestRunReportsAMissingExecutable(t *testing.T) {
	err := Run(context.Background(), Config{
		Executable: filepath.Join(t.TempDir(), "missing-godot"),
		Mode:       "offline",
	})
	if err == nil {
		t.Fatal("Run accepted a missing executable")
	}
}

func TestRedactingWriterHidesTheToken(t *testing.T) {
	var out bytes.Buffer
	writer := redactingWriter{out: &out, redact: func(text string) string {
		return strings.ReplaceAll(text, "secret-token", "[redacted]")
	}}
	if _, err := writer.Write([]byte("HELLO secret-token\n")); err != nil {
		t.Fatalf("write: %v", err)
	}
	if strings.Contains(out.String(), "secret-token") {
		t.Fatalf("writer leaked the secret: %q", out.String())
	}
	if !strings.Contains(out.String(), "[redacted]") {
		t.Fatalf("writer did not redact: %q", out.String())
	}
}

func assertNoSecret(t *testing.T, label string, entries []string, token string) {
	t.Helper()
	for _, entry := range entries {
		if strings.Contains(entry, token) {
			t.Fatalf("%s contains the handoff token", label)
		}
	}
}

func assertNoCredentialNames(t *testing.T, entries []string) {
	t.Helper()
	for _, entry := range entries {
		name, _, found := strings.Cut(entry, "=")
		if !found {
			continue
		}
		upper := strings.ToUpper(name)
		for _, forbidden := range []string{"PASSWORD", "PASSWD", "TOKEN", "SECRET"} {
			if strings.Contains(upper, forbidden) {
				t.Fatalf("child environment contains credential-shaped variable %q", name)
			}
		}
	}
}

// environmentWithoutCredentialNames keeps the host environment (needed on
// Windows) but removes any variable whose name looks like a credential, so the
// assertion above only observes variables the launcher itself could add.
func environmentWithoutCredentialNames() []string {
	var out []string
	for _, entry := range os.Environ() {
		name, _, found := strings.Cut(entry, "=")
		if !found {
			out = append(out, entry)
			continue
		}
		upper := strings.ToUpper(name)
		skip := false
		for _, forbidden := range []string{"PASSWORD", "PASSWD", "TOKEN", "SECRET"} {
			if strings.Contains(upper, forbidden) {
				skip = true
				break
			}
		}
		if !skip {
			out = append(out, entry)
		}
	}
	return out
}

func TestRunReportsStartOnlyAfterTheHandshakeSucceeds(t *testing.T) {
	capturePath := filepath.Join(t.TempDir(), "helper-capture.json")
	t.Setenv("GO_WANT_LAUNCHER_HELPER", "1")
	t.Setenv("LAUNCHER_HELPER_CAPTURE", capturePath)

	started := 0
	err := Run(context.Background(), Config{
		Executable: os.Args[0],
		Mode:       "online",
		ExtraArgs:  []string{"-test.run=TestLauncherHelperProcess"},
		Stdout:     io.Discard,
		Stderr:     io.Discard,
		Log:        io.Discard,
		Env:        environmentWithoutCredentialNames(),
		OnStarted: func() {
			if _, err := os.Stat(capturePath); err != nil {
				t.Errorf("OnStarted ran before the child read its descriptor: %v", err)
			}
			started++
		},
	})
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if started != 1 {
		t.Fatalf("OnStarted ran %d times, want once", started)
	}
}

func TestRunDoesNotReportStartWhenTheChildNeverHandsOff(t *testing.T) {
	t.Setenv("GO_WANT_LAUNCHER_HELPER", "")
	started := false
	err := Run(context.Background(), Config{
		Executable: os.Args[0],
		Mode:       "online",
		ExtraArgs:  []string{"-test.run=TestNoSuchTestExitsAtOnce"},
		Stdout:     io.Discard,
		Stderr:     io.Discard,
		Log:        io.Discard,
		Env:        environmentWithoutCredentialNames(),
		OnStarted:  func() { started = true },
	})
	if err == nil {
		t.Fatal("a child that never completed the handshake was reported as a success")
	}
	if started {
		t.Fatal("OnStarted ran although the game never started")
	}
}
