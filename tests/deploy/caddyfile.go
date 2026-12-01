package deploytest

// A deliberately small, strict parser for the subset of the Caddyfile syntax
// used by deploy/Caddyfile. It is not a general Caddyfile adapter. It exists so
// the repository can assert that its checked-in proxy configuration is
// loopback-only, TLS-enabled, WebSocket-capable, and webhook-free without
// requiring Caddy to be installed on every developer machine or CI runner.
//
// The parser still refuses unknown syntax instead of silently skipping it:
// unterminated blocks, unmatched braces, and directives outside a site are
// errors. Tests compare the normalized tree against a golden file so any
// change to the proxy surface is reviewed.

import (
	"bufio"
	"fmt"
	"os"
	"strings"
)

// Directive is one Caddyfile directive with optional nested block.
type Directive struct {
	Name  string
	Args  []string
	Block []Directive
	Line  int
}

// Site is one site block: one or more addresses and its directives.
type Site struct {
	Addresses  []string
	Directives []Directive
	Line       int
}

// Config is a parsed Caddyfile.
type Config struct {
	Global []Directive
	Sites  []Site
}

type token struct {
	text string
	line int
	bol  bool // first token on its line
	open bool // block-opening brace
	shut bool // block-closing brace
}

func tokenize(source string) ([]token, error) {
	var tokens []token
	line := 1
	bol := true
	inComment := false

	for i := 0; i < len(source); {
		c := source[i]

		if c == '\n' {
			line++
			bol = true
			inComment = false
			i++
			continue
		}
		if c == '\r' {
			i++
			continue
		}
		if inComment {
			i++
			continue
		}
		if c == '#' {
			inComment = true
			i++
			continue
		}
		if c == ' ' || c == '\t' {
			i++
			continue
		}
		if c == '"' {
			startLine := line
			i++
			var b strings.Builder
			closed := false
			for i < len(source) {
				ch := source[i]
				if ch == '\\' && i+1 < len(source) {
					b.WriteByte(source[i+1])
					i += 2
					continue
				}
				if ch == '"' {
					i++
					closed = true
					break
				}
				if ch == '\n' {
					line++
				}
				b.WriteByte(ch)
				i++
			}
			if !closed {
				return nil, fmt.Errorf("line %d: unterminated quoted string", startLine)
			}
			tokens = append(tokens, token{text: b.String(), line: startLine, bol: bol})
			bol = false
			continue
		}
		if c == '{' {
			// A brace followed by more content on the same line is a Caddy
			// placeholder such as {remote_host} or {$ENV:default}. A lone
			// brace starts a block.
			j := i + 1
			for j < len(source) && (source[j] == ' ' || source[j] == '\t') {
				j++
			}
			if j >= len(source) || source[j] == '\n' || source[j] == '\r' {
				tokens = append(tokens, token{text: "{", line: line, bol: bol, open: true})
				bol = false
				i++
				continue
			}
			depth := 1
			start := i
			i++
			for i < len(source) && depth > 0 {
				switch source[i] {
				case '{':
					depth++
				case '}':
					depth--
				}
				if source[i] == '\n' {
					return nil, fmt.Errorf("line %d: unterminated placeholder", line)
				}
				i++
			}
			if depth != 0 {
				return nil, fmt.Errorf("line %d: unterminated placeholder", line)
			}
			tokens = append(tokens, token{text: source[start:i], line: line, bol: bol})
			bol = false
			continue
		}
		if c == '}' {
			tokens = append(tokens, token{text: "}", line: line, bol: bol, shut: true})
			bol = false
			i++
			continue
		}

		start := i
		for i < len(source) {
			ch := source[i]
			if ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' || ch == '#' ||
				ch == '{' || ch == '}' || ch == '"' {
				break
			}
			i++
		}
		if i == start {
			return nil, fmt.Errorf("line %d: unexpected character %q", line, c)
		}
		tokens = append(tokens, token{text: source[start:i], line: line, bol: bol})
		bol = false
	}

	return tokens, nil
}

type parser struct {
	tokens []token
	pos    int
}

func (p *parser) peek() (token, bool) {
	if p.pos >= len(p.tokens) {
		return token{}, false
	}
	return p.tokens[p.pos], true
}

func (p *parser) take() (token, bool) {
	t, ok := p.peek()
	if ok {
		p.pos++
	}
	return t, ok
}

func Parse(source string) (*Config, error) {
	tokens, err := tokenize(source)
	if err != nil {
		return nil, err
	}
	if len(tokens) == 0 {
		return nil, fmt.Errorf("empty Caddyfile")
	}

	p := &parser{tokens: tokens}
	cfg := &Config{}

	if first, _ := p.peek(); first.open && first.bol {
		p.take()
		block, err := p.parseBlock()
		if err != nil {
			return nil, err
		}
		cfg.Global = block
	}

	for {
		t, ok := p.peek()
		if !ok {
			break
		}
		if t.shut {
			return nil, fmt.Errorf("line %d: unexpected closing brace", t.line)
		}
		if t.open {
			return nil, fmt.Errorf("line %d: site is missing an address", t.line)
		}

		site := Site{Line: t.line}
		for {
			addr, ok := p.take()
			if !ok {
				return nil, fmt.Errorf("line %d: site is missing a block", site.Line)
			}
			if addr.open {
				break
			}
			if addr.shut {
				return nil, fmt.Errorf("line %d: unexpected closing brace in site address", addr.line)
			}
			site.Addresses = append(site.Addresses, addr.text)
		}
		if len(site.Addresses) == 0 {
			return nil, fmt.Errorf("line %d: site is missing an address", site.Line)
		}
		block, err := p.parseBlock()
		if err != nil {
			return nil, err
		}
		site.Directives = block
		cfg.Sites = append(cfg.Sites, site)
	}

	if len(cfg.Sites) == 0 {
		return nil, fmt.Errorf("no site blocks")
	}
	return cfg, nil
}

func (p *parser) parseBlock() ([]Directive, error) {
	var directives []Directive
	for {
		t, ok := p.take()
		if !ok {
			return nil, fmt.Errorf("unterminated block")
		}
		if t.shut {
			return directives, nil
		}
		if t.open {
			return nil, fmt.Errorf("line %d: unexpected opening brace", t.line)
		}

		directive := Directive{Name: t.text, Line: t.line}
		for {
			next, ok := p.peek()
			if !ok {
				directives = append(directives, directive)
				return directives, nil
			}
			if next.open {
				p.take()
				block, err := p.parseBlock()
				if err != nil {
					return nil, err
				}
				directive.Block = block
				break
			}
			if next.shut || next.bol {
				break
			}
			p.take()
			directive.Args = append(directive.Args, next.text)
		}
		directives = append(directives, directive)
	}
}

// ParseFile reads and parses path.
func ParseFile(path string) (*Config, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()

	var b strings.Builder
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for scanner.Scan() {
		b.WriteString(scanner.Text())
		b.WriteByte('\n')
	}
	if err := scanner.Err(); err != nil {
		return nil, err
	}
	cfg, err := Parse(b.String())
	if err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return cfg, nil
}

// Normalized renders the parsed tree with a stable indentation for golden
// comparison.
func (c *Config) Normalized() string {
	var b strings.Builder
	if len(c.Global) > 0 {
		b.WriteString("global\n")
		writeDirectives(&b, c.Global, 1)
	}
	for _, site := range c.Sites {
		b.WriteString("site ")
		b.WriteString(strings.Join(site.Addresses, " "))
		b.WriteString("\n")
		writeDirectives(&b, site.Directives, 1)
	}
	return b.String()
}

func writeDirectives(b *strings.Builder, directives []Directive, depth int) {
	indent := strings.Repeat("  ", depth)
	for _, directive := range directives {
		b.WriteString(indent)
		b.WriteString(directive.Name)
		if len(directive.Args) > 0 {
			b.WriteString(" ")
			b.WriteString(strings.Join(directive.Args, " "))
		}
		b.WriteString("\n")
		writeDirectives(b, directive.Block, depth+1)
	}
}

// Walk visits every directive, including nested ones. path contains the
// enclosing directive names.
func (c *Config) Walk(fn func(path []string, directive Directive)) {
	var walk func(path []string, directives []Directive)
	walk = func(path []string, directives []Directive) {
		for _, directive := range directives {
			fn(path, directive)
			walk(append(path, directive.Name), directive.Block)
		}
	}
	walk(nil, c.Global)
	for _, site := range c.Sites {
		walk(nil, site.Directives)
	}
}

// SiteByAddress returns the site whose addresses contain address.
func (c *Config) SiteByAddress(address string) *Site {
	for i := range c.Sites {
		for _, candidate := range c.Sites[i].Addresses {
			if candidate == address {
				return &c.Sites[i]
			}
		}
	}
	return nil
}

// Find returns the first directive with name in the list.
func Find(directives []Directive, name string) *Directive {
	for i := range directives {
		if directives[i].Name == name {
			return &directives[i]
		}
	}
	return nil
}

// FindAll returns every directive with name in the list.
func FindAll(directives []Directive, name string) []Directive {
	var found []Directive
	for _, directive := range directives {
		if directive.Name == name {
			found = append(found, directive)
		}
	}
	return found
}
