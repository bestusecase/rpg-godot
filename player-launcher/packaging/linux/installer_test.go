package linuxpkg

import (
	"bytes"
	"encoding/xml"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"testing"
)

type sandbox struct {
	t       *testing.T
	pkg     string
	home    string
	fakeBin string
	calls   string
}

func newSandbox(t *testing.T) *sandbox {
	t.Helper()
	if runtime.GOOS != "linux" {
		t.Skip("installer is Linux only")
	}
	if _, err := exec.LookPath("bash"); err != nil {
		t.Skip("bash is not available")
	}
	root := t.TempDir()
	s := &sandbox{
		t:       t,
		pkg:     filepath.Join(root, "pkg"),
		home:    filepath.Join(root, "home"),
		fakeBin: filepath.Join(root, "fakebin"),
		calls:   filepath.Join(root, "calls.log"),
	}
	for _, dir := range []string{s.pkg, s.home, s.fakeBin} {
		mustMkdir(t, dir)
	}
	for _, name := range []string{"install.sh", "fun.ravine.rpg.desktop.in", "fun.ravine.rpg.svg"} {
		data, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		mustWrite(t, filepath.Join(s.pkg, name), data, 0o755)
	}
	s.setBinary("launcher build one")
	for _, tool := range []string{"update-desktop-database", "gtk-update-icon-cache"} {
		script := "#!/bin/sh\necho \"" + tool + " $*\" >> '" + s.calls + "'\n"
		mustWrite(t, filepath.Join(s.fakeBin, tool), []byte(script), 0o755)
	}
	return s
}

func (s *sandbox) setBinary(content string) {
	s.t.Helper()
	mustWrite(s.t, filepath.Join(s.pkg, "player-launcher"), []byte("#!/bin/sh\n# "+content+"\n"), 0o755)
}

func (s *sandbox) run(env map[string]string, args ...string) (string, error) {
	s.t.Helper()
	cmd := exec.Command("bash", append([]string{filepath.Join(s.pkg, "install.sh")}, args...)...)
	cmd.Dir = s.home
	cmd.Env = []string{
		"PATH=" + s.fakeBin + ":/usr/bin:/bin",
		"HOME=" + s.home,
		"LC_ALL=C",
	}
	for key, value := range env {
		cmd.Env = append(cmd.Env, key+"="+value)
	}
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	err := cmd.Run()
	return out.String(), err
}

func (s *sandbox) mustRun(env map[string]string, args ...string) string {
	s.t.Helper()
	out, err := s.run(env, args...)
	if err != nil {
		s.t.Fatalf("install.sh %v: %v\n%s", args, err, out)
	}
	return out
}

func mustMkdir(t *testing.T, dir string) {
	t.Helper()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
}

func mustWrite(t *testing.T, path string, data []byte, mode os.FileMode) {
	t.Helper()
	mustMkdir(t, filepath.Dir(path))
	if err := os.WriteFile(path, data, mode); err != nil {
		t.Fatal(err)
	}
}

func mustRead(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

// tree lists every file, directory and symlink under root, relative to root.
func tree(t *testing.T, root string) []string {
	t.Helper()
	var entries []string
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(root, path)
		if rel == "." {
			return nil
		}
		if entry.Type()&fs.ModeSymlink != 0 {
			target, _ := os.Readlink(path)
			rel += " -> " + target
		} else if entry.IsDir() {
			rel += "/"
		}
		entries = append(entries, rel)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	sort.Strings(entries)
	return entries
}

func desktopKeys(t *testing.T, path string) map[string]string {
	t.Helper()
	keys := map[string]string{}
	for _, line := range strings.Split(mustRead(t, path), "\n") {
		if key, value, ok := strings.Cut(line, "="); ok {
			keys[key] = value
		}
	}
	return keys
}

func TestInstallPlacesEveryFileUnderPrefix(t *testing.T) {
	s := newSandbox(t)
	prefix := filepath.Join(s.home, "root")
	out := s.mustRun(nil, "--prefix", prefix, "--command-link")

	managed := filepath.Join(prefix, "share/rpg-godot/launcher")
	want := []string{
		"bin/",
		"bin/player-launcher -> " + managed + "/player-launcher",
		"share/",
		"share/applications/",
		"share/applications/fun.ravine.rpg.desktop",
		"share/icons/",
		"share/icons/hicolor/",
		"share/icons/hicolor/scalable/",
		"share/icons/hicolor/scalable/apps/",
		"share/icons/hicolor/scalable/apps/fun.ravine.rpg.svg",
		"share/rpg-godot/",
		"share/rpg-godot/launcher/",
		"share/rpg-godot/launcher/.rpg-launcher-root",
		"share/rpg-godot/launcher/install.sh",
		"share/rpg-godot/launcher/player-launcher",
	}
	got := tree(t, prefix)
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("installed tree mismatch\ngot:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	for _, entry := range tree(t, s.home) {
		if !strings.HasPrefix(entry, "root") {
			t.Fatalf("install wrote outside the prefix: %s", entry)
		}
	}

	if mustRead(t, filepath.Join(prefix, "share/icons/hicolor/scalable/apps/fun.ravine.rpg.svg")) != string(IconSVG) {
		t.Fatal("installed icon differs from the embedded window icon")
	}
	info, err := os.Stat(filepath.Join(managed, "player-launcher"))
	if err != nil || info.Mode()&0o111 == 0 {
		t.Fatalf("launcher is not executable: %v %v", info, err)
	}
	if !strings.Contains(out, managed) {
		t.Fatalf("output must name the install location %q:\n%s", managed, out)
	}
	if !strings.Contains(out, filepath.Join(managed, "install.sh")+" --uninstall") {
		t.Fatalf("output must print the uninstall command:\n%s", out)
	}
}

func TestDesktopEntryKeysAndAbsoluteExecutable(t *testing.T) {
	s := newSandbox(t)
	prefix := filepath.Join(s.home, "root")
	s.mustRun(nil, "--prefix", prefix)

	path := filepath.Join(prefix, "share/applications/fun.ravine.rpg.desktop")
	keys := desktopKeys(t, path)
	exe := filepath.Join(prefix, "share/rpg-godot/launcher/player-launcher")
	checks := map[string]string{
		"Type":           "Application",
		"Name":           "RPG",
		"Exec":           `"` + exe + `" gui`,
		"TryExec":        exe,
		"Icon":           AppID,
		"Terminal":       "false",
		"Categories":     "Game;RolePlaying;",
		"StartupNotify":  "true",
		"StartupWMClass": AppID,
	}
	for key, want := range checks {
		if keys[key] != want {
			t.Errorf("%s = %q, want %q", key, keys[key], want)
		}
	}
	if keys["Comment"] == "" {
		t.Error("Comment is missing")
	}
	if strings.Contains(mustRead(t, path), "@") {
		t.Errorf("template placeholder left in desktop entry:\n%s", mustRead(t, path))
	}
	if validator, err := exec.LookPath("desktop-file-validate"); err == nil {
		if out, err := exec.Command(validator, path).CombinedOutput(); err != nil {
			t.Fatalf("desktop-file-validate: %v\n%s", err, out)
		}
	}
}

func TestDesktopEntryQuotesAwkwardPaths(t *testing.T) {
	s := newSandbox(t)
	prefix := filepath.Join(s.home, "my games & more %d")
	s.mustRun(nil, "--prefix", prefix)

	path := filepath.Join(prefix, "share/applications/fun.ravine.rpg.desktop")
	keys := desktopKeys(t, path)
	exe := filepath.Join(prefix, "share/rpg-godot/launcher/player-launcher")
	if want := `"` + strings.ReplaceAll(exe, "%", "%%") + `" gui`; keys["Exec"] != want {
		t.Errorf("Exec = %q, want %q", keys["Exec"], want)
	}
	if keys["TryExec"] != exe {
		t.Errorf("TryExec = %q, want %q", keys["TryExec"], exe)
	}
	if validator, err := exec.LookPath("desktop-file-validate"); err == nil {
		if out, err := exec.Command(validator, path).CombinedOutput(); err != nil {
			t.Fatalf("desktop-file-validate: %v\n%s", err, out)
		}
	}
}

func TestRejectsPrefixThatCannotBeQuoted(t *testing.T) {
	s := newSandbox(t)
	out, err := s.run(nil, "--prefix", filepath.Join(s.home, `bad"dir`))
	if err == nil || !strings.Contains(out, "unsupported character") {
		t.Fatalf("want a clear unsupported-character error, got err=%v\n%s", err, out)
	}
}

func TestXDGDefaultsMatchPrefixLayout(t *testing.T) {
	s := newSandbox(t)
	prefixRoot := filepath.Join(s.home, "prefix-root")
	s.mustRun(nil, "--prefix", prefixRoot, "--command-link")

	xdgHome := filepath.Join(s.home, "xdg-home")
	mustMkdir(t, xdgHome)
	s.home = xdgHome
	s.mustRun(map[string]string{"HOME": xdgHome}, "--command-link")
	local := filepath.Join(xdgHome, ".local")

	normalize := func(entries []string, root string) string {
		return strings.ReplaceAll(strings.Join(entries, "\n"), root, "<root>")
	}
	if normalize(tree(t, local), local) != normalize(tree(t, prefixRoot), prefixRoot) {
		t.Fatalf("XDG install and --prefix install place different files\nxdg:\n%s\nprefix:\n%s",
			normalize(tree(t, local), local), normalize(tree(t, prefixRoot), prefixRoot))
	}
}

func TestXDGDataHomeIsHonoured(t *testing.T) {
	s := newSandbox(t)
	data := filepath.Join(s.home, "custom-data")
	s.mustRun(map[string]string{"XDG_DATA_HOME": data})
	for _, rel := range []string{
		"rpg-godot/launcher/player-launcher",
		"applications/fun.ravine.rpg.desktop",
		"icons/hicolor/scalable/apps/fun.ravine.rpg.svg",
	} {
		if _, err := os.Stat(filepath.Join(data, rel)); err != nil {
			t.Errorf("missing %s: %v", rel, err)
		}
	}
	if _, err := os.Stat(filepath.Join(s.home, ".local")); err == nil {
		t.Error("installer wrote to ~/.local although XDG_DATA_HOME is set")
	}
}

func TestCommandLinkIsOptional(t *testing.T) {
	s := newSandbox(t)
	prefix := filepath.Join(s.home, "root")
	s.mustRun(nil, "--prefix", prefix)
	if _, err := os.Lstat(filepath.Join(prefix, "bin/player-launcher")); err == nil {
		t.Fatal("command link must be opt-in")
	}
}

func TestCommandLinkNeverReplacesUserFile(t *testing.T) {
	s := newSandbox(t)
	prefix := filepath.Join(s.home, "root")
	mine := filepath.Join(prefix, "bin/player-launcher")
	mustWrite(t, mine, []byte("mine"), 0o755)
	out, err := s.run(nil, "--prefix", prefix, "--command-link")
	if err == nil || !strings.Contains(out, "not replacing") {
		t.Fatalf("want a refusal, got err=%v\n%s", err, out)
	}
	if mustRead(t, mine) != "mine" {
		t.Fatal("user file was overwritten")
	}
	if _, err := os.Stat(filepath.Join(prefix, "share")); err == nil {
		t.Fatal("a refused install must not leave files behind")
	}
}

func TestReinstallIsIdempotent(t *testing.T) {
	s := newSandbox(t)
	prefix := filepath.Join(s.home, "root")
	s.mustRun(nil, "--prefix", prefix, "--command-link")
	first := tree(t, prefix)
	desktop := mustRead(t, filepath.Join(prefix, "share/applications/fun.ravine.rpg.desktop"))
	out := s.mustRun(nil, "--prefix", prefix, "--command-link")

	if strings.Join(tree(t, prefix), "\n") != strings.Join(first, "\n") {
		t.Fatal("second install changed the file set")
	}
	if mustRead(t, filepath.Join(prefix, "share/applications/fun.ravine.rpg.desktop")) != desktop {
		t.Fatal("second install changed the menu entry")
	}
	desktops, _ := filepath.Glob(filepath.Join(prefix, "share/applications/*.desktop"))
	if len(desktops) != 1 {
		t.Fatalf("want exactly one menu entry, got %v", desktops)
	}
	if !strings.Contains(out, "up to date") {
		t.Fatalf("reinstall should say it was already current:\n%s", out)
	}
}

func TestUpgradeKeepsPathEntryAndManagedState(t *testing.T) {
	s := newSandbox(t)
	prefix := filepath.Join(s.home, "root")
	s.mustRun(nil, "--prefix", prefix)
	managed := filepath.Join(prefix, "share/rpg-godot/launcher")
	state := filepath.Join(managed, ".rpg-update/state.json")
	client := filepath.Join(managed, "RpgGodot-linux-x86_64")
	mustWrite(t, state, []byte(`{"current":"1"}`), 0o600)
	mustWrite(t, client, []byte("client"), 0o755)
	desktop := mustRead(t, filepath.Join(prefix, "share/applications/fun.ravine.rpg.desktop"))

	s.setBinary("launcher build two")
	out := s.mustRun(nil, "--prefix", prefix)

	if !strings.Contains(mustRead(t, filepath.Join(managed, "player-launcher")), "build two") {
		t.Fatal("upgrade did not install the new launcher")
	}
	if mustRead(t, state) != `{"current":"1"}` || mustRead(t, client) != "client" {
		t.Fatal("upgrade must preserve the managed update state and client")
	}
	if mustRead(t, filepath.Join(prefix, "share/applications/fun.ravine.rpg.desktop")) != desktop {
		t.Fatal("upgrade changed the menu entry, so a task-bar pin would break")
	}
	if !strings.Contains(out, "Upgraded") {
		t.Fatalf("output should say upgraded:\n%s", out)
	}
}

func TestUnwritablePrefixFailsClearly(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root ignores directory permissions")
	}
	s := newSandbox(t)
	prefix := filepath.Join(s.home, "locked")
	mustMkdir(t, prefix)
	if err := os.Chmod(prefix, 0o555); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(prefix, 0o755) })

	out, err := s.run(nil, "--prefix", prefix)
	if err == nil {
		t.Fatalf("install into an unwritable prefix must fail\n%s", out)
	}
	if !strings.Contains(out, "cannot create") || !strings.Contains(out, "--prefix") {
		t.Fatalf("error should explain the problem and the fix:\n%s", out)
	}
	if entries := tree(t, prefix); len(entries) != 0 {
		t.Fatalf("failed install left files: %v", entries)
	}
}

func TestMissingPackageFilesFailClearly(t *testing.T) {
	s := newSandbox(t)
	if err := os.Remove(filepath.Join(s.pkg, "player-launcher")); err != nil {
		t.Fatal(err)
	}
	out, err := s.run(nil, "--prefix", filepath.Join(s.home, "root"))
	if err == nil || !strings.Contains(out, "player-launcher") {
		t.Fatalf("want a missing-binary error, got err=%v\n%s", err, out)
	}
}

func TestUninstallRemovesOnlyOwnedFiles(t *testing.T) {
	s := newSandbox(t)
	prefix := filepath.Join(s.home, "root")
	unrelated := map[string]string{
		"share/applications/other.desktop":            "other",
		"share/icons/hicolor/scalable/apps/other.svg": "other",
		"share/rpg-godot/saves/hero.save":             "save",
		"share/godot/app_userdata/rpg/user.dat":       "save",
		"bin/other-tool":                              "tool",
	}
	for rel, content := range unrelated {
		mustWrite(t, filepath.Join(prefix, rel), []byte(content), 0o644)
	}
	s.mustRun(nil, "--prefix", prefix, "--command-link")
	managed := filepath.Join(prefix, "share/rpg-godot/launcher")
	mustWrite(t, filepath.Join(managed, ".rpg-update/state.json"), []byte("{}"), 0o600)
	mustWrite(t, filepath.Join(managed, "RpgGodot-linux-x86_64"), []byte("client"), 0o755)
	if err := os.Truncate(s.calls, 0); err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}

	out := s.mustRun(nil, "--prefix", prefix, "--uninstall")

	for rel, content := range unrelated {
		if mustRead(t, filepath.Join(prefix, rel)) != content {
			t.Errorf("uninstall touched unrelated file %s", rel)
		}
	}
	for _, rel := range []string{
		"share/rpg-godot/launcher",
		"share/applications/fun.ravine.rpg.desktop",
		"share/icons/hicolor/scalable/apps/fun.ravine.rpg.svg",
		"bin/player-launcher",
	} {
		if _, err := os.Lstat(filepath.Join(prefix, rel)); err == nil {
			t.Errorf("uninstall left owned path %s", rel)
		}
	}
	for _, want := range []string{"credential", "saves"} {
		if !strings.Contains(out, want) {
			t.Errorf("uninstall output should mention %q:\n%s", want, out)
		}
	}
	calls := mustRead(t, s.calls)
	if !strings.Contains(calls, "update-desktop-database") || !strings.Contains(calls, "gtk-update-icon-cache") {
		t.Errorf("uninstall must refresh the desktop database and icon cache, calls:\n%s", calls)
	}

	again := s.mustRun(nil, "--prefix", prefix, "--uninstall")
	if !strings.Contains(again, "Nothing to remove") {
		t.Errorf("second uninstall should report nothing to remove:\n%s", again)
	}
}

func TestUninstallLeavesForeignCommandLinkAndUnmarkedRoot(t *testing.T) {
	s := newSandbox(t)
	prefix := filepath.Join(s.home, "root")
	elsewhere := filepath.Join(s.home, "elsewhere-launcher")
	mustWrite(t, elsewhere, []byte("x"), 0o755)
	if err := os.MkdirAll(filepath.Join(prefix, "bin"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(elsewhere, filepath.Join(prefix, "bin/player-launcher")); err != nil {
		t.Fatal(err)
	}
	mustWrite(t, filepath.Join(prefix, "share/rpg-godot/launcher/mine.txt"), []byte("mine"), 0o644)

	s.mustRun(nil, "--prefix", prefix, "--uninstall")
	if _, err := os.Lstat(filepath.Join(prefix, "bin/player-launcher")); err != nil {
		t.Error("uninstall removed a command link it does not own")
	}
	if mustRead(t, filepath.Join(prefix, "share/rpg-godot/launcher/mine.txt")) != "mine" {
		t.Error("uninstall removed an unmarked directory")
	}
}

func TestInstalledCopyCanUninstall(t *testing.T) {
	s := newSandbox(t)
	prefix := filepath.Join(s.home, "root")
	s.mustRun(nil, "--prefix", prefix)
	installed := filepath.Join(prefix, "share/rpg-godot/launcher/install.sh")
	cmd := exec.Command("bash", installed, "--prefix", prefix, "--uninstall")
	cmd.Env = []string{"PATH=" + s.fakeBin + ":/usr/bin:/bin", "HOME=" + s.home}
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("installed uninstaller: %v\n%s", err, out)
	}
	if _, err := os.Stat(filepath.Join(prefix, "share/rpg-godot")); err == nil {
		t.Fatal("managed root survived uninstall")
	}
}

func TestInstallRefreshesDesktopDatabaseAndIconCache(t *testing.T) {
	s := newSandbox(t)
	prefix := filepath.Join(s.home, "root")
	s.mustRun(nil, "--prefix", prefix)
	calls := mustRead(t, s.calls)
	if !strings.Contains(calls, "update-desktop-database -q "+filepath.Join(prefix, "share/applications")) {
		t.Errorf("desktop database not refreshed:\n%s", calls)
	}
	if !strings.Contains(calls, "gtk-update-icon-cache -q -t -f "+filepath.Join(prefix, "share/icons/hicolor")) {
		t.Errorf("icon cache not refreshed:\n%s", calls)
	}
}

func TestFailingRefreshToolsDoNotFailInstall(t *testing.T) {
	s := newSandbox(t)
	for _, tool := range []string{"update-desktop-database", "gtk-update-icon-cache"} {
		mustWrite(t, filepath.Join(s.fakeBin, tool), []byte("#!/bin/sh\nexit 1\n"), 0o755)
	}
	prefix := filepath.Join(s.home, "root")
	out := s.mustRun(nil, "--prefix", prefix)
	if !strings.Contains(out, "could not refresh") {
		t.Fatalf("a refresh failure should be reported as a note:\n%s", out)
	}
}

func TestDesktopTemplateDeclaresRequiredKeys(t *testing.T) {
	template := mustRead(t, "fun.ravine.rpg.desktop.in")
	for _, line := range []string{
		"Type=Application",
		"Terminal=false",
		"StartupNotify=true",
		"StartupWMClass=" + AppID,
		"Icon=" + AppID,
		"Categories=Game;RolePlaying;",
	} {
		if !strings.Contains(template, "\n"+line+"\n") {
			t.Errorf("template is missing %q", line)
		}
	}
	for _, key := range []string{"Name=", "Comment=", "Exec=@EXEC@ gui", "TryExec=@TRYEXEC@"} {
		if !strings.Contains(template, "\n"+key) {
			t.Errorf("template is missing %q", key)
		}
	}
	if _, err := os.Stat(AppID + ".desktop.in"); err != nil {
		t.Errorf("template file name must be the app ID: %v", err)
	}
}

func TestIconIsASquareSVGWithoutExternalReferences(t *testing.T) {
	decoder := xml.NewDecoder(bytes.NewReader(IconSVG))
	var root xml.StartElement
	for {
		token, err := decoder.Token()
		if err != nil {
			t.Fatalf("icon is not well-formed XML: %v", err)
		}
		if start, ok := token.(xml.StartElement); ok {
			root = start
			break
		}
	}
	if root.Name.Local != "svg" {
		t.Fatalf("root element is %q", root.Name.Local)
	}
	attrs := map[string]string{}
	for _, attr := range root.Attr {
		attrs[attr.Name.Local] = attr.Value
	}
	if attrs["viewBox"] != "0 0 256 256" {
		t.Errorf("viewBox = %q, want a 256 square so it scales to 48 and 256", attrs["viewBox"])
	}
	for _, forbidden := range []string{"<script", "href=\"http", "<image", "<text"} {
		if strings.Contains(string(IconSVG), forbidden) {
			t.Errorf("icon must be self-contained, found %q", forbidden)
		}
	}
}
