//go:build !fyne

package app

import (
	"context"
	"fmt"
	"io"
)

// guiCommand is unavailable in builds without the Fyne toolkit. The release
// build enables the `fyne` tag; the headless CLI and self-test never need a
// display or the X11/OpenGL development packages.
func guiCommand(_ context.Context, _ []string, _ Options, _ io.Writer, stderr io.Writer) int {
	fmt.Fprintln(stderr, "player-launcher: this build has no launcher window; rebuild with -tags fyne")
	return ExitUsage
}
