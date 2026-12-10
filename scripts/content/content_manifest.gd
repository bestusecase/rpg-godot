class_name ContentManifest
extends RefCounted

## Reader and structural validator for content/manifest.json.
##
## This validates only manifest structure: required fields, schema version,
## source commit, compatibility ranges, stable-ID syntax, duplicate detection,
## resource paths, and reference targets. Resource contents and gameplay ranges
## are validated by ContentRegistry after the manifest has passed this stage.

const SCHEMA_VERSION := 1
const SUPPORTED_TYPES: Array[String] = [
	"weapon",
	"skill",
	"weapon_skill_set",
	"player_tunables",
	"enemy_tunables",
	"town_spawn_layout",
	"town_rules",
	"equipment",
]
const MAX_ID_LENGTH := 64

var schema_version := 0
var content_version := ""
var source_commit := ""
var min_protocol_version := 0
var max_protocol_version := 0
var min_content_schema_version := 0
var max_content_schema_version := 0

## Validated entry dictionaries in manifest order. Entries are only appended
## after their own fields have passed structural validation.
var entries: Array[Dictionary] = []
var entries_by_id: Dictionary = {}


## Reads path and validates the manifest. Returns null and appends human-readable
## messages to errors when the manifest is invalid.
static func read_and_validate(path: String, errors: Array[String]) -> ContentManifest:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		errors.append(
			"manifest: cannot open %s: %s" % [path, error_string(FileAccess.get_open_error())]
		)
		return null
	var text := file.get_as_text()
	file.close()

	var json := JSON.new()
	var parse_error := json.parse(text)
	if parse_error != OK:
		errors.append(
			"manifest: invalid JSON at line %d: %s"
			% [json.get_error_line(), json.get_error_message()]
		)
		return null

	var data: Variant = json.data
	if typeof(data) != TYPE_DICTIONARY:
		errors.append("manifest: root must be a JSON object")
		return null

	var manifest := ContentManifest.new()
	manifest._read_header(data, errors)
	manifest._read_resources(data, errors)
	if not errors.is_empty():
		return null
	return manifest


func _read_header(data: Dictionary, errors: Array[String]) -> void:
	schema_version = _required_int(data, "content_schema_version", "manifest", errors)
	if schema_version <= 0:
		errors.append("manifest: content_schema_version must be a positive integer")
	elif schema_version != SCHEMA_VERSION:
		errors.append(
			"manifest: unsupported content_schema_version %d (this build supports %d)"
			% [schema_version, SCHEMA_VERSION]
		)

	content_version = _required_string(data, "content_version", "manifest", errors)
	source_commit = _required_string(data, "source_commit", "manifest", errors)
	if not source_commit.is_empty() and not _is_valid_source_commit(source_commit):
		errors.append(
			"manifest: source_commit must be a 7-40 character hex commit or 'local'/'dev' (got '%s')"
			% source_commit
		)

	var compatibility: Variant = data.get("compatibility")
	if typeof(compatibility) != TYPE_DICTIONARY:
		errors.append("manifest: compatibility must be an object")
		return

	var compatibility_dict: Dictionary = compatibility
	min_protocol_version = _required_int(
		compatibility_dict, "min_protocol_version", "manifest.compatibility", errors
	)
	max_protocol_version = _required_int(
		compatibility_dict, "max_protocol_version", "manifest.compatibility", errors
	)
	min_content_schema_version = _required_int(
		compatibility_dict, "min_content_schema_version", "manifest.compatibility", errors
	)
	max_content_schema_version = _required_int(
		compatibility_dict, "max_content_schema_version", "manifest.compatibility", errors
	)

	_validate_range(
		min_protocol_version,
		max_protocol_version,
		"manifest.compatibility: protocol version",
		errors
	)
	_validate_range(
		min_content_schema_version,
		max_content_schema_version,
		"manifest.compatibility: content schema version",
		errors
	)

	if schema_version > 0:
		if (
			schema_version < min_content_schema_version
			or schema_version > max_content_schema_version
		):
			errors.append(
				(
					"manifest: content_schema_version %d is outside compatibility range %d..%d"
					% [schema_version, min_content_schema_version, max_content_schema_version]
				)
			)


func _read_resources(data: Dictionary, errors: Array[String]) -> void:
	var raw_resources: Variant = data.get("resources")
	if typeof(raw_resources) != TYPE_ARRAY:
		errors.append("manifest: resources must be an array")
		return

	var resources: Array = raw_resources
	if resources.is_empty():
		errors.append("manifest: resources must not be empty")
		return

	var seen_paths: Dictionary = {}
	for index in resources.size():
		var label := "resources[%d]" % index
		if typeof(resources[index]) != TYPE_DICTIONARY:
			errors.append("%s: entry must be an object" % label)
			continue

		var entry := _read_entry(resources[index], label, errors)
		if entry.is_empty():
			continue

		var id: String = entry["id"]
		if entries_by_id.has(id):
			var previous: Dictionary = entries_by_id[id]
			errors.append(
				"%s: duplicate stable ID '%s' (already used by %s)"
				% [label, id, previous["path"]]
			)
			continue

		var path: String = entry["path"]
		if seen_paths.has(path):
			errors.append(
				"%s: duplicate resource path '%s' (already used by '%s')"
				% [label, path, seen_paths[path]]
			)
			continue

		seen_paths[path] = id
		entries_by_id[id] = entry
		entries.append(entry)

	_validate_references(errors)


func _read_entry(raw: Dictionary, label: String, errors: Array[String]) -> Dictionary:
	var id := _required_string(raw, "id", label, errors)
	if not id.is_empty() and not is_valid_stable_id(id):
		errors.append(
			"%s: stable ID '%s' must match [a-z][a-z0-9_]* and be at most %d characters"
			% [label, id, MAX_ID_LENGTH]
		)
		id = ""

	var type := _required_string(raw, "type", label, errors)
	if not type.is_empty() and not SUPPORTED_TYPES.has(type):
		errors.append(
			"%s: unknown resource type '%s' (expected one of %s)"
			% [label, type, ", ".join(PackedStringArray(SUPPORTED_TYPES))]
		)
		type = ""

	var path := _required_string(raw, "path", label, errors)
	if not path.is_empty():
		# Checked-in and deployed packs use res://. A connected client installs a
		# received pack into its own user:// cache, so the same manifest shape
		# validates from either root. No other scheme is authoritative.
		if not path.begins_with("res://") and not path.begins_with("user://"):
			errors.append(
				"%s: resource path must start with res:// or user:// (got '%s')"
				% [label, path]
			)
			path = ""
		elif not ResourceLoader.exists(path):
			errors.append("%s: resource path does not exist: %s" % [label, path])
			path = ""

	if id.is_empty() or type.is_empty() or path.is_empty():
		return {}

	var entry := {
		"id": id,
		"type": type,
		"path": path,
		"references": _read_references(raw, label, type, errors),
	}

	if type == "weapon":
		var skill_set := _required_string(raw, "skill_set", label, errors)
		if not skill_set.is_empty() and not is_valid_stable_id(skill_set):
			errors.append(
				"%s: skill_set '%s' must match [a-z][a-z0-9_]*" % [label, skill_set]
			)
			skill_set = ""
		if not skill_set.is_empty():
			entry["skill_set"] = skill_set

	return entry


func _read_references(
	raw: Dictionary, label: String, type: String, errors: Array[String]
) -> Array[String]:
	var references: Array[String] = []
	if not raw.has("references"):
		if type == "weapon" or type == "weapon_skill_set":
			errors.append("%s: missing required field 'references'" % label)
		return references
	var value: Variant = raw["references"]
	if typeof(value) != TYPE_ARRAY:
		errors.append("%s: references must be an array of stable IDs" % label)
		return references

	var seen: Dictionary = {}
	var raw_references: Array = value
	for index in raw_references.size():
		var reference: Variant = raw_references[index]
		if typeof(reference) != TYPE_STRING or String(reference).is_empty():
			errors.append("%s.references[%d]: reference must be a non-empty string" % [label, index])
			continue
		var reference_id := String(reference)
		if not is_valid_stable_id(reference_id):
			errors.append(
				"%s.references[%d]: '%s' is not a valid stable ID" % [label, index, reference_id]
			)
			continue
		if seen.has(reference_id):
			errors.append("%s.references: duplicate reference '%s'" % [label, reference_id])
			continue
		seen[reference_id] = true
		references.append(reference_id)
	return references


func _validate_references(errors: Array[String]) -> void:
	for entry in entries:
		var id: String = entry["id"]
		var type: String = entry["type"]
		var references: Array[String] = entry["references"]
		if (
			(
				type == "skill"
				or type == "player_tunables"
				or type == "enemy_tunables"
				or type == "town_spawn_layout"
				or type == "town_rules"
				or type == "equipment"
			)
			and not references.is_empty()
		):
			errors.append(
				"%s '%s': %s entries must not declare references (got %s)"
				% [type, id, type, ", ".join(PackedStringArray(references))]
			)
			continue

		for reference_id in references:
			if not entries_by_id.has(reference_id):
				errors.append(
					"%s '%s': unresolved reference '%s'" % [type, id, reference_id]
				)
				continue
			var target: Dictionary = entries_by_id[reference_id]
			if type != "skill" and target["type"] != "skill":
				errors.append(
					"%s '%s': reference '%s' has type '%s', expected 'skill'"
					% [type, id, reference_id, target["type"]]
				)

		if type != "weapon":
			continue

		var skill_set_id: String = entry.get("skill_set", "")
		if skill_set_id.is_empty():
			errors.append("weapon '%s': missing required field 'skill_set'" % id)
			continue
		if not entries_by_id.has(skill_set_id):
			errors.append("weapon '%s': unresolved skill_set '%s'" % [id, skill_set_id])
			continue
		var skill_set_entry: Dictionary = entries_by_id[skill_set_id]
		if skill_set_entry["type"] != "weapon_skill_set":
			errors.append(
				"weapon '%s': skill_set '%s' has type '%s', expected 'weapon_skill_set'"
				% [id, skill_set_id, skill_set_entry["type"]]
			)


static func _required_string(
	data: Dictionary, key: String, label: String, errors: Array[String]
) -> String:
	if not data.has(key):
		errors.append("%s: missing required field '%s'" % [label, key])
		return ""
	var value: Variant = data[key]
	if typeof(value) != TYPE_STRING:
		errors.append("%s: field '%s' must be a string" % [label, key])
		return ""
	var text := String(value)
	if text.strip_edges().is_empty():
		errors.append("%s: field '%s' must not be empty" % [label, key])
		return ""
	return text


static func _required_int(
	data: Dictionary, key: String, label: String, errors: Array[String]
) -> int:
	if not data.has(key):
		errors.append("%s: missing required field '%s'" % [label, key])
		return 0
	var value: Variant = data[key]
	if typeof(value) == TYPE_INT:
		return int(value)
	if typeof(value) == TYPE_FLOAT:
		var number := float(value)
		if is_finite(number) and is_equal_approx(number, roundf(number)):
			return int(number)
	errors.append("%s: field '%s' must be an integer" % [label, key])
	return 0


static func _validate_range(
	minimum: int, maximum: int, label: String, errors: Array[String]
) -> void:
	if minimum <= 0 or maximum <= 0:
		errors.append("%s must be positive (got %d..%d)" % [label, minimum, maximum])
	elif minimum > maximum:
		errors.append("%s minimum %d exceeds maximum %d" % [label, minimum, maximum])


## Shared stable-ID grammar for manifest entries, references, and saved
## equipment. IDs are lower-case ASCII `[a-z][a-z0-9_]*`, at most 64 characters.
static func is_valid_stable_id(id: String) -> bool:
	if id.is_empty() or id.length() > MAX_ID_LENGTH:
		return false
	for index in id.length():
		var code := id.unicode_at(index)
		var is_lower := code >= 97 and code <= 122
		var is_digit := code >= 48 and code <= 57
		var is_underscore := code == 95
		if index == 0:
			if not is_lower:
				return false
		elif not (is_lower or is_digit or is_underscore):
			return false
	return true


static func _is_valid_source_commit(commit: String) -> bool:
	if commit == "local" or commit == "dev":
		return true
	if commit.length() < 7 or commit.length() > 40:
		return false
	for index in commit.length():
		var code := commit.unicode_at(index)
		var is_lower_hex := code >= 97 and code <= 102
		var is_upper_hex := code >= 65 and code <= 70
		var is_digit := code >= 48 and code <= 57
		if not (is_lower_hex or is_upper_hex or is_digit):
			return false
	return true
