package linuxpkg

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

const (
	packageScript = "../../../scripts/release/package-linux-launcher.sh"
	checkScript   = "../../../scripts/release/check-linux-package.sh"
)

// fakeLauncher stands in for the real executable: it answers --version and
// either behaves like the window build or like the headless stub.
func fakeLauncher(t *testing.T, dir, version string, window bool) string {
	t.Helper()
	gui := "exit 0"
	if !window {
		gui = `echo "player-launcher: this build has no launcher window; rebuild with -tags fyne" >&2; exit 2`
	}
	script := `#!/bin/sh
case "$1" in
  --version) echo "player-launcher ` + version + ` (linux/amd64)" ;;
  gui) ` + gui + ` ;;
esac
`
	path := filepath.Join(dir, "player-launcher-"+version)
	mustWrite(t, path, []byte(script), 0o755)
	return path
}

func runScript(t *testing.T, script string, env []string, args ...string) (string, error) {
	t.Helper()
	if runtime.GOOS != "linux" {
		t.Skip("release packaging runs on Linux")
	}
	cmd := exec.Command("bash", append([]string{script}, args...)...)
	cmd.Env = append([]string{"PATH=/usr/bin:/bin", "HOME=" + t.TempDir(), "LC_ALL=C"}, env...)
	out, err := cmd.CombinedOutput()
	return string(out), err
}

func buildPackage(t *testing.T, binary, version, out string) string {
	t.Helper()
	text, err := runScript(t, packageScript, []string{"SOURCE_DATE_EPOCH=1700000000"},
		"--binary", binary, "--version", version, "--out", out)
	if err != nil {
		t.Fatalf("package script: %v\n%s", err, text)
	}
	return filepath.Join(out, "RpgGodotLauncher-linux-x86_64-"+version+".tar.gz")
}

func fileSHA(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func TestPackageContainsLauncherInstallerEntryIconChecksumAndInstructions(t *testing.T) {
	root := t.TempDir()
	tarball := buildPackage(t, fakeLauncher(t, root, "0.2.0", true), "0.2.0", filepath.Join(root, "out"))

	listing, err := exec.Command("tar", "-tzf", tarball).CombinedOutput()
	if err != nil {
		t.Fatalf("tar -t: %v\n%s", err, listing)
	}
	top := "RpgGodotLauncher-linux-x86_64-0.2.0/"
	want := []string{
		top,
		top + "INSTALL.txt",
		top + "SHA256SUMS",
		top + "fun.ravine.rpg.desktop.in",
		top + "fun.ravine.rpg.svg",
		top + "install.sh",
		top + "player-launcher",
	}
	if strings.TrimSpace(string(listing)) != strings.Join(want, "\n") {
		t.Fatalf("package contents:\n%s\nwant:\n%s", listing, strings.Join(want, "\n"))
	}

	extract := t.TempDir()
	if out, err := exec.Command("tar", "-xzf", tarball, "-C", extract).CombinedOutput(); err != nil {
		t.Fatalf("tar -x: %v\n%s", err, out)
	}
	dir := filepath.Join(extract, "RpgGodotLauncher-linux-x86_64-0.2.0")
	if mustRead(t, filepath.Join(dir, "fun.ravine.rpg.svg")) != string(IconSVG) {
		t.Error("packaged icon differs from the window icon")
	}
	if !strings.Contains(mustRead(t, filepath.Join(dir, "INSTALL.txt")), "0.2.0") ||
		strings.Contains(mustRead(t, filepath.Join(dir, "INSTALL.txt")), "@VERSION@") {
		t.Error("INSTALL.txt must carry the version")
	}
	sums := mustRead(t, filepath.Join(dir, "SHA256SUMS"))
	for _, name := range []string{"player-launcher", "install.sh", "fun.ravine.rpg.desktop.in", "fun.ravine.rpg.svg", "INSTALL.txt"} {
		if !strings.Contains(sums, "  "+name+"\n") {
			t.Errorf("SHA256SUMS does not list %s", name)
		}
	}
	if info, err := os.Stat(filepath.Join(dir, "install.sh")); err != nil || info.Mode()&0o111 == 0 {
		t.Error("install.sh must be executable")
	}
}

func TestPackageIsReproducible(t *testing.T) {
	root := t.TempDir()
	binary := fakeLauncher(t, root, "0.2.0", true)
	first := buildPackage(t, binary, "0.2.0", filepath.Join(root, "one"))
	if err := os.Chtimes(binary, time.Unix(1, 0), time.Unix(1, 0)); err != nil {
		t.Fatal(err)
	}
	second := buildPackage(t, binary, "0.2.0", filepath.Join(root, "two", "nested"))
	if fileSHA(t, first) != fileSHA(t, second) {
		t.Fatal("same inputs produced different tarballs")
	}
}

func TestPackageRefusesTheHeadlessStub(t *testing.T) {
	root := t.TempDir()
	out, err := runScript(t, packageScript, nil,
		"--binary", fakeLauncher(t, root, "0.2.0", false), "--version", "0.2.0", "--out", filepath.Join(root, "out"))
	if err == nil || !strings.Contains(out, "no launcher window") {
		t.Fatalf("a stub build must not be packaged, got err=%v\n%s", err, out)
	}
	if matches, _ := filepath.Glob(filepath.Join(root, "out", "*.tar.gz")); len(matches) != 0 {
		t.Fatalf("a rejected package left a tarball: %v", matches)
	}
}

func TestPackageRefusesAVersionThatIsNotTheTag(t *testing.T) {
	root := t.TempDir()
	out, err := runScript(t, packageScript, nil,
		"--binary", fakeLauncher(t, root, "0.1.9", true), "--version", "0.2.0", "--out", filepath.Join(root, "out"))
	if err == nil || !strings.Contains(out, "0.1.9") || !strings.Contains(out, "0.2.0") {
		t.Fatalf("a version mismatch must fail naming both versions, got err=%v\n%s", err, out)
	}
}

func TestCheckAcceptsAGoodPackageAndRejectsTampering(t *testing.T) {
	root := t.TempDir()
	tarball := buildPackage(t, fakeLauncher(t, root, "0.2.0", true), "0.2.0", filepath.Join(root, "out"))
	if out, err := runScript(t, checkScript, nil, tarball, "--version", "0.2.0"); err != nil {
		t.Fatalf("good package rejected: %v\n%s", err, out)
	}
	if out, err := runScript(t, checkScript, nil, tarball, "--version", "0.3.0"); err == nil {
		t.Fatalf("wrong tag version accepted\n%s", out)
	}

	extract := t.TempDir()
	if out, err := exec.Command("tar", "-xzf", tarball, "-C", extract).CombinedOutput(); err != nil {
		t.Fatalf("tar -x: %v\n%s", err, out)
	}
	dir := filepath.Join(extract, "RpgGodotLauncher-linux-x86_64-0.2.0")
	mustWrite(t, filepath.Join(dir, "fun.ravine.rpg.svg"), []byte("<svg/>"), 0o644)
	if out, err := runScript(t, checkScript, nil, dir, "--version", "0.2.0"); err == nil || !strings.Contains(out, "SHA256SUMS") {
		t.Fatalf("tampered icon accepted, err=%v\n%s", err, out)
	}
}
