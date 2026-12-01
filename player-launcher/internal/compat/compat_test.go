package compat

import (
	"bytes"
	"context"
	"errors"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/update"
)

func rejectionLine(fields string) string {
	return RejectionPrefix + fields
}

func TestVersionMatrixRejectionsCarryUpdateMetadata(t *testing.T) {
	tests := []struct {
		name               string
		line               string
		wantCode           string
		wantReason         string
		wantRequiredProto  int
		wantRequiredSchema int
	}{
		{
			name: "current client is accepted and has no rejection",
			line: "",
		},
		{
			name: "too old protocol",
			line: rejectionLine(`{"code":"incompatible_protocol","reason":"client_too_old",
				"update_required":true,"reason_code":"update_required",
				"required_protocol":1,"allowed_protocol":{"min":1,"max":1},
				"client_protocol":0,"required_build":"0.1.0","client_build":"0.0.9",
				"required_content_schema":1}`),
			wantCode:           "incompatible_protocol",
			wantReason:         "client_too_old",
			wantRequiredProto:  1,
			wantRequiredSchema: 1,
		},
		{
			name: "too new protocol",
			line: rejectionLine(`{"code":"incompatible_protocol","reason":"client_too_new",
				"update_required":true,"reason_code":"update_required",
				"required_protocol":1,"allowed_protocol":{"min":1,"max":1},
				"client_protocol":2,"required_build":"0.1.0","client_build":"0.2.0",
				"required_content_schema":1}`),
			wantCode:           "incompatible_protocol",
			wantReason:         "client_too_new",
			wantRequiredProto:  1,
			wantRequiredSchema: 1,
		},
		{
			name: "incompatible content schema",
			line: rejectionLine(`{"code":"incompatible_content","reason":"content_schema_mismatch",
				"update_required":true,"reason_code":"update_required",
				"required_protocol":1,"client_protocol":1,
				"required_content_schema":1,"client_content_schema":2,
				"server_content_version":"1.8.0","client_content_version":"2.0.0"}`),
			wantCode:           "incompatible_content",
			wantReason:         "content_schema_mismatch",
			wantRequiredProto:  1,
			wantRequiredSchema: 1,
		},
		{
			name:     "legacy rejection still maps to update required",
			line:     rejectionLine(`{"code":"incompatible_protocol","message":"this client is not compatible"}`),
			wantCode: "incompatible_protocol",
		},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			if test.line == "" {
				if _, ok := ParseRejectionLine("CLIENT JOINED {}"); ok {
					t.Fatal("a non-rejection line was parsed as a rejection")
				}
				return
			}
			mismatch, ok := ParseRejectionLine(test.line)
			if !ok {
				t.Fatalf("ParseRejectionLine(%q) did not find a rejection", test.line)
			}
			if mismatch.Code != test.wantCode {
				t.Fatalf("code = %q, want %q", mismatch.Code, test.wantCode)
			}
			if mismatch.Reason != test.wantReason {
				t.Fatalf("reason = %q, want %q", mismatch.Reason, test.wantReason)
			}
			if !mismatch.UpdateRequired {
				t.Fatal("rejection was not mapped to update-required")
			}
			if mismatch.RequiredProtocol != test.wantRequiredProto {
				t.Fatalf("required protocol = %d, want %d", mismatch.RequiredProtocol, test.wantRequiredProto)
			}
			if mismatch.RequiredContentSchema != test.wantRequiredSchema {
				t.Fatalf("required content schema = %d, want %d",
					mismatch.RequiredContentSchema, test.wantRequiredSchema)
			}
		})
	}
}

func TestNonUpdateRejectionDoesNotOfferUpdate(t *testing.T) {
	mismatch, ok := ParseRejectionLine(rejectionLine(`{"code":"server_full","message":"full"}`))
	if !ok {
		t.Fatal("server_full rejection was not parsed")
	}
	if mismatch.UpdateRequired {
		t.Fatal("server_full was incorrectly mapped to update-required")
	}
}

func TestRejectionParsingDropsSecretFields(t *testing.T) {
	line := rejectionLine(`{"code":"incompatible_protocol","reason":"client_too_old",
		"update_required":true,"required_protocol":1,"client_protocol":0,
		"game_token":"game-token-secret","session_token":"session-token-secret",
		"password":"password-secret","reconnect_token":"reconnect-secret"}`)
	mismatch, ok := ParseRejectionLine(line)
	if !ok {
		t.Fatal("rejection was not parsed")
	}
	explanation := mismatch.Explain()
	combined := explanation + mismatch.Code + mismatch.Reason
	for _, secret := range []string{
		"game-token-secret", "session-token-secret", "password-secret", "reconnect-secret",
	} {
		if strings.Contains(combined, secret) {
			t.Fatalf("launcher compatibility text exposes %q:\n%s", secret, combined)
		}
	}
	if !strings.Contains(explanation, UpdateCommand) {
		t.Fatalf("explanation does not offer the update command:\n%s", explanation)
	}
}

func TestUpdateCommandForCarriesRequiredContract(t *testing.T) {
	command := UpdateCommandFor(2, 3)
	for _, want := range []string{
		"player-launcher update --with-client",
		"--required-protocol=2",
		"--required-content-schema=3",
	} {
		if !strings.Contains(command, want) {
			t.Fatalf("update command %q is missing %q", command, want)
		}
	}
	if UpdateCommandFor(0, 0) != UpdateCommand {
		t.Fatalf("update command without requirements = %q", UpdateCommandFor(0, 0))
	}
}

func TestExplainNamesRequiredVersions(t *testing.T) {
	mismatch, ok := ParseRejectionLine(rejectionLine(`{"code":"incompatible_protocol",
		"reason":"client_too_old","update_required":true,"required_protocol":1,
		"client_protocol":0,"required_build":"0.1.0","client_build":"0.0.9"}`))
	if !ok {
		t.Fatal("rejection was not parsed")
	}
	explanation := mismatch.Explain()
	for _, want := range []string{"protocol", "client 0", "requires 1", "older than the server", UpdateCommand} {
		if !strings.Contains(explanation, want) {
			t.Fatalf("explanation missing %q:\n%s", want, explanation)
		}
	}
}

func TestMonitorForwardsAndCapturesSplitRejection(t *testing.T) {
	var stdout, stderr bytes.Buffer
	monitor := NewMonitor(&stdout, &stderr)
	if _, err := monitor.Stdout().Write([]byte("CLIENT READY {\"url\":\"wss://example\"}\n")); err != nil {
		t.Fatalf("stdout write: %v", err)
	}
	first := `CLIENT REJECTED {"code":"incompatible_content","reason":"content_schema_mismatch",`
	second := `"update_required":true,"required_content_schema":1,"client_content_schema":2}` + "\n"
	if _, err := monitor.Stderr().Write([]byte(first)); err != nil {
		t.Fatalf("stderr first write: %v", err)
	}
	if _, err := monitor.Stderr().Write([]byte(second)); err != nil {
		t.Fatalf("stderr second write: %v", err)
	}
	monitor.Flush()
	if !strings.Contains(stdout.String(), "CLIENT READY") {
		t.Fatalf("monitor did not forward stdout: %q", stdout.String())
	}
	if !strings.Contains(stderr.String(), "CLIENT REJECTED") {
		t.Fatalf("monitor did not forward stderr: %q", stderr.String())
	}
	mismatch, ok := monitor.Rejection()
	if !ok {
		t.Fatal("monitor did not capture the split rejection")
	}
	if mismatch.Code != "incompatible_content" || mismatch.ClientContentSchema != 2 {
		t.Fatalf("monitor captured %+v", mismatch)
	}
}

func TestMonitorFlushesUnterminatedLine(t *testing.T) {
	monitor := NewMonitor(nil, nil)
	if _, err := monitor.Stderr().Write([]byte(
		`CLIENT REJECTED {"code":"incompatible_protocol","update_required":true,"required_protocol":1}`,
	)); err != nil {
		t.Fatalf("write: %v", err)
	}
	if _, ok := monitor.Rejection(); ok {
		t.Fatal("monitor parsed before the line was complete")
	}
	monitor.Flush()
	if _, ok := monitor.Rejection(); !ok {
		t.Fatal("monitor did not parse the final unterminated line")
	}
}

func TestCheckReleaseMapsMatchingSignedRelease(t *testing.T) {
	var captured update.Config
	status := CheckRelease(context.Background(), CheckConfig{
		CurrentVersion: "0.1.0",
		Protocol:       1,
		ContentSchema:  1,
		Check: func(_ context.Context, config update.Config) (update.Result, error) {
			captured = config
			return update.Result{Available: true, Version: "0.2.0"}, nil
		},
	})
	if status.Status != StatusAvailable || !status.Available || status.Version != "0.2.0" {
		t.Fatalf("status = %+v", status)
	}
	if captured.Protocol != 1 || captured.ContentSchema != 1 || !captured.CheckOnly {
		t.Fatalf("release check config = %+v", captured)
	}
}

func TestCheckReleaseReportsNoCompatibleRelease(t *testing.T) {
	tests := []struct {
		name string
		err  error
	}{
		{name: "incompatible latest", err: update.ErrIncompatible},
		{name: "not newer", err: update.ErrNotNewer},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			status := CheckRelease(context.Background(), CheckConfig{
				CurrentVersion: "0.1.0",
				Protocol:       1,
				ContentSchema:  1,
				Check: func(context.Context, update.Config) (update.Result, error) {
					return update.Result{}, test.err
				},
			})
			if status.Status != StatusNoCompatible {
				t.Fatalf("status = %+v, want %s", status, StatusNoCompatible)
			}
		})
	}
}

func TestCheckReleaseReportsFeedFailureWithoutRawError(t *testing.T) {
	status := CheckRelease(context.Background(), CheckConfig{
		CurrentVersion: "0.1.0",
		Protocol:       1,
		ContentSchema:  1,
		Check: func(context.Context, update.Config) (update.Result, error) {
			return update.Result{}, errors.New("dial https://user:secret@example.invalid: token=leak")
		},
	})
	if status.Status != StatusCheckFailed {
		t.Fatalf("status = %+v, want %s", status, StatusCheckFailed)
	}
	if strings.Contains(status.Version, "secret") || strings.Contains(status.Version, "leak") {
		t.Fatalf("status leaked error text: %+v", status)
	}
}

func TestCheckReleaseSkipsWhenVersionsAreUnknown(t *testing.T) {
	called := false
	status := CheckRelease(context.Background(), CheckConfig{
		CurrentVersion: "0.1.0",
		Check: func(context.Context, update.Config) (update.Result, error) {
			called = true
			return update.Result{}, nil
		},
	})
	if called {
		t.Fatal("release check ran without a required version")
	}
	if status.Status != StatusUnknown {
		t.Fatalf("status = %+v, want %s", status, StatusUnknown)
	}
}
