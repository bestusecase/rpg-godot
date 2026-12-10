package status

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"time"
)

// deployPackState mirrors data-deploy's documented v1 pack document.
type deployPackState struct {
	Branch      string   `json:"branch"`
	Version     string   `json:"version"`
	Commit      string   `json:"commit"`
	Path        string   `json:"path"`
	Valid       bool     `json:"valid"`
	Errors      []string `json:"errors"`
	StagedAt    *string  `json:"staged_at"`
	ActivatedAt *string  `json:"activated_at"`
}

// deployState mirrors data-deploy's documented v1 state document. The worker
// owns writes; the ops CLI only reads the atomically replaced file.
type deployState struct {
	SchemaVersion int                        `json:"schema_version"`
	Sequence      uint64                     `json:"sequence"`
	Active        *deployPackState           `json:"active"`
	Previous      *deployPackState           `json:"previous"`
	Staged        map[string]deployPackState `json:"staged"`
	Main          *deployPackState           `json:"main"`
	MainOutcome   string                     `json:"main_outcome"`
	LastPollAt    *string                    `json:"last_poll_at"`
	LastError     string                     `json:"last_error"`
}

func readDeployReport(dataDir string) DeployReport {
	report := DeployReport{
		Status: "not_configured",
		Staged: []DeployPack{},
	}
	if dataDir == "" {
		return report
	}
	report.DataDir = dataDir
	report.Status = "ok"

	path := filepath.Join(dataDir, "state.json")
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		// A valid but never-polled data directory. The worker section reports
		// the missing poll; deploy itself is simply empty.
		return report
	}
	if err != nil {
		report.Status = "unavailable"
		report.Error = fmt.Sprintf("read deploy state: %v", err)
		return report
	}

	var state deployState
	if err := json.Unmarshal(raw, &state); err != nil {
		report.Status = "unavailable"
		report.Error = fmt.Sprintf("parse deploy state: %v", err)
		return report
	}

	report.Sequence = state.Sequence
	report.MainOutcome = state.MainOutcome
	report.LastError = state.LastError
	report.LastPollAt = parseDeployTime(state.LastPollAt)
	report.Active = convertDeployPack(state.Active)
	report.Previous = convertDeployPack(state.Previous)
	report.Main = convertDeployPack(state.Main)
	for _, pack := range state.Staged {
		report.Staged = append(report.Staged, *convertDeployPack(&pack))
	}
	sort.Slice(report.Staged, func(i, j int) bool {
		return report.Staged[i].Branch < report.Staged[j].Branch
	})
	return report
}

func convertDeployPack(pack *deployPackState) *DeployPack {
	if pack == nil {
		return nil
	}
	return &DeployPack{
		Branch:      pack.Branch,
		Version:     pack.Version,
		Commit:      pack.Commit,
		Path:        pack.Path,
		Valid:       pack.Valid,
		Errors:      nonNilStrings(pack.Errors),
		StagedAt:    parseDeployTime(pack.StagedAt),
		ActivatedAt: parseDeployTime(pack.ActivatedAt),
	}
}

func parseDeployTime(value *string) *time.Time {
	if value == nil || *value == "" {
		return nil
	}
	return parseSQLiteTime(*value)
}

func nonNilStrings(values []string) []string {
	if values == nil {
		return []string{}
	}
	return values
}
