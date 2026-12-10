package app

import (
	"bytes"
	"context"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/compat"
)

func withCompatibleReleaseCheck(t *testing.T, status compat.ReleaseStatus) *int {
	t.Helper()
	calls := 0
	original := checkCompatibleRelease
	checkCompatibleRelease = func(_ context.Context, config compat.CheckConfig) compat.ReleaseStatus {
		calls++
		if config.Protocol != 1 || config.ContentSchema != 1 {
			t.Fatalf("release check config = %+v, want required protocol/schema 1/1", config)
		}
		return status
	}
	t.Cleanup(func() { checkCompatibleRelease = original })
	return &calls
}

func TestReportCompatibilityMismatchOffersAvailableRelease(t *testing.T) {
	calls := withCompatibleReleaseCheck(t, compat.ReleaseStatus{
		Status: compat.StatusAvailable, Version: "0.2.0", Available: true,
	})
	var stderr bytes.Buffer
	reportCompatibilityMismatch(context.Background(), compat.Mismatch{
		Code:                  "incompatible_protocol",
		Reason:                "client_too_old",
		UpdateRequired:        true,
		RequiredProtocol:      1,
		ClientProtocol:        0,
		RequiredContentSchema: 1,
		ServerContentVersion:  "1.8.0",
		ClientContentVersion:  "1.7.0",
		RequiredBuild:         "0.1.0",
		ClientBuild:           "0.0.9",
	}, &stderr)
	output := stderr.String()
	for _, want := range []string{
		"update required",
		"network protocol",
		"older than the server",
		"compatible release 0.2.0 is available",
		compat.UpdateCommand,
	} {
		if !strings.Contains(output, want) {
			t.Fatalf("compatibility output missing %q:\n%s", want, output)
		}
	}
	if *calls != 1 {
		t.Fatalf("release check called %d times, want 1", *calls)
	}
}

func TestReportCompatibilityMismatchSaysNoCompatibleRelease(t *testing.T) {
	withCompatibleReleaseCheck(t, compat.ReleaseStatus{Status: compat.StatusNoCompatible})
	var stderr bytes.Buffer
	reportCompatibilityMismatch(context.Background(), compat.Mismatch{
		Code:                  "incompatible_content",
		Reason:                "content_schema_mismatch",
		UpdateRequired:        true,
		RequiredProtocol:      1,
		RequiredContentSchema: 1,
		ClientContentSchema:   2,
	}, &stderr)
	output := stderr.String()
	if !strings.Contains(output, "no compatible release is available yet") {
		t.Fatalf("output did not say no compatible release exists:\n%s", output)
	}
	if !strings.Contains(output, "server operator") {
		t.Fatalf("output did not explain the operator action:\n%s", output)
	}
}

func TestReportCompatibilityMismatchWithoutRequiredVersionsSkipsFeed(t *testing.T) {
	original := checkCompatibleRelease
	checkCompatibleRelease = func(context.Context, compat.CheckConfig) compat.ReleaseStatus {
		t.Fatal("release feed was checked without a required version")
		return compat.ReleaseStatus{}
	}
	t.Cleanup(func() { checkCompatibleRelease = original })

	var stderr bytes.Buffer
	reportCompatibilityMismatch(context.Background(), compat.Mismatch{
		Code: "incompatible_protocol", UpdateRequired: true,
	}, &stderr)
	if !strings.Contains(stderr.String(), compat.UpdateCommand) {
		t.Fatalf("output did not offer the update command:\n%s", stderr.String())
	}
}

func TestReportCompatibilityMismatchNeverPrintsCredentials(t *testing.T) {
	withCompatibleReleaseCheck(t, compat.ReleaseStatus{Status: compat.StatusCheckFailed})
	var stderr bytes.Buffer
	reportCompatibilityMismatch(context.Background(), compat.Mismatch{
		Code:                  "incompatible_content",
		Message:               "server message",
		Reason:                "content_schema_mismatch",
		UpdateRequired:        true,
		RequiredProtocol:      1,
		RequiredContentSchema: 1,
	}, &stderr)
	output := stderr.String()
	for _, secret := range []string{"password=", "token=", "Bearer ", "game_token", "session_token"} {
		if strings.Contains(output, secret) {
			t.Fatalf("compatibility output exposes %q:\n%s", secret, output)
		}
	}
}
