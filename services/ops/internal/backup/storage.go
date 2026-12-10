package backup

import (
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Object is one stored backup object.
type Object struct {
	Name         string
	Size         int64
	LastModified time.Time
}

// Destination is the off-site object store abstraction. Production uses an
// S3-compatible bucket; tests and local rehearsal use a directory. Names are
// flat file names, never absolute paths or names containing "..".
type Destination interface {
	// Name is a human-readable destination description for reports.
	Name() string
	// Put copies a local file into the store.
	Put(ctx context.Context, localPath, name string) error
	// Get copies a stored object to a local path.
	Get(ctx context.Context, name, localPath string) error
	// List returns objects whose names start with prefix.
	List(ctx context.Context, prefix string) ([]Object, error)
	// Remove deletes one object. Removing a missing object is not an error.
	Remove(ctx context.Context, name string) error
}

// LocalDestination stores backups in a local directory. It is the test and
// rehearsal implementation; production should point at an S3-compatible
// bucket so a lost VPS does not lose its backups.
type LocalDestination struct {
	dir string
}

// NewLocalDestination creates (or reuses) the directory.
func NewLocalDestination(dir string) (*LocalDestination, error) {
	dir = strings.TrimSpace(dir)
	if dir == "" {
		return nil, fmt.Errorf("backup local directory is not configured")
	}
	absolute, err := filepath.Abs(dir)
	if err != nil {
		return nil, fmt.Errorf("resolve backup local directory: %w", err)
	}
	if err := os.MkdirAll(absolute, 0o750); err != nil {
		return nil, fmt.Errorf("create backup local directory: %w", err)
	}
	return &LocalDestination{dir: absolute}, nil
}

func (d *LocalDestination) Name() string { return "local:" + d.dir }

func (d *LocalDestination) Put(_ context.Context, localPath, name string) error {
	if err := validateObjectName(name); err != nil {
		return err
	}
	target := filepath.Join(d.dir, name)
	if err := copyFileAtomic(localPath, target, 0o600); err != nil {
		return fmt.Errorf("store backup %s: %w", name, err)
	}
	return nil
}

func (d *LocalDestination) Get(_ context.Context, name, localPath string) error {
	if err := validateObjectName(name); err != nil {
		return err
	}
	source := filepath.Join(d.dir, name)
	if err := copyFileAtomic(source, localPath, 0o600); err != nil {
		return fmt.Errorf("fetch backup %s: %w", name, err)
	}
	return nil
}

func (d *LocalDestination) List(_ context.Context, prefix string) ([]Object, error) {
	entries, err := os.ReadDir(d.dir)
	if err != nil {
		return nil, fmt.Errorf("list backup directory: %w", err)
	}
	objects := make([]Object, 0, len(entries))
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasPrefix(entry.Name(), prefix) {
			continue
		}
		info, err := entry.Info()
		if err != nil {
			return nil, fmt.Errorf("stat backup %s: %w", entry.Name(), err)
		}
		objects = append(objects, Object{
			Name:         entry.Name(),
			Size:         info.Size(),
			LastModified: info.ModTime().UTC(),
		})
	}
	return objects, nil
}

func (d *LocalDestination) Remove(_ context.Context, name string) error {
	if err := validateObjectName(name); err != nil {
		return err
	}
	err := os.Remove(filepath.Join(d.dir, name))
	if err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("remove backup %s: %w", name, err)
	}
	return nil
}

func validateObjectName(name string) error {
	name = strings.TrimSpace(name)
	if name == "" {
		return fmt.Errorf("backup object name is empty")
	}
	if name != filepath.Base(name) || strings.Contains(name, "..") {
		return fmt.Errorf("invalid backup object name %q", name)
	}
	return nil
}

func copyFileAtomic(source, target string, mode os.FileMode) error {
	input, err := os.Open(source)
	if err != nil {
		return err
	}
	defer input.Close()

	if err := os.MkdirAll(filepath.Dir(target), 0o750); err != nil {
		return err
	}
	temporary, err := os.CreateTemp(filepath.Dir(target), "."+filepath.Base(target)+".tmp-*")
	if err != nil {
		return err
	}
	temporaryPath := temporary.Name()
	cleanup := func() {
		_ = temporary.Close()
		_ = os.Remove(temporaryPath)
	}
	if _, err := io.Copy(temporary, input); err != nil {
		cleanup()
		return err
	}
	if err := temporary.Chmod(mode); err != nil {
		cleanup()
		return err
	}
	if err := temporary.Sync(); err != nil {
		cleanup()
		return err
	}
	if err := temporary.Close(); err != nil {
		_ = os.Remove(temporaryPath)
		return err
	}
	if err := os.Rename(temporaryPath, target); err != nil {
		_ = os.Remove(temporaryPath)
		return err
	}
	if directory, err := os.Open(filepath.Dir(target)); err == nil {
		_ = directory.Sync()
		_ = directory.Close()
	}
	return nil
}
