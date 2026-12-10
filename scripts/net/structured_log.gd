class_name StructuredLog
extends RefCounted

## One JSON line per operational event.
##
## The dedicated server keeps the legacy `SERVER READY` and `SERVER JOIN`
## markers that the launcher and WSS harness grep for, and additionally emits
## these records for journald and operators. Secrets are removed before
## serialization: passwords, session/game/reconnect/run tokens, join codes, API
## keys, Authorization headers, and cookies never appear in a line.

const REDACTED := "[REDACTED]"
const SECRET_FRAGMENTS := [
	"password", "passwd", "secret", "token", "authorization", "cookie",
	"join_code", "joincode", "api_key", "apikey", "private_key",
	"access_key", "credential", "session_id",
]


static func event(
	service: String, event_name: String, fields: Dictionary = {}, level: String = "info"
) -> void:
	var line := format_line(service, event_name, fields, level)
	if level == "error" or level == "warn":
		printerr(line)
	else:
		print(line)


static func format_line(
	service: String, event_name: String, fields: Dictionary = {}, level: String = "info"
) -> String:
	var payload := {
		"timestamp": Time.get_datetime_string_from_system(true) + "Z",
		"level": level,
		"service": service,
		"event": event_name,
	}
	for key in fields.keys():
		var text_key := str(key)
		if is_secret_key(text_key):
			payload[text_key] = REDACTED
		else:
			payload[text_key] = redact_value(fields[key])
	return JSON.stringify(payload)


static func is_secret_key(key: String) -> bool:
	var normalized := key.strip_edges().to_lower()
	normalized = normalized.replace("-", "_").replace(" ", "_")
	if normalized == "key_id" or normalized == "key_fingerprint":
		return false
	if normalized == "public_key" or normalized == "fingerprint":
		return false
	for fragment in SECRET_FRAGMENTS:
		if normalized.contains(fragment):
			return true
	return false


static func redact_value(value: Variant) -> Variant:
	match typeof(value):
		TYPE_STRING:
			return redact_text(str(value))
		TYPE_DICTIONARY:
			var output := {}
			for key in (value as Dictionary).keys():
				var text_key := str(key)
				if is_secret_key(text_key):
					output[text_key] = REDACTED
				else:
					output[text_key] = redact_value((value as Dictionary)[key])
			return output
		TYPE_ARRAY:
			var values := []
			for item in (value as Array):
				values.append(redact_value(item))
			return values
		_:
			return value


static func redact_text(text: String) -> String:
	if text.is_empty():
		return text
	var lowered := text.to_lower()
	for fragment in SECRET_FRAGMENTS:
		if lowered.contains(fragment):
			return REDACTED
	if lowered.contains("bearer ") or lowered.contains("basic "):
		return REDACTED
	# A URL with embedded credentials must never reach a log line.
	if text.contains("://") and text.contains("@") and text.contains(":"):
		return REDACTED
	return text
