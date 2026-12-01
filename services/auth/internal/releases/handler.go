// Package releases serves the signed release manifest and its artifacts.
//
// The handler is deliberately a static, read-only view over an operator-owned
// directory. It never writes, lists directories, or follows a path outside
// that directory. Cache headers keep the small mutable manifest fresh while
// letting release artifacts be cached by the CDN/launcher.
package releases

import (
	"errors"
	"log/slog"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"strings"
)

// URLPrefix is where the portal mounts the release handler.
const URLPrefix = "/releases/"

const manifestName = "release-manifest.json"

// Handler serves files below Root under URLPrefix.
type Handler struct {
	root   string
	logger *slog.Logger
}

// New validates that root is a directory and returns a read-only handler.
func New(root string, logger *slog.Logger) (*Handler, error) {
	root = strings.TrimSpace(root)
	if root == "" {
		return nil, errors.New("release directory must not be empty")
	}
	absolute, err := filepath.Abs(root)
	if err != nil {
		return nil, err
	}
	info, err := os.Stat(absolute)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() {
		return nil, errors.New("release path is not a directory")
	}
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}
	return &Handler{root: absolute, logger: logger}, nil
}

// ServeHTTP serves GET and HEAD under /releases/.
func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}

	name, ok := RequestPath(r.URL.Path)
	if !ok {
		http.NotFound(w, r)
		return
	}
	full := filepath.Join(h.root, filepath.FromSlash(name))
	info, err := os.Stat(full)
	if err != nil || !info.Mode().IsRegular() {
		http.NotFound(w, r)
		return
	}
	file, err := os.Open(full)
	if err != nil {
		h.logger.Warn("open release file", "name", name, "error", err)
		http.Error(w, "release file unavailable", http.StatusInternalServerError)
		return
	}
	defer file.Close()

	setHeaders(w, name)
	http.ServeContent(w, r, info.Name(), info.ModTime(), file)
}

// RequestPath maps a request URL to a safe relative file name. It rejects
// empty paths, directory requests, and any traversal segment.
func RequestPath(urlPath string) (string, bool) {
	if !strings.HasPrefix(urlPath, URLPrefix) {
		return "", false
	}
	raw := strings.TrimPrefix(urlPath, URLPrefix)
	if raw == "" || strings.HasSuffix(raw, "/") {
		return "", false
	}
	for _, segment := range strings.Split(raw, "/") {
		if segment == "" || segment == "." || segment == ".." {
			return "", false
		}
	}
	cleaned := strings.TrimPrefix(path.Clean("/"+raw), "/")
	if cleaned == "" {
		return "", false
	}
	return cleaned, true
}

func setHeaders(w http.ResponseWriter, name string) {
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Type", contentType(name))
	if isMutable(name) {
		w.Header().Set("Cache-Control", "no-cache, max-age=0, must-revalidate")
	} else {
		w.Header().Set("Cache-Control", "public, max-age=3600")
	}
}

func isMutable(name string) bool {
	base := path.Base(name)
	return base == manifestName || strings.HasSuffix(name, ".sig") || strings.HasSuffix(name, ".sha256")
}

func contentType(name string) string {
	switch strings.ToLower(path.Ext(name)) {
	case ".json", ".sig":
		return "application/json"
	case ".exe":
		return "application/vnd.microsoft.portable-executable"
	case ".sha256", ".txt":
		return "text/plain; charset=utf-8"
	default:
		return "application/octet-stream"
	}
}
