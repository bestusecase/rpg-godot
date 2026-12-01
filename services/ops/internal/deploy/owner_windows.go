//go:build windows

package deploy

// fileOwner is a no-op on Windows, where the deploy path is not used by the
// Linux service units. It keeps the ops module cross-buildable.
func fileOwner(string) (int, int, bool) {
	return 0, 0, false
}

func applyOwner(string, int, int) error {
	return nil
}
