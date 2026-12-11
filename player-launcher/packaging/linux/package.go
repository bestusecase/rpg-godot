// Package linuxpkg carries the Linux desktop identity of the launcher: the
// Fyne application ID and the icon source that both the window and the
// installed hicolor icon use, so they cannot drift apart.
package linuxpkg

import _ "embed"

// AppID is the Fyne application ID. The desktop entry file name, its Icon and
// its StartupWMClass are all this value.
const AppID = "fun.ravine.rpg"

// IconSVG is the committed launcher icon source. install.sh installs this exact
// file into the hicolor theme.
//
//go:embed fun.ravine.rpg.svg
var IconSVG []byte
