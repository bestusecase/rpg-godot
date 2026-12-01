// Package manifest reads and stamps the content manifest used by the deploy
// worker. It never validates gameplay data; the Godot CLI remains the source
// of truth for that.
package manifest

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
)

// Info is the deploy-relevant metadata from a content manifest.
type Info struct {
	ContentVersion string
	SourceCommit   string
}

// Read decodes the top-level metadata of a manifest.
func Read(path string) (Info, error) {
	document, err := readObject(path)
	if err != nil {
		return Info{}, err
	}

	version, ok := document["content_version"].(string)
	if !ok || version == "" {
		return Info{}, fmt.Errorf("manifest %q has no non-empty content_version", path)
	}
	sourceCommit, _ := document["source_commit"].(string)
	return Info{ContentVersion: version, SourceCommit: sourceCommit}, nil
}

// Stamp rewrites source_commit with the candidate commit before validation.
// The document is replaced atomically so a concurrent reader never sees a
// half-written manifest.
func Stamp(path, commit string) error {
	document, err := readObject(path)
	if err != nil {
		return err
	}
	document["source_commit"] = commit

	data, err := json.MarshalIndent(document, "", "\t")
	if err != nil {
		return fmt.Errorf("encode manifest %q: %w", path, err)
	}
	data = append(data, '\n')

	temporary, err := os.CreateTemp(filepath.Dir(path), ".manifest-*.tmp")
	if err != nil {
		return fmt.Errorf("create temporary manifest: %w", err)
	}
	temporaryPath := temporary.Name()
	if _, err := temporary.Write(data); err != nil {
		_ = temporary.Close()
		_ = os.Remove(temporaryPath)
		return fmt.Errorf("write temporary manifest: %w", err)
	}
	if err := temporary.Sync(); err != nil {
		_ = temporary.Close()
		_ = os.Remove(temporaryPath)
		return fmt.Errorf("sync temporary manifest: %w", err)
	}
	if err := temporary.Close(); err != nil {
		_ = os.Remove(temporaryPath)
		return fmt.Errorf("close temporary manifest: %w", err)
	}
	if err := os.Rename(temporaryPath, path); err != nil {
		_ = os.Remove(temporaryPath)
		return fmt.Errorf("replace manifest: %w", err)
	}
	return nil
}

func readObject(path string) (map[string]any, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read manifest %q: %w", path, err)
	}
	document := map[string]any{}
	if err := json.Unmarshal(data, &document); err != nil {
		return nil, fmt.Errorf("parse manifest %q: %w", path, err)
	}
	return document, nil
}
