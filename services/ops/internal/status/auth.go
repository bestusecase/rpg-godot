package status

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

const maxHealthBody = 64 * 1024

// healthBody mirrors the documented auth /health contract without importing
// the auth service's internal package.
type healthBody struct {
	Status  string `json:"status"`
	Service struct {
		Name    string `json:"name"`
		Version string `json:"version"`
		Status  string `json:"status"`
	} `json:"service"`
	Database struct {
		Status string `json:"status"`
	} `json:"database"`
	Schema struct {
		Status         string `json:"status"`
		CurrentVersion *int   `json:"current_version"`
		LatestVersion  *int   `json:"latest_version"`
	} `json:"schema"`
}

// ProbeAuth performs one auth health exchange. Deployment orchestration uses
// the same probe as the status report so there is one health contract.
func ProbeAuth(ctx context.Context, baseURL string, timeout time.Duration) AuthReport {
	return probeAuth(ctx, baseURL, timeout)
}

func probeAuth(ctx context.Context, baseURL string, timeout time.Duration) AuthReport {
	report := AuthReport{
		Status: "unavailable",
		URL:    baseURL,
		Schema: SchemaReport{Status: "unavailable"},
	}
	if strings.TrimSpace(baseURL) == "" {
		report.Error = "auth URL is not configured"
		return report
	}

	probeCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	request, err := http.NewRequestWithContext(
		probeCtx, http.MethodGet, strings.TrimRight(baseURL, "/")+"/health", nil,
	)
	if err != nil {
		report.Error = fmt.Sprintf("build auth health request: %v", err)
		return report
	}
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		report.Error = fmt.Sprintf("auth health request failed: %v", err)
		return report
	}
	defer response.Body.Close()

	body, err := io.ReadAll(io.LimitReader(response.Body, maxHealthBody))
	if err != nil {
		report.Error = fmt.Sprintf("read auth health response: %v", err)
		return report
	}
	var health healthBody
	if err := json.Unmarshal(body, &health); err != nil {
		report.Error = fmt.Sprintf("decode auth health response: %v", err)
		return report
	}

	report.Version = health.Service.Version
	report.Database = health.Database.Status
	report.Schema = SchemaReport{
		Status:         health.Schema.Status,
		CurrentVersion: health.Schema.CurrentVersion,
		LatestVersion:  health.Schema.LatestVersion,
	}

	switch {
	case response.StatusCode == http.StatusOK && health.Status == "ok":
		report.Status = "ok"
	case response.StatusCode >= 200 && response.StatusCode < 500:
		report.Status = "degraded"
		report.Error = fmt.Sprintf(
			"auth health reports %q (HTTP %d)", health.Status, response.StatusCode,
		)
	default:
		report.Status = "unavailable"
		report.Error = fmt.Sprintf("auth health returned HTTP %d", response.StatusCode)
	}
	return report
}
