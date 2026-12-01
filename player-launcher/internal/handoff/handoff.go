// Package handoff implements the one-shot local token handoff used to pass a
// short-lived launcher session from the native launcher to the Godot client.
//
// The local handoff token is generated with crypto/rand, written only to a 0600
// descriptor inside a fresh 0700 temporary directory, and accepted exactly once
// over a loopback TCP connection. The optional auth-service game token uses the
// same private descriptor. Neither secret is placed in command-line arguments,
// environment variables, or log output.
package handoff

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	// Version is the descriptor and handshake schema version.
	Version = 1
	// Protocol is the exact protocol identifier exchanged in HELLO.
	Protocol = "rpg-godot-handoff-v1"

	// DefaultTTL is how long the descriptor and token remain valid.
	DefaultTTL = 60 * time.Second
	// DefaultHandshakeTimeout bounds how long the launcher waits for Godot.
	// It matches the token lifetime so a cold engine start is not killed while
	// the token is still valid.
	DefaultHandshakeTimeout = 60 * time.Second

	tokenBytes     = 32
	maxHelloBytes  = 512
	maxReplyBytes  = 16
	descriptorName = "handoff.json"
)

var (
	// ErrDenied means the peer sent a malformed HELLO or the wrong token.
	ErrDenied = errors.New("handoff denied")
	// ErrExpired means the handoff token expired before it was accepted.
	ErrExpired = errors.New("handoff token expired")
	// ErrTimeout means no peer completed the handshake before the deadline.
	ErrTimeout = errors.New("handoff timed out")
	// ErrClosed means the handoff server was already closed or already used.
	ErrClosed = errors.New("handoff server closed")
)

// Descriptor is the bootstrap document written for the Godot process. The
// launcher never passes its contents on the command line.
type Descriptor struct {
	Version            int    `json:"version"`
	Port               int    `json:"port"`
	Token              string `json:"token"`
	Protocol           string `json:"protocol"`
	ExpiresAt          int64  `json:"expires_at"`
	GameToken          string `json:"game_token,omitempty"`
	GameTokenExpiresAt int64  `json:"game_token_expires_at,omitempty"`
}

// Options controls a handoff server. Zero values select the secure defaults.
type Options struct {
	// TTL is the token lifetime. Values <= 0 use DefaultTTL.
	TTL time.Duration
	// HandshakeTimeout bounds the single accept/hello exchange. Values <= 0
	// use DefaultHandshakeTimeout.
	HandshakeTimeout time.Duration
	// TempParent optionally overrides the parent of the private handoff
	// directory. The directory itself is always newly created with mode 0700.
	TempParent string
	// GameToken is the short-lived auth-service token for the game handshake.
	// It is written only to the private descriptor and never passed in argv or
	// the environment. Empty omits the fields for offline play.
	GameToken string
	// GameTokenExpiresAt is the auth service's absolute expiry for GameToken.
	// A zero value uses the descriptor's own TTL.
	GameTokenExpiresAt time.Time
}

// Server owns one loopback listener, one handoff token, and one descriptor.
type Server struct {
	listener         net.Listener
	token            string
	gameToken        string
	protocol         string
	expiresAt        time.Time
	descriptorPath   string
	dir              string
	handshakeTimeout time.Duration

	mu        sync.Mutex
	closed    bool
	waited    bool
	closeOnce sync.Once
	closeErr  error
}

// New generates a token, opens a loopback listener, and writes the descriptor.
// Callers must Close the server on every path, including after Wait returns.
func New(opts Options) (*Server, error) {
	ttl := opts.TTL
	if ttl <= 0 {
		ttl = DefaultTTL
	}
	handshakeTimeout := opts.HandshakeTimeout
	if handshakeTimeout <= 0 {
		handshakeTimeout = DefaultHandshakeTimeout
	}

	token, err := newToken()
	if err != nil {
		return nil, fmt.Errorf("generate handoff token: %w", err)
	}

	dir, err := os.MkdirTemp(opts.TempParent, "rpg-godot-handoff-*")
	if err != nil {
		return nil, fmt.Errorf("create handoff directory: %w", err)
	}
	// MkdirTemp already requests 0700; make it explicit even under a
	// permissive umask. Chmod is advisory on Windows, which is expected.
	if err := os.Chmod(dir, 0o700); err != nil {
		os.RemoveAll(dir)
		return nil, fmt.Errorf("secure handoff directory: %w", err)
	}

	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		os.RemoveAll(dir)
		return nil, fmt.Errorf("listen for handoff: %w", err)
	}

	port, ok := listener.Addr().(*net.TCPAddr)
	if !ok {
		listener.Close()
		os.RemoveAll(dir)
		return nil, errors.New("handoff listener did not report a TCP address")
	}

	expiresAt := time.Now().Add(ttl)
	gameToken := strings.TrimSpace(opts.GameToken)
	gameTokenExpiresAt := opts.GameTokenExpiresAt
	if gameToken != "" {
		if gameTokenExpiresAt.IsZero() {
			gameTokenExpiresAt = expiresAt
		}
		if !gameTokenExpiresAt.After(time.Now()) {
			listener.Close()
			os.RemoveAll(dir)
			return nil, errors.New("game token expiry must be in the future")
		}
	}

	descriptor := Descriptor{
		Version:   Version,
		Port:      port.Port,
		Token:     token,
		Protocol:  Protocol,
		ExpiresAt: expiresAt.Unix(),
	}
	if gameToken != "" {
		descriptor.GameToken = gameToken
		descriptor.GameTokenExpiresAt = gameTokenExpiresAt.Unix()
	}
	data, err := json.Marshal(descriptor)
	if err != nil {
		listener.Close()
		os.RemoveAll(dir)
		return nil, fmt.Errorf("encode handoff descriptor: %w", err)
	}

	path := filepath.Join(dir, descriptorName)
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		listener.Close()
		os.RemoveAll(dir)
		return nil, fmt.Errorf("create handoff descriptor: %w", err)
	}
	if err := file.Chmod(0o600); err != nil {
		file.Close()
		listener.Close()
		os.RemoveAll(dir)
		return nil, fmt.Errorf("secure handoff descriptor: %w", err)
	}
	if _, err := file.Write(append(data, '\n')); err != nil {
		file.Close()
		listener.Close()
		os.RemoveAll(dir)
		return nil, fmt.Errorf("write handoff descriptor: %w", err)
	}
	if err := file.Close(); err != nil {
		listener.Close()
		os.RemoveAll(dir)
		return nil, fmt.Errorf("close handoff descriptor: %w", err)
	}

	return &Server{
		listener:         listener,
		token:            token,
		gameToken:        gameToken,
		protocol:         Protocol,
		expiresAt:        expiresAt,
		descriptorPath:   path,
		dir:              dir,
		handshakeTimeout: handshakeTimeout,
	}, nil
}

// DescriptorPath is the only value the launcher passes to Godot.
func (s *Server) DescriptorPath() string {
	return s.descriptorPath
}

// Redact removes both the local handoff token and the auth-service game token
// from text. It is used as defence in depth around launcher logging; normal log
// messages never include either token.
func (s *Server) Redact(text string) string {
	if s.token != "" {
		text = strings.ReplaceAll(text, s.token, "[redacted]")
	}
	if s.gameToken != "" {
		text = strings.ReplaceAll(text, s.gameToken, "[redacted]")
	}
	return text
}

// Wait accepts exactly one loopback connection and validates its HELLO line.
// On any terminal outcome the descriptor and private directory are removed and
// the listener is closed before Wait returns. Wait may be called once.
func (s *Server) Wait(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		s.Close()
		return err
	}

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return ErrClosed
	}
	if s.waited {
		s.mu.Unlock()
		return ErrClosed
	}
	s.waited = true
	s.mu.Unlock()

	deadline := time.Now().Add(s.handshakeTimeout)
	if err := s.listener.(*net.TCPListener).SetDeadline(deadline); err != nil {
		s.Close()
		return fmt.Errorf("set handoff deadline: %w", err)
	}

	conn, err := s.listener.Accept()
	if err != nil {
		s.Close()
		if ctxErr := ctx.Err(); ctxErr != nil {
			return ctxErr
		}
		if isTimeout(err) {
			return ErrTimeout
		}
		return fmt.Errorf("accept handoff connection: %w", err)
	}
	defer conn.Close()
	defer s.Close()

	if err := conn.SetDeadline(deadline); err != nil {
		return fmt.Errorf("set handoff connection deadline: %w", err)
	}

	line, err := readHello(conn)
	if err != nil {
		_ = writeReply(conn, "DENY")
		if isTimeout(err) {
			return ErrTimeout
		}
		return ErrDenied
	}

	if time.Now().After(s.expiresAt) {
		_ = writeReply(conn, "DENY")
		return ErrExpired
	}
	if !s.validHello(line) {
		_ = writeReply(conn, "DENY")
		return ErrDenied
	}
	// Re-check after parsing so a token that expires mid-handshake is not
	// accepted.
	if time.Now().After(s.expiresAt) {
		_ = writeReply(conn, "DENY")
		return ErrExpired
	}
	if err := writeReply(conn, "OK"); err != nil {
		return fmt.Errorf("confirm handoff: %w", err)
	}
	return nil
}

// Close removes the descriptor and private directory and closes the listener.
// It is safe to call multiple times and from any goroutine.
func (s *Server) Close() error {
	s.closeOnce.Do(func() {
		s.mu.Lock()
		s.closed = true
		s.mu.Unlock()

		var errs []error
		if s.listener != nil {
			if err := s.listener.Close(); err != nil && !errors.Is(err, net.ErrClosed) {
				errs = append(errs, err)
			}
		}
		if s.descriptorPath != "" {
			if err := os.Remove(s.descriptorPath); err != nil && !errors.Is(err, fs.ErrNotExist) {
				errs = append(errs, err)
			}
		}
		if s.dir != "" {
			if err := os.Remove(s.dir); err != nil && !errors.Is(err, fs.ErrNotExist) {
				errs = append(errs, err)
			}
		}
		s.closeErr = errors.Join(errs...)
	})
	return s.closeErr
}

func (s *Server) validHello(line string) bool {
	parts := strings.Split(line, " ")
	if len(parts) != 3 || parts[0] != "HELLO" || parts[1] != s.protocol {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(parts[2]), []byte(s.token)) == 1
}

func newToken() (string, error) {
	buf := make([]byte, tokenBytes)
	if _, err := io.ReadFull(rand.Reader, buf); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(buf), nil
}

func readHello(conn net.Conn) (string, error) {
	reader := bufio.NewReader(io.LimitReader(conn, maxHelloBytes+1))
	line, err := reader.ReadString('\n')
	if err != nil {
		return "", err
	}
	if len(line) > maxHelloBytes {
		return "", errors.New("handoff hello is too long")
	}
	line = strings.TrimSuffix(line, "\n")
	line = strings.TrimSuffix(line, "\r")
	return line, nil
}

func writeReply(conn net.Conn, reply string) error {
	if len(reply) > maxReplyBytes {
		return errors.New("handoff reply is too long")
	}
	_, err := io.WriteString(conn, reply+"\n")
	return err
}

func isTimeout(err error) bool {
	var netErr net.Error
	return errors.As(err, &netErr) && netErr.Timeout()
}
