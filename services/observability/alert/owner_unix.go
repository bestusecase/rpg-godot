//go:build !windows

package alert

import (
	"os"
	"path/filepath"
	"syscall"
)

// inheritStateOwner keeps the ownership of a state file replaced by a root-run
// process. The ops deploy command runs as root, while auth and the timers run
// as rpg-godot; an atomic replace by root would otherwise leave alerts.json
// root:root and the next auth start would fail to read it. When the file does
// not exist yet, use the ownership of its directory so a newly created state
// file is readable by that service user too.
func inheritStateOwner(file *os.File, path string) {
	if os.Geteuid() != 0 {
		return
	}
	uid, gid, ok := stateOwner(path)
	if !ok {
		uid, gid, ok = stateOwner(filepath.Dir(path))
	}
	if ok {
		_ = file.Chown(uid, gid)
	}
}

func stateOwner(path string) (int, int, bool) {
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
