// Package compat maps a server's pre-entry compatibility rejection to a clear
// launcher explanation and a signed self-update action.
//
// The Godot client prints one structured `CLIENT REJECTED {json}` line when the
// server refuses it. The rejection carries a stable reason code and the
// required/allowed protocol, build, and content-schema matrix. This package
// parses only that whitelisted metadata, so launcher messages, arguments, logs,
// and diagnostics never expose a password, session token, game token, or
// reconnect capability.
package compat

import (
	"encoding/json"
	"fmt"
	"strconv"
	"strings"
)

// RejectionPrefix is the single structured line the Godot client prints.
const RejectionPrefix = "CLIENT REJECTED "

// UpdateCode is the stable umbrella reason code the server sends beside the
// specific legacy rejection code.
const UpdateCode = "update_required"

// UpdateCommand is the base action offered for a compatible release.
const UpdateCommand = "player-launcher update --with-client"

// UpdateCommandFor returns the update action for a server's required contract.
// The explicit flags let a launcher that predates a protocol or content-schema
// bump install the newer signed bridge release instead of refusing its own
// built-in versions.
func UpdateCommandFor(protocol, contentSchema int) string {
	command := UpdateCommand
	if protocol > 0 {
		command += fmt.Sprintf(" --required-protocol=%d", protocol)
	}
	if contentSchema > 0 {
		command += fmt.Sprintf(" --required-content-schema=%d", contentSchema)
	}
	return command
}

var updateRequiredCodes = map[string]bool{
	"incompatible_protocol": true,
	"incompatible_build":    true,
	"incompatible_content":  true,
}

// Mismatch is the whitelisted compatibility metadata from one rejection.
// Numeric zero means the server did not send that field.
type Mismatch struct {
	Code       string
	Message    string
	ReasonCode string
	Reason     string

	UpdateRequired bool

	RequiredProtocol   int
	AllowedProtocolMin int
	AllowedProtocolMax int
	ServerProtocol     int
	ClientProtocol     int

	RequiredBuild string
	ServerBuild   string
	ClientBuild   string

	RequiredContentSchema   int
	AllowedContentSchemaMin int
	AllowedContentSchemaMax int
	ServerContentSchema     int
	ClientContentSchema     int
	ServerContentVersion    string
	ClientContentVersion    string
}

// ParseRejectionLine extracts the rejection from one client output line. It
// returns false when the line is not a structured rejection. Unknown fields are
// discarded rather than retained, which keeps credentials out of launcher
// state even if a server or proxy sends extra data.
func ParseRejectionLine(line string) (Mismatch, bool) {
	index := strings.Index(line, RejectionPrefix)
	if index < 0 {
		return Mismatch{}, false
	}
	raw := strings.TrimSpace(line[index+len(RejectionPrefix):])
	if raw == "" {
		return Mismatch{}, false
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal([]byte(raw), &fields); err != nil {
		return Mismatch{}, false
	}
	mismatch := Mismatch{
		Code:       textField(fields, "code"),
		Message:    textField(fields, "message"),
		ReasonCode: textField(fields, "reason_code"),
		Reason:     textField(fields, "reason"),
	}
	if mismatch.Code == "" && mismatch.ReasonCode == "" {
		return Mismatch{}, false
	}
	mismatch.UpdateRequired = boolField(fields, "update_required") ||
		mismatch.ReasonCode == UpdateCode ||
		updateRequiredCodes[mismatch.Code]

	mismatch.RequiredProtocol = intField(fields, "required_protocol")
	mismatch.ServerProtocol = intField(fields, "server_protocol")
	mismatch.ClientProtocol = intField(fields, "client_protocol")
	mismatch.AllowedProtocolMin, mismatch.AllowedProtocolMax = rangeField(fields, "allowed_protocol")

	mismatch.RequiredBuild = textField(fields, "required_build")
	mismatch.ServerBuild = textField(fields, "server_build")
	mismatch.ClientBuild = textField(fields, "client_build")

	mismatch.RequiredContentSchema = intField(fields, "required_content_schema")
	mismatch.ServerContentSchema = intField(fields, "server_content_schema")
	mismatch.ClientContentSchema = intField(fields, "client_content_schema")
	mismatch.AllowedContentSchemaMin, mismatch.AllowedContentSchemaMax =
		rangeField(fields, "allowed_content_schema")
	mismatch.ServerContentVersion = textField(fields, "server_content_version")
	mismatch.ClientContentVersion = textField(fields, "client_content_version")
	return mismatch, true
}

func textField(fields map[string]json.RawMessage, key string) string {
	raw, ok := fields[key]
	if !ok {
		return ""
	}
	var value string
	if err := json.Unmarshal(raw, &value); err != nil {
		return ""
	}
	return value
}

func intField(fields map[string]json.RawMessage, key string) int {
	raw, ok := fields[key]
	if !ok {
		return 0
	}
	var number int
	if err := json.Unmarshal(raw, &number); err == nil {
		return number
	}
	var text string
	if err := json.Unmarshal(raw, &text); err == nil {
		if parsed, err := strconv.Atoi(strings.TrimSpace(text)); err == nil {
			return parsed
		}
	}
	return 0
}

func rangeField(fields map[string]json.RawMessage, key string) (int, int) {
	raw, ok := fields[key]
	if !ok {
		return 0, 0
	}
	var value struct {
		Min int `json:"min"`
		Max int `json:"max"`
	}
	if err := json.Unmarshal(raw, &value); err != nil {
		return 0, 0
	}
	return value.Min, value.Max
}

func boolField(fields map[string]json.RawMessage, key string) bool {
	raw, ok := fields[key]
	if !ok {
		return false
	}
	var value bool
	if err := json.Unmarshal(raw, &value); err != nil {
		return false
	}
	return value
}

// Explain returns a player-facing explanation with the required and client
// versions. It never echoes an unrecognised field or a raw server message.
func (m Mismatch) Explain() string {
	var out strings.Builder
	out.WriteString("the server rejected this game client as incompatible.")
	out.WriteString("\n")
	switch m.Code {
	case "incompatible_protocol":
		out.WriteString("  The client speaks a different network protocol")
		if m.RequiredProtocol > 0 {
			out.WriteString(fmt.Sprintf(" (client %d, server requires %d)", m.ClientProtocol, m.RequiredProtocol))
		} else if m.ClientProtocol > 0 {
			out.WriteString(fmt.Sprintf(" (client %d)", m.ClientProtocol))
		}
		out.WriteString(".\n")
		if m.Reason == "client_too_old" {
			out.WriteString("  This client is older than the server; a newer release is required.\n")
		} else if m.Reason == "client_too_new" {
			out.WriteString("  This client is newer than the server; the server must be updated first.\n")
		}
	case "incompatible_build":
		out.WriteString("  The client build does not match the server")
		if m.RequiredBuild != "" {
			out.WriteString(fmt.Sprintf(" (required %s", m.RequiredBuild))
			if m.ClientBuild != "" {
				out.WriteString(fmt.Sprintf(", client %s", m.ClientBuild))
			}
			out.WriteString(")")
		}
		out.WriteString(".\n")
	case "incompatible_content":
		out.WriteString("  The client cannot use the server's active content pack")
		if m.RequiredContentSchema > 0 {
			out.WriteString(fmt.Sprintf(" (content schema %d", m.RequiredContentSchema))
			if m.ClientContentSchema > 0 {
				out.WriteString(fmt.Sprintf(", client %d", m.ClientContentSchema))
			}
			out.WriteString(")")
		}
		if m.ServerContentVersion != "" {
			out.WriteString(fmt.Sprintf(" (server content %s", m.ServerContentVersion))
			if m.ClientContentVersion != "" {
				out.WriteString(fmt.Sprintf(", client %s", m.ClientContentVersion))
			}
			out.WriteString(")")
		}
		out.WriteString(".\n")
	default:
		out.WriteString("  The server reported: ")
		out.WriteString(m.Code)
		out.WriteString(".\n")
	}
	out.WriteString("  Update the launcher and game client with: ")
	out.WriteString(UpdateCommand)
	out.WriteString("\n")
	return out.String()
}
