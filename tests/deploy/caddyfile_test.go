package deploytest

import (
	"flag"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

var update = flag.Bool("update", false, "rewrite golden files")

func repoFile(t *testing.T, rel ...string) string {
	t.Helper()
	path := filepath.Join(append([]string{"..", ".."}, rel...)...)
	absolute, err := filepath.Abs(path)
	if err != nil {
		t.Fatal(err)
	}
	return absolute
}

func loadCaddyfile(t *testing.T) (*Config, string) {
	t.Helper()
	path := repoFile(t, "deploy", "Caddyfile")
	cfg, err := ParseFile(path)
	if err != nil {
		t.Fatalf("parse Caddyfile: %v", err)
	}
	return cfg, path
}

func TestCaddyfileGolden(t *testing.T) {
	cfg, _ := loadCaddyfile(t)
	got := cfg.Normalized()

	goldenPath := filepath.Join("testdata", "Caddyfile.golden")
	if *update {
		if err := os.MkdirAll("testdata", 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(goldenPath, []byte(got), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	want, err := os.ReadFile(goldenPath)
	if err != nil {
		t.Fatalf("read golden (run go test -update): %v", err)
	}
	if string(want) != got {
		t.Fatalf("Caddyfile shape changed.\n--- want ---\n%s\n--- got ---\n%s", want, got)
	}
}

func TestCaddyfileOnlyLoopbackUpstreams(t *testing.T) {
	cfg, _ := loadCaddyfile(t)
	upstreams, err := LoopbackUpstreams(cfg)
	if err != nil {
		t.Fatalf("non-loopback upstream: %v", err)
	}
	want := map[string]bool{"127.0.0.1:8081": false, "127.0.0.1:9100": false}
	for _, upstream := range upstreams {
		if _, ok := want[upstream]; !ok {
			t.Errorf("unexpected public backend %q", upstream)
		}
		want[upstream] = true
	}
	for upstream, seen := range want {
		if !seen {
			t.Errorf("missing backend %q", upstream)
		}
	}
}

func TestCaddyfileSitesAreAutomaticHTTPS(t *testing.T) {
	cfg, _ := loadCaddyfile(t)
	if len(cfg.Sites) != 2 {
		t.Fatalf("got %d site blocks, want 2", len(cfg.Sites))
	}
	for _, site := range cfg.Sites {
		for _, address := range site.Addresses {
			if strings.HasPrefix(address, "http://") || strings.HasSuffix(address, ":80") {
				t.Errorf("site %q disables automatic HTTPS", address)
			}
			if !strings.HasPrefix(address, "{$RPG_") {
				t.Errorf("site address %q is not an operator-set domain placeholder", address)
			}
		}
		tls := Find(site.Directives, "tls")
		if tls == nil {
			t.Errorf("site %v has no tls directive", site.Addresses)
			continue
		}
		protocols := Find(tls.Block, "protocols")
		if protocols == nil || !containsPair(protocols.Args, "tls1.2", "tls1.3") {
			t.Errorf("site %v must pin TLS 1.2/1.3, got %+v", site.Addresses, protocols)
		}
	}
	if Find(cfg.Global, "auto_https") != nil {
		t.Error("auto_https override is forbidden")
	}
}

func TestCaddyfilePortalIsAPIOnlyWithNoWebhook(t *testing.T) {
	cfg, _ := loadCaddyfile(t)
	site := cfg.SiteByAddress("{$RPG_PORTAL_DOMAIN:portal.example.com}")
	if site == nil {
		t.Fatal("portal site not found")
	}
	upstream, err := SiteUpstream(site)
	if err != nil {
		t.Fatal(err)
	}
	if upstream != "127.0.0.1:8081" {
		t.Errorf("portal upstream = %q, want 127.0.0.1:8081", upstream)
	}
	if Find(site.Directives, "encode") == nil {
		t.Error("portal should compress API responses")
	}
	hsts := Find(site.Directives, "header")
	if hsts == nil {
		t.Fatal("portal has no header directive")
	}
	if !hasHeader(hsts.Block, "Strict-Transport-Security") {
		t.Error("portal is missing Strict-Transport-Security")
	}

	var webhookRespond *Directive
	for i := range site.Directives {
		if site.Directives[i].Name == "respond" {
			webhookRespond = &site.Directives[i]
			break
		}
	}
	if webhookRespond == nil {
		t.Fatal("portal must explicitly refuse webhook paths")
	}
	if len(webhookRespond.Args) == 0 || webhookRespond.Args[0] != "@deploy_webhook" {
		t.Fatalf("portal respond matcher = %v, want @deploy_webhook", webhookRespond.Args)
	}
	var matcherArgs []string
	for _, directive := range site.Directives {
		if directive.Name == "@deploy_webhook" {
			matcherArgs = directive.Args
		}
	}
	for _, prefix := range []string{"/webhook*", "/deploy*", "/hooks*"} {
		if !containsExact(matcherArgs, prefix) {
			t.Errorf("webhook matcher is missing %q: %v", prefix, matcherArgs)
		}
	}
}

func TestCaddyfileGameIsWebSocketReady(t *testing.T) {
	cfg, _ := loadCaddyfile(t)
	site := cfg.SiteByAddress("{$RPG_GAME_DOMAIN:game.example.com}")
	if site == nil {
		t.Fatal("game site not found")
	}
	upstream, err := SiteUpstream(site)
	if err != nil {
		t.Fatal(err)
	}
	if upstream != "127.0.0.1:9100" {
		t.Errorf("game upstream = %q, want 127.0.0.1:9100", upstream)
	}
	proxy := Find(site.Directives, "reverse_proxy")
	if proxy == nil {
		t.Fatal("game site has no reverse_proxy")
	}
	headers := FindAll(proxy.Block, "header_up")
	seen := map[string]bool{}
	for _, header := range headers {
		if len(header.Args) >= 1 {
			seen[header.Args[0]] = true
		}
	}
	if !seen["Upgrade"] || !seen["Connection"] {
		t.Errorf("game proxy must forward Upgrade and Connection, got %v", seen)
	}
	flush := Find(proxy.Block, "flush_interval")
	if flush == nil || len(flush.Args) != 1 || flush.Args[0] != "-1" {
		t.Errorf("game proxy must stream with flush_interval -1")
	}
	if delay := Find(proxy.Block, "stream_close_delay"); delay == nil {
		t.Error("game proxy must keep tunnels across a reload")
	}
	transport := Find(proxy.Block, "transport")
	if transport == nil || len(transport.Args) == 0 || transport.Args[0] != "http" {
		t.Fatal("game proxy needs an explicit http transport")
	}
	responseTimeout := Find(transport.Block, "response_header_timeout")
	if responseTimeout == nil || responseTimeout.Args[0] != "0" {
		t.Errorf("game proxy must not time out the upgrade header")
	}
	read := Find(transport.Block, "read_timeout")
	write := Find(transport.Block, "write_timeout")
	if read == nil || read.Args[0] != "0" {
		t.Error("game transport must not cut idle WebSocket reads")
	}
	if write == nil || write.Args[0] != "0" {
		t.Error("game transport must not cut idle WebSocket writes")
	}
}

func TestCaddyfileAdminAPIIsLoopback(t *testing.T) {
	cfg, _ := loadCaddyfile(t)
	admin := Find(cfg.Global, "admin")
	if admin == nil || len(admin.Args) != 1 {
		t.Fatalf("global admin must be set explicitly, got %+v", admin)
	}
	host, _, err := net.SplitHostPort(admin.Args[0])
	if err != nil {
		t.Fatalf("admin address %q: %v", admin.Args[0], err)
	}
	if ip := net.ParseIP(host); ip == nil || !ip.IsLoopback() {
		t.Errorf("Caddy admin API %q must be loopback-only", admin.Args[0])
	}
	if Find(cfg.Global, "email") == nil {
		t.Error("global email is required for ACME account registration")
	}
}

func TestLoopbackUpstreamsRejectsPublicBackend(t *testing.T) {
	cfg, err := Parse(`
example.com {
	reverse_proxy 0.0.0.0:9100
}
`)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := LoopbackUpstreams(cfg); err == nil {
		t.Fatal("0.0.0.0 backend was accepted")
	}
}

func TestCaddyValidateWhenInstalled(t *testing.T) {
	caddy, err := exec.LookPath("caddy")
	if err != nil {
		t.Skip("caddy is not installed; the strict parser tests cover the checked-in config")
	}
	path := repoFile(t, "deploy", "Caddyfile")
	output, err := exec.Command(caddy, "validate", "--config", path, "--adapter", "caddyfile").CombinedOutput()
	if err != nil {
		t.Fatalf("caddy validate: %v\n%s", err, output)
	}
}

func containsPair(args []string, first, second string) bool {
	return containsExact(args, first) && containsExact(args, second)
}

func containsExact(args []string, want string) bool {
	for _, arg := range args {
		if arg == want {
			return true
		}
	}
	return false
}

func hasHeader(directives []Directive, name string) bool {
	for _, directive := range directives {
		if directive.Name == name {
			return true
		}
		if len(directive.Args) >= 1 && directive.Args[0] == name {
			return true
		}
	}
	return false
}
