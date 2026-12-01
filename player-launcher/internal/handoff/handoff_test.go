package handoff

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestDescriptorIsPrivateAndWellFormed(t *testing.T) {
	server := newTestServer(t, Options{})
	defer server.Close()

	path := server.DescriptorPath()
	info, err := os.Stat(path)
	if err != nil {
		t.Fatalf("stat descriptor: %v", err)
	}
	if runtime.GOOS != "windows" {
		if got := info.Mode().Perm(); got != 0o600 {
			t.Fatalf("descriptor mode = %04o, want 0600", got)
		}
		dirInfo, err := os.Stat(filepath.Dir(path))
		if err != nil {
			t.Fatalf("stat handoff directory: %v", err)
		}
		if got := dirInfo.Mode().Perm(); got != 0o700 {
			t.Fatalf("handoff directory mode = %04o, want 0700", got)
		}
	}

	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read descriptor: %v", err)
	}
	var descriptor Descriptor
	if err := json.Unmarshal(raw, &descriptor); err != nil {
		t.Fatalf("decode descriptor: %v", err)
	}
	if descriptor.Version != Version {
		t.Fatalf("version = %d, want %d", descriptor.Version, Version)
	}
	if descriptor.Protocol != Protocol {
		t.Fatalf("protocol = %q, want %q", descriptor.Protocol, Protocol)
	}
	if len(descriptor.Token) < 40 {
		t.Fatalf("token is unexpectedly short (%d bytes)", len(descriptor.Token))
	}
	if descriptor.Port < 1 || descriptor.Port > 65535 {
		t.Fatalf("port = %d, want a valid TCP port", descriptor.Port)
	}
	if descriptor.ExpiresAt <= time.Now().Unix() {
		t.Fatalf("expires_at = %d, want a future Unix timestamp", descriptor.ExpiresAt)
	}
	if descriptor.GameToken != "" || descriptor.GameTokenExpiresAt != 0 {
		t.Fatalf("offline descriptor has game token fields: %+v", descriptor)
	}
	if strings.Contains(strings.ToLower(string(raw)), "password") {
		t.Fatal("descriptor unexpectedly mentions password")
	}
}

func TestDescriptorCarriesTheOptionalGameTokenAndRedactsIt(t *testing.T) {
	gameToken := "auth-service-game-token-" + strings.Repeat("x", 24)
	expiresAt := time.Now().Add(45 * time.Second).Truncate(time.Second)
	server := newTestServer(t, Options{
		GameToken:          gameToken,
		GameTokenExpiresAt: expiresAt,
	})
	defer server.Close()

	raw, err := os.ReadFile(server.DescriptorPath())
	if err != nil {
		t.Fatalf("read descriptor: %v", err)
	}
	var descriptor Descriptor
	if err := json.Unmarshal(raw, &descriptor); err != nil {
		t.Fatalf("decode descriptor: %v", err)
	}
	if descriptor.GameToken != gameToken {
		t.Fatalf("game token = %q, want the issued token", descriptor.GameToken)
	}
	if descriptor.GameTokenExpiresAt != expiresAt.Unix() {
		t.Fatalf("game token expiry = %d, want %d", descriptor.GameTokenExpiresAt, expiresAt.Unix())
	}
	if strings.Contains(strings.ToLower(string(raw)), "password") {
		t.Fatal("descriptor unexpectedly mentions password")
	}

	redacted := server.Redact("handoff=" + descriptor.Token + " game=" + gameToken)
	if strings.Contains(redacted, descriptor.Token) || strings.Contains(redacted, gameToken) {
		t.Fatalf("Redact() leaked a token: %q", redacted)
	}
	if strings.Count(redacted, "[redacted]") != 2 {
		t.Fatalf("Redact() = %q, want both tokens replaced", redacted)
	}
}

func TestExpiredGameTokenOptionIsRejected(t *testing.T) {
	_, err := New(Options{
		GameToken:          "expired-game-token",
		GameTokenExpiresAt: time.Now().Add(-time.Minute),
	})
	if err == nil || !strings.Contains(err.Error(), "future") {
		t.Fatalf("New() error = %v, want a future-expiry rejection", err)
	}
}

func TestValidTokenIsAcceptedOnceAndDescriptorIsRemoved(t *testing.T) {
	server := newTestServer(t, Options{})
	defer server.Close()
	descriptor := readDescriptor(t, server.DescriptorPath())

	wait := waitForHandshake(server)
	reply := sendHello(t, descriptor, descriptor.Protocol, descriptor.Token)
	if reply != "OK" {
		t.Fatalf("reply = %q, want OK", reply)
	}
	if err := <-wait; err != nil {
		t.Fatalf("Wait: %v", err)
	}
	assertRemoved(t, server.DescriptorPath())
}

func TestWrongTokenIsDenied(t *testing.T) {
	server := newTestServer(t, Options{})
	defer server.Close()
	descriptor := readDescriptor(t, server.DescriptorPath())

	wait := waitForHandshake(server)
	reply := sendHello(t, descriptor, descriptor.Protocol, "not-the-token")
	if reply != "DENY" {
		t.Fatalf("reply = %q, want DENY", reply)
	}
	if err := <-wait; !errors.Is(err, ErrDenied) {
		t.Fatalf("Wait error = %v, want ErrDenied", err)
	}
	assertRemoved(t, server.DescriptorPath())
}

func TestMissingTokenIsDenied(t *testing.T) {
	server := newTestServer(t, Options{})
	defer server.Close()
	descriptor := readDescriptor(t, server.DescriptorPath())

	wait := waitForHandshake(server)
	reply := sendRawHello(t, descriptor.Port, "HELLO "+descriptor.Protocol)
	if reply != "DENY" {
		t.Fatalf("reply = %q, want DENY", reply)
	}
	if err := <-wait; !errors.Is(err, ErrDenied) {
		t.Fatalf("Wait error = %v, want ErrDenied", err)
	}
	assertRemoved(t, server.DescriptorPath())
}

func TestWrongProtocolIsDenied(t *testing.T) {
	server := newTestServer(t, Options{})
	defer server.Close()
	descriptor := readDescriptor(t, server.DescriptorPath())

	wait := waitForHandshake(server)
	reply := sendHello(t, descriptor, "other-protocol", descriptor.Token)
	if reply != "DENY" {
		t.Fatalf("reply = %q, want DENY", reply)
	}
	if err := <-wait; !errors.Is(err, ErrDenied) {
		t.Fatalf("Wait error = %v, want ErrDenied", err)
	}
}

func TestExpiredTokenIsDenied(t *testing.T) {
	server := newTestServer(t, Options{TTL: 20 * time.Millisecond})
	defer server.Close()
	descriptor := readDescriptor(t, server.DescriptorPath())

	time.Sleep(50 * time.Millisecond)
	wait := waitForHandshake(server)
	reply := sendHello(t, descriptor, descriptor.Protocol, descriptor.Token)
	if reply != "DENY" {
		t.Fatalf("reply = %q, want DENY", reply)
	}
	if err := <-wait; !errors.Is(err, ErrExpired) {
		t.Fatalf("Wait error = %v, want ErrExpired", err)
	}
	assertRemoved(t, server.DescriptorPath())
}

func TestHandshakeTimeoutCleansUp(t *testing.T) {
	server := newTestServer(t, Options{HandshakeTimeout: 30 * time.Millisecond})
	defer server.Close()

	err := server.Wait(context.Background())
	if !errors.Is(err, ErrTimeout) {
		t.Fatalf("Wait error = %v, want ErrTimeout", err)
	}
	assertRemoved(t, server.DescriptorPath())
}

func TestCloseIsIdempotentAndRemovesDescriptor(t *testing.T) {
	server := newTestServer(t, Options{})
	path := server.DescriptorPath()
	if err := server.Close(); err != nil {
		t.Fatalf("first Close: %v", err)
	}
	if err := server.Close(); err != nil {
		t.Fatalf("second Close: %v", err)
	}
	assertRemoved(t, path)
}

func TestTokensAreUnique(t *testing.T) {
	first := newTestServer(t, Options{})
	defer first.Close()
	second := newTestServer(t, Options{})
	defer second.Close()

	if first.token == second.token {
		t.Fatal("two handoff servers generated the same token")
	}
	if strings.Contains(first.token, "=") {
		t.Fatalf("token is not raw URL-safe base64: %q", first.token)
	}
}

func waitForHandshake(server *Server) <-chan error {
	result := make(chan error, 1)
	go func() {
		result <- server.Wait(context.Background())
	}()
	return result
}

func newTestServer(t *testing.T, opts Options) *Server {
	t.Helper()
	server, err := New(opts)
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	return server
}

func readDescriptor(t *testing.T, path string) Descriptor {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read descriptor: %v", err)
	}
	var descriptor Descriptor
	if err := json.Unmarshal(raw, &descriptor); err != nil {
		t.Fatalf("decode descriptor: %v", err)
	}
	return descriptor
}

func sendHello(t *testing.T, descriptor Descriptor, protocol, token string) string {
	t.Helper()
	return sendRawHello(t, descriptor.Port, fmt.Sprintf("HELLO %s %s", protocol, token))
}

func sendRawHello(t *testing.T, port int, hello string) string {
	t.Helper()
	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), time.Second)
	if err != nil {
		t.Fatalf("dial handoff: %v", err)
	}
	defer conn.Close()
	if _, err := fmt.Fprintf(conn, "%s\n", hello); err != nil {
		t.Fatalf("write hello: %v", err)
	}
	if err := conn.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatalf("set read deadline: %v", err)
	}
	buf := make([]byte, 64)
	n, err := conn.Read(buf)
	if err != nil {
		t.Fatalf("read reply: %v", err)
	}
	return strings.TrimSpace(string(buf[:n]))
}

func assertRemoved(t *testing.T, path string) {
	t.Helper()
	if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("descriptor %s still exists (err=%v)", path, err)
	}
	if _, err := os.Stat(filepath.Dir(path)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("handoff directory still exists (err=%v)", err)
	}
}
