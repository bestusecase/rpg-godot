package app

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/handoff"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/shell"
)

func runSelfTest(stdout, stderr io.Writer) int {
	ok := true
	check := func(name string, passed bool) {
		if passed {
			fmt.Fprintf(stdout, "PASS: %s\n", name)
			return
		}
		ok = false
		fmt.Fprintf(stderr, "FAIL: %s\n", name)
	}

	check("screen catalogue has account, character, online, offline, and diagnostics",
		len(shell.Screens()) == 5)
	for _, screen := range shell.Screens() {
		_, err := shell.ParseScreen(string(screen))
		check("screen parses: "+string(screen), err == nil)
	}

	account := shell.New()
	accountOK := account.Apply(shell.ActionContinue) == nil && account.Screen() == shell.ScreenCharacter
	check("account navigates to character", accountOK)

	online := shell.New()
	_ = online.Apply(shell.ActionContinue)
	onlineOK := online.Apply(shell.ActionOnline) == nil &&
		online.Screen() == shell.ScreenOnline &&
		online.Apply(shell.ActionStart) == nil &&
		online.Started() && online.Mode() == shell.ModeOnline
	check("online mode can be selected and started", onlineOK)

	offline := shell.New()
	_ = offline.Apply(shell.ActionContinue)
	offlineOK := offline.Apply(shell.ActionOffline) == nil &&
		offline.Screen() == shell.ScreenOffline &&
		offline.Apply(shell.ActionStart) == nil &&
		offline.Started() && offline.Mode() == shell.ModeOffline
	check("offline mode can be selected and started", offlineOK)

	diagnostics := shell.New()
	_ = diagnostics.Apply(shell.ActionContinue)
	diagnosticsOK := diagnostics.Apply(shell.ActionDiagnostics) == nil &&
		diagnostics.Screen() == shell.ScreenDiagnostics &&
		diagnostics.Apply(shell.ActionBack) == nil &&
		diagnostics.Screen() == shell.ScreenCharacter
	check("diagnostics opens and returns to the previous screen", diagnosticsOK)

	check("handoff descriptor is private and valid", selfTestDescriptor(stderr))
	check("handoff accepts a valid token", selfTestValidHandshake())
	check("handoff rejects a wrong token", selfTestWrongHandshake())
	selfTestAccountFlow(check)

	fmt.Fprintln(stdout, "")
	if !ok {
		fmt.Fprintln(stdout, "SELF-TEST FAIL")
		return ExitError
	}
	fmt.Fprintln(stdout, "SELF-TEST PASS")
	return ExitOK
}

func selfTestDescriptor(stderr io.Writer) bool {
	server, err := handoff.New(handoff.Options{})
	if err != nil {
		fmt.Fprintf(stderr, "self-test: create handoff server: %v\n", err)
		return false
	}
	defer server.Close()

	path := server.DescriptorPath()
	info, err := os.Stat(path)
	if err != nil {
		fmt.Fprintf(stderr, "self-test: stat descriptor: %v\n", err)
		return false
	}
	if runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
		fmt.Fprintf(stderr, "self-test: descriptor mode is %04o\n", info.Mode().Perm())
		return false
	}
	dirInfo, err := os.Stat(filepath.Dir(path))
	if err != nil {
		fmt.Fprintf(stderr, "self-test: stat descriptor directory: %v\n", err)
		return false
	}
	if runtime.GOOS != "windows" && dirInfo.Mode().Perm() != 0o700 {
		fmt.Fprintf(stderr, "self-test: descriptor directory mode is %04o\n", dirInfo.Mode().Perm())
		return false
	}
	descriptor, err := readSelfTestDescriptor(path)
	if err != nil {
		fmt.Fprintf(stderr, "self-test: read descriptor: %v\n", err)
		return false
	}
	if descriptor.Version != handoff.Version || descriptor.Protocol != handoff.Protocol {
		return false
	}
	if descriptor.Token == "" || descriptor.ExpiresAt <= time.Now().Unix() {
		return false
	}
	return true
}

func selfTestValidHandshake() bool {
	server, err := handoff.New(handoff.Options{HandshakeTimeout: 2 * time.Second})
	if err != nil {
		return false
	}
	defer server.Close()

	descriptor, err := readSelfTestDescriptor(server.DescriptorPath())
	if err != nil {
		return false
	}
	wait := make(chan error, 1)
	go func() { wait <- server.Wait(context.Background()) }()
	reply, err := selfTestHello(descriptor, descriptor.Token)
	if err != nil || reply != "OK" {
		return false
	}
	return <-wait == nil
}

func selfTestWrongHandshake() bool {
	server, err := handoff.New(handoff.Options{HandshakeTimeout: 2 * time.Second})
	if err != nil {
		return false
	}
	defer server.Close()

	descriptor, err := readSelfTestDescriptor(server.DescriptorPath())
	if err != nil {
		return false
	}
	wait := make(chan error, 1)
	go func() { wait <- server.Wait(context.Background()) }()
	reply, err := selfTestHello(descriptor, "wrong-token")
	if err != nil || reply != "DENY" {
		return false
	}
	return errors.Is(<-wait, handoff.ErrDenied)
}

func readSelfTestDescriptor(path string) (handoff.Descriptor, error) {
	var descriptor handoff.Descriptor
	raw, err := os.ReadFile(path)
	if err != nil {
		return descriptor, err
	}
	if err := json.Unmarshal(raw, &descriptor); err != nil {
		return descriptor, err
	}
	return descriptor, nil
}

func selfTestHello(descriptor handoff.Descriptor, token string) (string, error) {
	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", descriptor.Port), 2*time.Second)
	if err != nil {
		return "", err
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(2 * time.Second)); err != nil {
		return "", err
	}
	if _, err := fmt.Fprintf(conn, "HELLO %s %s\n", descriptor.Protocol, token); err != nil {
		return "", err
	}
	line, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil {
		return "", err
	}
	return trimNewline(line), nil
}

func trimNewline(value string) string {
	for len(value) > 0 && (value[len(value)-1] == '\n' || value[len(value)-1] == '\r') {
		value = value[:len(value)-1]
	}
	return value
}
