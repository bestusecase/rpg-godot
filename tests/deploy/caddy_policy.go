package deploytest

// Policy helpers shared by the Caddyfile tests and the local TLS/WSS harness.

import (
	"fmt"
	"net"
	"strings"
)

// LoopbackUpstreams returns every reverse_proxy upstream and fails when any is
// not a loopback host:port. This is the central assertion behind "backends bind
// to loopback and only Caddy is public".
func LoopbackUpstreams(cfg *Config) ([]string, error) {
	var upstreams []string
	var errs []string

	cfg.Walk(func(path []string, directive Directive) {
		if directive.Name != "reverse_proxy" {
			return
		}
		for _, arg := range directive.Args {
			if strings.HasPrefix(arg, "@") {
				continue
			}
			host, port, err := net.SplitHostPort(arg)
			if err != nil {
				errs = append(errs, fmt.Sprintf("line %d: %q is not host:port", directive.Line, arg))
				continue
			}
			ip := net.ParseIP(host)
			if !strings.EqualFold(host, "localhost") && (ip == nil || !ip.IsLoopback()) {
				errs = append(errs, fmt.Sprintf("line %d: upstream %q is not loopback", directive.Line, arg))
				continue
			}
			if port == "" {
				errs = append(errs, fmt.Sprintf("line %d: upstream %q has no port", directive.Line, arg))
				continue
			}
			upstreams = append(upstreams, arg)
		}
	})

	if len(errs) > 0 {
		return upstreams, fmt.Errorf("%s", strings.Join(errs, "; "))
	}
	if len(upstreams) == 0 {
		return nil, fmt.Errorf("no reverse_proxy upstreams")
	}
	return upstreams, nil
}

// SiteUpstream returns the single reverse_proxy upstream of site.
func SiteUpstream(site *Site) (string, error) {
	directive := Find(site.Directives, "reverse_proxy")
	if directive == nil {
		return "", fmt.Errorf("site has no reverse_proxy")
	}
	if len(directive.Args) != 1 {
		return "", fmt.Errorf("site has %d reverse_proxy arguments, want 1", len(directive.Args))
	}
	return directive.Args[0], nil
}
