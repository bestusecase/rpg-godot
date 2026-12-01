package compat

import (
	"context"
	"errors"
	"net/http"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/update"
)

// Release statuses reported by the update-required UX.
const (
	// StatusAvailable means a newer signed release matches the server contract.
	StatusAvailable = "available"
	// StatusNoCompatible means the feed answered but no newer release matches.
	StatusNoCompatible = "no_compatible_release"
	// StatusCheckFailed means discovery or verification could not complete.
	StatusCheckFailed = "check_failed"
	// StatusUnknown means the rejection did not name the required versions.
	StatusUnknown = "unknown"
)

// ReleaseStatus is the safe result of checking for a matching signed release.
// It never contains credentials or raw server text.
type ReleaseStatus struct {
	Status    string
	Version   string
	Available bool
}

// CheckFunc is the release-discovery seam. Production uses update.Check.
type CheckFunc func(context.Context, update.Config) (update.Result, error)

// CheckConfig describes one compatibility-driven release check. Protocol and
// ContentSchema are the versions the server requires; zero means the rejection
// did not provide them.
type CheckConfig struct {
	ReleaseBaseURL string
	InstallDir     string
	Executable     string
	CurrentVersion string
	Protocol       int
	ContentSchema  int
	TrustedKeys    []release.TrustedKey
	PublicKey      string
	Client         *http.Client
	GOOS           string
	GOARCH         string
	Check          CheckFunc
}

// CheckRelease verifies whether the release feed offers a newer signed build
// that satisfies the server's protocol and content-schema requirements. It only
// discovers and verifies; it never downloads or installs an artifact.
func CheckRelease(ctx context.Context, config CheckConfig) ReleaseStatus {
	if config.Protocol <= 0 && config.ContentSchema <= 0 {
		return ReleaseStatus{Status: StatusUnknown}
	}
	check := config.Check
	if check == nil {
		check = update.Check
	}
	result, err := check(ctx, update.Config{
		ReleaseBaseURL: config.ReleaseBaseURL,
		InstallDir:     config.InstallDir,
		Executable:     config.Executable,
		CurrentVersion: config.CurrentVersion,
		Protocol:       config.Protocol,
		ContentSchema:  config.ContentSchema,
		TrustedKeys:    config.TrustedKeys,
		PublicKey:      config.PublicKey,
		Client:         config.Client,
		GOOS:           config.GOOS,
		GOARCH:         config.GOARCH,
		CheckOnly:      true,
	})
	switch {
	case err == nil && result.Available:
		return ReleaseStatus{Status: StatusAvailable, Version: result.Version, Available: true}
	case err == nil && result.UpToDate:
		return ReleaseStatus{Status: StatusNoCompatible}
	case errors.Is(err, update.ErrIncompatible), errors.Is(err, update.ErrNotNewer):
		// The feed is valid but its latest build does not match this server.
		return ReleaseStatus{Status: StatusNoCompatible}
	case err != nil:
		return ReleaseStatus{Status: StatusCheckFailed}
	default:
		return ReleaseStatus{Status: StatusNoCompatible}
	}
}
