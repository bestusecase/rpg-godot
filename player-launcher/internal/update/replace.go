package update

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
)

const (
	swapPlanName   = "pending-swap.json"
	swapScriptName = "finish-update.ps1"
)

// swapOp is one deferred file replacement. Windows cannot rename over a
// running .exe, so the new file is staged beside the target and a helper
// completes the move after this process exits.
type swapOp struct {
	Source string `json:"source"`
	Target string `json:"target"`
	SHA256 string `json:"sha256"`
}

// swapper replaces entry files. On Unix a rename over a running executable is
// atomic and immediate. On Windows a locked target is recorded for the
// restart helper instead.
type swapper struct {
	root string
	ops  []swapOp
}

func (s *swapper) replace(component ComponentRecord) error {
	source, err := safeJoin(s.root, component.Backup)
	if err != nil {
		return err
	}
	target, err := safeJoin(s.root, component.Entry)
	if err != nil {
		return err
	}
	if err := replaceFileAtomic(source, target); err == nil {
		return nil
	} else if !isFileLocked(err) {
		return fmt.Errorf("install %s: %w", component.Name, err)
	}

	staged := fmt.Sprintf("%s.pending-%d", target, os.Getpid())
	_ = os.Remove(staged)
	if err := copyFile(source, staged, 0o755); err != nil {
		return fmt.Errorf("stage locked %s: %w", component.Name, err)
	}
	s.ops = append(s.ops, swapOp{Source: staged, Target: target, SHA256: component.SHA256})
	return nil
}

// finish writes the pending plan and starts the PowerShell swap helper. It is
// only reached when at least one target was locked, which can only happen on
// Windows.
func (s *swapper) finish(restart bool, progress io.Writer) error {
	if len(s.ops) == 0 {
		return nil
	}
	dir := filepath.Join(s.root, updateDirName)
	planPath := filepath.Join(dir, swapPlanName)
	if err := writeJSONFile(planPath, s.ops, 0o600); err != nil {
		return fmt.Errorf("write pending swap: %w", err)
	}
	scriptPath := filepath.Join(dir, swapScriptName)
	if err := os.WriteFile(scriptPath, []byte(swapHelperScript), 0o644); err != nil {
		return fmt.Errorf("write swap helper: %w", err)
	}
	restartFlag := "false"
	if restart {
		restartFlag = "true"
	}
	command := exec.Command("powershell",
		"-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
		"-File", scriptPath,
		"-ParentPid", strconv.Itoa(os.Getpid()),
		"-Plan", planPath,
		"-Restart", restartFlag,
	)
	if err := command.Start(); err != nil {
		_ = os.Remove(planPath)
		_ = os.Remove(scriptPath)
		s.removeStaged()
		return fmt.Errorf("start update helper: %w", err)
	}
	_ = command.Process.Release()
	progressf(progress, "update: the running launcher is locked; the helper will replace it when this process exits\n")
	return nil
}

// cancel discards a previously scheduled swap. It is used when rollback must
// not let a staged build win.
func (s *swapper) cancel() {
	_ = os.Remove(filepath.Join(s.root, updateDirName, swapPlanName))
	_ = os.Remove(filepath.Join(s.root, updateDirName, swapScriptName))
	s.removeStaged()
}

func (s *swapper) removeStaged() {
	for _, op := range s.ops {
		_ = os.Remove(op.Source)
	}
	s.ops = nil
}

// cancelPendingSwap removes any swap plan and staged files left by an
// interrupted update.
func cancelPendingSwap(root string) {
	dir := filepath.Join(root, updateDirName)
	raw, err := os.ReadFile(filepath.Join(dir, swapPlanName))
	if err == nil {
		var ops []swapOp
		if json.Unmarshal(raw, &ops) == nil {
			for _, op := range ops {
				_ = os.Remove(op.Source)
			}
		}
	}
	_ = os.Remove(filepath.Join(dir, swapPlanName))
	_ = os.Remove(filepath.Join(dir, swapScriptName))
}

func replaceFileAtomic(source, target string) error {
	info, err := os.Stat(source)
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("source %s is not a regular file", source)
	}
	dir := filepath.Dir(target)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	temp, err := os.CreateTemp(dir, "."+filepath.Base(target)+".tmp-*")
	if err != nil {
		return err
	}
	tempName := temp.Name()
	defer os.Remove(tempName)
	input, err := os.Open(source)
	if err != nil {
		temp.Close()
		return err
	}
	defer input.Close()
	if err := copyInto(temp, input); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Chmod(0o755); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Sync(); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Close(); err != nil {
		return err
	}
	return os.Rename(tempName, target)
}

func copyFile(source, target string, mode os.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
		return err
	}
	input, err := os.Open(source)
	if err != nil {
		return err
	}
	defer input.Close()
	temp, err := os.CreateTemp(filepath.Dir(target), "."+filepath.Base(target)+".tmp-*")
	if err != nil {
		return err
	}
	tempName := temp.Name()
	defer os.Remove(tempName)
	if err := copyInto(temp, input); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Chmod(mode); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Sync(); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Close(); err != nil {
		return err
	}
	return os.Rename(tempName, target)
}

func copyInto(destination io.Writer, source io.Reader) error {
	_, err := io.Copy(destination, source)
	return err
}

func isFileLocked(err error) bool {
	if runtime.GOOS != "windows" || err == nil {
		return false
	}
	if errors.Is(err, os.ErrPermission) {
		return true
	}
	text := strings.ToLower(err.Error())
	for _, marker := range []string{
		"being used by another process",
		"cannot access the file",
		"access is denied",
		"sharing violation",
	} {
		if strings.Contains(text, marker) {
			return true
		}
	}
	return false
}

func writeJSONFile(path string, value any, mode os.FileMode) error {
	raw, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	temp, err := os.CreateTemp(filepath.Dir(path), "."+filepath.Base(path)+".tmp-*")
	if err != nil {
		return err
	}
	tempName := temp.Name()
	defer os.Remove(tempName)
	if _, err := temp.Write(raw); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Chmod(mode); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Close(); err != nil {
		return err
	}
	return os.Rename(tempName, path)
}

// swapHelperScript waits for the launcher to exit, verifies each staged file's
// SHA-256, atomically replaces the locked target, and optionally restarts it.
// It is written next to the install state and invoked with PowerShell.
const swapHelperScript = `param(
    [Parameter(Mandatory=$true)][int]$ParentPid,
    [Parameter(Mandatory=$true)][string]$Plan,
    [string]$Restart = "false"
)
$ErrorActionPreference = "Stop"
$log = Join-Path (Split-Path -Parent $Plan) "finish-update.log"
function Write-Log([string]$Message) {
    Add-Content -LiteralPath $log -Value ("{0:o} {1}" -f (Get-Date), $Message)
}
try {
    $deadline = (Get-Date).AddMinutes(5)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 250
    }
    $operations = Get-Content -LiteralPath $Plan -Raw | ConvertFrom-Json
    foreach ($operation in $operations) {
        $actual = (Get-FileHash -LiteralPath $operation.Source -Algorithm SHA256).Hash.ToLower()
        if ($actual -ne $operation.SHA256.ToLower()) {
            throw "SHA-256 mismatch for $($operation.Source)"
        }
        Move-Item -LiteralPath $operation.Source -Destination $operation.Target -Force
        Write-Log ("replaced {0}" -f $operation.Target)
    }
    Remove-Item -LiteralPath $Plan -Force
    if ($Restart -eq "true") {
        Start-Process -FilePath $operations[0].Target | Out-Null
        Write-Log ("restarted {0}" -f $operations[0].Target)
    }
} catch {
    Write-Log ("failed: {0}" -f $_.Exception.Message)
    exit 1
}
`
