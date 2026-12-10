//go:build !windows

package deploy

import (
	"os"
	"syscall"
)

// fileOwner returns the owning uid/gid so a restored database keeps the auth
// service's access instead of becoming root-only after a sudo deploy.
func fileOwner(path string) (int, int, bool) {
	info, err := os.Stat(path)
	if err != nil {
		return 0, 0, false
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, 0, false
	}
	return int(stat.Uid), int(stat.Gid), true
}

func applyOwner(path string, uid, gid int) error {
	return os.Chown(path, uid, gid)
}
