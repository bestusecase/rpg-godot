// Package gitrepo maintains a mirror clone and extracts immutable candidate
// trees from it. The deploy worker only reads Git; it never pushes.
package gitrepo

import (
	"archive/tar"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
)

// Branch is a remote branch name and its head commit.
type Branch struct {
	Name   string
	Commit string
}

// Repo is a local mirror of the deploy source repository.
type Repo struct {
	dir string
	url string
	git string
}

// Open ensures a mirror clone exists at dir and points at url. It clones on
// first use and verifies the existing repository on later runs.
func Open(ctx context.Context, dir, url string) (*Repo, error) {
	if dir == "" {
		return nil, errors.New("repository directory is empty")
	}
	if url == "" {
		return nil, errors.New("repository URL is empty")
	}
	url = normalizeURL(url)

	absolute, err := filepath.Abs(dir)
	if err != nil {
		return nil, fmt.Errorf("resolve repository directory: %w", err)
	}

	if _, err := os.Stat(filepath.Join(absolute, "HEAD")); errors.Is(err, os.ErrNotExist) {
		if entries, readErr := os.ReadDir(absolute); readErr == nil && len(entries) > 0 {
			return nil, fmt.Errorf("repository directory %q is not a Git repository", absolute)
		}
		if err := os.MkdirAll(filepath.Dir(absolute), 0o755); err != nil {
			return nil, fmt.Errorf("create repository parent: %w", err)
		}
		if _, err := run(ctx, "", "git", "clone", "--mirror", url, absolute); err != nil {
			return nil, fmt.Errorf("clone deploy repository: %w", err)
		}
	}

	repo := &Repo{dir: absolute, url: url, git: "git"}
	if _, err := repo.run(ctx, "rev-parse", "--git-dir"); err != nil {
		return nil, fmt.Errorf("open deploy repository %q: %w", absolute, err)
	}
	if _, err := repo.run(ctx, "remote", "set-url", "origin", url); err != nil {
		return nil, fmt.Errorf("configure deploy remote: %w", err)
	}
	return repo, nil
}

// Dir returns the absolute mirror directory.
func (r *Repo) Dir() string {
	return r.dir
}

// Fetch updates every mirrored ref and prunes deleted branches.
func (r *Repo) Fetch(ctx context.Context) error {
	if _, err := r.run(ctx, "fetch", "--prune", "origin"); err != nil {
		return fmt.Errorf("fetch deploy repository: %w", err)
	}
	return nil
}

// Resolve returns the full commit SHA for ref.
func (r *Repo) Resolve(ctx context.Context, ref string) (string, error) {
	output, err := r.run(ctx, "rev-parse", "--verify", ref+"^{commit}")
	if err != nil {
		return "", fmt.Errorf("resolve %s: %w", ref, err)
	}
	return strings.TrimSpace(output), nil
}

// Branches lists refs/heads entries whose short name starts with one of the
// prefixes. The excluded branch (normally main) is always skipped.
func (r *Repo) Branches(ctx context.Context, prefixes []string, exclude string) ([]Branch, error) {
	output, err := r.run(ctx, "for-each-ref", "--format=%(refname)%09%(objectname)", "refs/heads")
	if err != nil {
		return nil, fmt.Errorf("list deploy branches: %w", err)
	}

	branches := make([]Branch, 0)
	for _, line := range strings.Split(strings.TrimSpace(output), "\n") {
		if line == "" {
			continue
		}
		parts := strings.SplitN(line, "\t", 2)
		if len(parts) != 2 {
			continue
		}
		name := strings.TrimPrefix(parts[0], "refs/heads/")
		if name == exclude || name == parts[0] {
			continue
		}
		if !matchesPrefix(name, prefixes) {
			continue
		}
		branches = append(branches, Branch{Name: name, Commit: parts[1]})
	}
	sort.Slice(branches, func(i, j int) bool { return branches[i].Name < branches[j].Name })
	return branches, nil
}

// Extract writes the tracked tree for commit into dest. The destination is
// built in a unique temporary directory and renamed into place, so a reader
// never sees a partial tree. If another process already produced dest, the
// existing tree is kept.
func (r *Repo) Extract(ctx context.Context, commit, dest string) error {
	parent := filepath.Dir(dest)
	if err := os.MkdirAll(parent, 0o755); err != nil {
		return fmt.Errorf("create pack parent: %w", err)
	}
	temporary, err := os.MkdirTemp(parent, ".extract-*")
	if err != nil {
		return fmt.Errorf("create temporary pack directory: %w", err)
	}
	defer os.RemoveAll(temporary)
	// MkdirTemp creates 0700. The game server runs as a different user that
	// only shares the pack group, so it could not traverse the published pack
	// and content sync failed with content_unavailable. Make the pack
	// group-readable and traversable before it is renamed into place.
	if err := os.Chmod(temporary, 0o750); err != nil {
		return fmt.Errorf("set pack directory mode: %w", err)
	}

	archiveFile, err := os.CreateTemp(parent, ".archive-*.tar")
	if err != nil {
		return fmt.Errorf("create temporary archive: %w", err)
	}
	archivePath := archiveFile.Name()
	if err := archiveFile.Close(); err != nil {
		_ = os.Remove(archivePath)
		return fmt.Errorf("close temporary archive: %w", err)
	}
	defer os.Remove(archivePath)

	if _, err := r.run(ctx, "archive", "--format=tar", "--output", archivePath, commit); err != nil {
		return fmt.Errorf("archive commit %s: %w", commit, err)
	}

	stream, err := os.Open(archivePath)
	if err != nil {
		return fmt.Errorf("open archived commit %s: %w", commit, err)
	}
	extractErr := extractTar(stream, temporary)
	closeErr := stream.Close()
	if extractErr != nil {
		return fmt.Errorf("extract commit %s: %w", commit, extractErr)
	}
	if closeErr != nil {
		return fmt.Errorf("close archived commit %s: %w", commit, closeErr)
	}

	if err := os.Rename(temporary, dest); err != nil {
		if _, statErr := os.Stat(dest); statErr == nil {
			// Another worker won the race with the same immutable commit.
			return nil
		}
		return fmt.Errorf("publish extracted pack: %w", err)
	}
	return nil
}

// normalizeURL keeps remote URLs untouched but makes a local path absolute so
// later fetches do not resolve it relative to the mirror directory.
func normalizeURL(url string) string {
	if strings.Contains(url, "://") || strings.Contains(url, ":") {
		return url
	}
	if absolute, err := filepath.Abs(url); err == nil {
		return absolute
	}
	return url
}

func (r *Repo) run(ctx context.Context, args ...string) (string, error) {
	return run(ctx, r.dir, r.git, args...)
}

func run(ctx context.Context, dir, name string, args ...string) (string, error) {
	command := exec.CommandContext(ctx, name, args...)
	if dir != "" {
		command.Dir = dir
	}
	output, err := command.CombinedOutput()
	if err != nil {
		return string(output), fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), err, strings.TrimSpace(string(output)))
	}
	return string(output), nil
}

func matchesPrefix(name string, prefixes []string) bool {
	for _, prefix := range prefixes {
		if prefix != "" && strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}

func extractTar(reader io.Reader, root string) error {
	archive := tar.NewReader(reader)
	for {
		header, err := archive.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}

		target, err := safeJoin(root, header.Name)
		if err != nil {
			return err
		}
		switch header.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
		case tar.TypeReg:
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			file, err := os.OpenFile(target, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
			if err != nil {
				return err
			}
			_, copyErr := io.Copy(file, archive)
			closeErr := file.Close()
			if copyErr != nil {
				return copyErr
			}
			if closeErr != nil {
				return closeErr
			}
			if err := os.Chmod(target, header.FileInfo().Mode().Perm()); err != nil {
				return err
			}
		case tar.TypeSymlink:
			if filepath.IsAbs(header.Linkname) {
				return fmt.Errorf("archive contains absolute symlink %q", header.Name)
			}
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			if err := os.Symlink(header.Linkname, target); err != nil {
				return err
			}
		case tar.TypeLink:
			linkTarget, err := safeJoin(root, header.Linkname)
			if err != nil {
				return err
			}
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			if err := os.Link(linkTarget, target); err != nil {
				return err
			}
		}
	}
}

func safeJoin(root, name string) (string, error) {
	clean := filepath.Clean(filepath.FromSlash(name))
	if clean == "." {
		return root, nil
	}
	if filepath.IsAbs(clean) || clean == ".." || strings.HasPrefix(clean, ".."+string(filepath.Separator)) {
		return "", fmt.Errorf("archive path %q escapes the pack root", name)
	}
	return filepath.Join(root, clean), nil
}
