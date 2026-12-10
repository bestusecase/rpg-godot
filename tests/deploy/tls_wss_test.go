package deploytest

import (
	"bufio"
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strings"
	"testing"
	"time"
)

// TestLocalTLSAndWSS proves the proxy shape end to end without a VPS or Caddy:
//
//   - a generated self-signed certificate terminates TLS,
//   - the game host accepts a real WSS upgrade and echoes a frame,
//   - the portal host serves HTTPS,
//   - a plaintext request to the public TLS port is refused,
//   - every backend is a loopback plaintext listener, matching the Caddyfile.
//
// The routes and upstreams are taken from deploy/Caddyfile; only the ephemeral
// test ports are substituted.

type proxyRoute struct {
	host  string
	proxy *httputil.ReverseProxy
}

func placeholderDefault(address string) string {
	// {$RPG_PORTAL_DOMAIN:portal.example.com}
	if strings.HasPrefix(address, "{$") && strings.HasSuffix(address, "}") {
		inner := strings.TrimSuffix(strings.TrimPrefix(address, "{$"), "}")
		if _, value, ok := strings.Cut(inner, ":"); ok {
			return value
		}
		return inner
	}
	return address
}

func startBackend(t *testing.T, handler http.Handler) (string, func()) {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	address := listener.Addr().String()
	tcp, ok := listener.Addr().(*net.TCPAddr)
	if !ok || !tcp.IP.IsLoopback() {
		t.Fatalf("backend listener %s is not loopback", address)
	}
	server := &http.Server{Handler: handler, ReadHeaderTimeout: 5 * time.Second}
	go func() {
		_ = server.Serve(listener)
	}()
	return address, func() {
		_ = server.Close()
	}
}

func startTLSFront(t *testing.T, cert testCertificate, routes []proxyRoute) (string, func()) {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	byHost := map[string]*httputil.ReverseProxy{}
	for _, route := range routes {
		byHost[route.host] = route.proxy
	}
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		host := r.Host
		if withoutPort, _, err := net.SplitHostPort(host); err == nil {
			host = withoutPort
		}
		proxy, ok := byHost[host]
		if !ok {
			http.NotFound(w, r)
			return
		}
		proxy.ServeHTTP(w, r)
	})
	server := &http.Server{Handler: handler, ReadHeaderTimeout: 5 * time.Second}
	go func() {
		_ = server.ServeTLS(listener, cert.CertPath, cert.KeyPath)
	}()
	return listener.Addr().String(), func() {
		_ = server.Close()
	}
}

func newReverseProxy(t *testing.T, upstream string) *httputil.ReverseProxy {
	t.Helper()
	target, err := url.Parse("http://" + upstream)
	if err != nil {
		t.Fatal(err)
	}
	proxy := httputil.NewSingleHostReverseProxy(target)
	proxy.ErrorHandler = func(w http.ResponseWriter, _ *http.Request, err error) {
		http.Error(w, err.Error(), http.StatusBadGateway)
	}
	return proxy
}

func buildHarness(t *testing.T) (proxyAddress string, hosts map[string]string, cert testCertificate, stop func()) {
	t.Helper()
	cfg, _ := loadCaddyfile(t)
	if _, err := LoopbackUpstreams(cfg); err != nil {
		t.Fatalf("Caddyfile is not loopback-only: %v", err)
	}

	cert, err := generateTestCertificate(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}

	portalAddr, stopPortal := startBackend(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"status":"ok","service":"portal-ok"}`)
	}))
	gameAddr, stopGame := startBackend(t, wsEchoBackend(echoLoop))

	var routes []proxyRoute
	hosts = map[string]string{}
	for _, site := range cfg.Sites {
		host := placeholderDefault(site.Addresses[0])
		upstream, err := SiteUpstream(&site)
		if err != nil {
			t.Fatalf("site %v: %v", site.Addresses, err)
		}
		backend := portalAddr
		if upstream == "127.0.0.1:9100" {
			backend = gameAddr
		}
		hosts[host] = backend
		routes = append(routes, proxyRoute{host: host, proxy: newReverseProxy(t, backend)})
	}

	proxyAddress, stopProxy := startTLSFront(t, cert, routes)
	stop = func() {
		stopProxy()
		stopGame()
		stopPortal()
	}
	return proxyAddress, hosts, cert, stop
}

func hostForUpstream(t *testing.T, cfg *Config, upstream string) string {
	t.Helper()
	for _, site := range cfg.Sites {
		candidate, err := SiteUpstream(&site)
		if err != nil {
			t.Fatal(err)
		}
		if candidate == upstream {
			return placeholderDefault(site.Addresses[0])
		}
	}
	t.Fatalf("no site routes to %s", upstream)
	return ""
}

func TestWSSAcceptedThroughLocalTLSProxy(t *testing.T) {
	proxyAddress, _, cert, stop := buildHarness(t)
	defer stop()
	cfg, _ := loadCaddyfile(t)
	gameHost := hostForUpstream(t, cfg, "127.0.0.1:9100")

	tlsDial := func(network, address string) (net.Conn, error) {
		raw, err := net.Dial(network, address)
		if err != nil {
			return nil, err
		}
		conn := tls.Client(raw, &tls.Config{
			RootCAs:    cert.Pool,
			ServerName: "localhost",
			MinVersion: tls.VersionTLS12,
		})
		if err := conn.Handshake(); err != nil {
			raw.Close()
			return nil, err
		}
		return conn, nil
	}

	conn, reader, err := wsClient("tcp", proxyAddress, gameHost, "/ws", tlsDial)
	if err != nil {
		t.Fatalf("WSS upgrade through TLS proxy: %v", err)
	}
	defer conn.Close()

	if err := writeWSFrame(conn, 0x1, []byte("hello"), true); err != nil {
		t.Fatal(err)
	}
	opcode, payload, err := readWSFrame(reader)
	if err != nil {
		t.Fatal(err)
	}
	if opcode != 0x1 || string(payload) != "echo:hello" {
		t.Fatalf("echo = opcode %d payload %q, want text echo:hello", opcode, payload)
	}
	_ = writeWSFrame(conn, 0x8, []byte{0x03, 0xe8}, true)
}

func TestHTTPSPortalThroughLocalTLSProxy(t *testing.T) {
	proxyAddress, _, cert, stop := buildHarness(t)
	defer stop()
	cfg, _ := loadCaddyfile(t)
	portalHost := hostForUpstream(t, cfg, "127.0.0.1:8081")

	client := &http.Client{
		Timeout: 10 * time.Second,
		Transport: &http.Transport{TLSClientConfig: &tls.Config{
			RootCAs:    cert.Pool,
			ServerName: "localhost",
			MinVersion: tls.VersionTLS12,
		}},
	}
	request, err := http.NewRequest(http.MethodGet, "https://"+proxyAddress+"/health", nil)
	if err != nil {
		t.Fatal(err)
	}
	request.Host = portalHost
	response, err := client.Do(request)
	if err != nil {
		t.Fatalf("HTTPS portal request: %v", err)
	}
	defer response.Body.Close()
	body, _ := io.ReadAll(response.Body)
	if response.StatusCode != http.StatusOK {
		t.Fatalf("portal status = %d: %s", response.StatusCode, body)
	}
	if !strings.Contains(string(body), "portal-ok") {
		t.Fatalf("portal body = %q, want the test backend response", body)
	}
}

func TestPlaintextRejectedOnPublicTLSPort(t *testing.T) {
	proxyAddress, hosts, _, stop := buildHarness(t)
	defer stop()
	host := "portal.example.com"
	for candidate := range hosts {
		host = candidate
		break
	}

	conn, err := net.Dial("tcp", proxyAddress)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := fmt.Fprintf(conn, "GET / HTTP/1.1\r\nHost: %s\r\n\r\n", host); err != nil {
		t.Fatal(err)
	}
	response, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		// A closed connection is a rejection too.
		return
	}
	defer response.Body.Close()
	if response.StatusCode == http.StatusOK || response.StatusCode == http.StatusSwitchingProtocols {
		t.Fatalf("plaintext request was proxied with status %d", response.StatusCode)
	}
	if response.StatusCode < 400 {
		t.Fatalf("plaintext status = %d, want a 4xx rejection", response.StatusCode)
	}
}

func TestConfiguredUpstreamsAreLoopbackPlaintext(t *testing.T) {
	cfg, _ := loadCaddyfile(t)
	upstreams, err := LoopbackUpstreams(cfg)
	if err != nil {
		t.Fatal(err)
	}
	for _, upstream := range upstreams {
		host, port, err := net.SplitHostPort(upstream)
		if err != nil {
			t.Fatal(err)
		}
		ip := net.ParseIP(host)
		if !strings.EqualFold(host, "localhost") && (ip == nil || !ip.IsLoopback()) {
			t.Errorf("upstream %s is not loopback", upstream)
		}
		if port == "443" || port == "80" {
			t.Errorf("upstream %s looks like a public TLS endpoint", upstream)
		}
	}
}
