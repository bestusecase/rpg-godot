extends Node

## Headless acceptance test for ContentPackStore.
## Run: godot --headless --path . res://tests/content_pack_store_smoke.tscn
##
## The test activates the checked-in pack, then stages real candidate packs from
## temporary directories. Every candidate resource is a real .tres loaded by
## ResourceLoader; nothing is mocked. Invalid and incompatible candidates must
## leave the live pack untouched, and a successful activation must retain the
## previous pack for rollback.

const ContentPackStoreScript = preload("res://scripts/content/content_pack_store.gd")
const ContentRegistryScript = preload("res://scripts/content/content_registry.gd")

const MANIFEST_PATH := "res://content/manifest.json"
const TEMP_PACK_ROOT := "user://content_pack_store_smoke/packs"
const TEMP_RESOURCE_DIR := "res://tests/.content_pack_store_tmp"
const TEMP_CANDIDATE_SKILL_PATH := "res://tests/.content_pack_store_tmp/candidate_skill.tres"
const TEMP_INVALID_SKILL_PATH := "res://tests/.content_pack_store_tmp/invalid_values_skill.tres"

var failures: Array[String] = []
var _temp_files: Array[String] = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_cleanup_temp_files()
	_run()
	_cleanup_temp_files()

	print("")
	if failures.is_empty():
		print("CONTENT PACK STORE SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("CONTENT PACK STORE SMOKE FAIL: ", failure)
		print("CONTENT PACK STORE SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_PACK_ROOT))

	var store = ContentPackStoreScript.new()
	_check(store.active == null, "a new store has no active pack")
	_check(store.previous == null, "a new store has no previous pack")
	_check(store.last_result == null, "a new store has no staging result")
	_check(store.last_outcome_name() == "none", "a new store reports no outcome")
	_check(not store.can_rollback(), "a new store cannot roll back")

	var initial = store.stage_and_activate(MANIFEST_PATH)
	_check(initial.is_activated(), "the checked-in pack activates")
	_check(initial.errors.is_empty(), "the checked-in pack reports no errors")
	_check(store.active != null, "activation publishes an active registry")
	_check(store.active == initial.registry, "active registry is the validated candidate")
	_check(store.previous == null, "the first activation has no previous pack")
	_check(store.last_result == initial, "the store exposes the last staging result")
	_check(not store.can_rollback(), "the first activation is not rollback-able")
	if store.active == null:
		return

	print("activated: ", store.active.describe())
	_test_registry_failure_classification()
	_test_valid_candidate(store)
	_test_invalid_candidates(store)
	_test_incompatible_candidates(store)


func _test_valid_candidate(store) -> void:
	var original: ContentRegistry = store.active
	var original_version := original.content_version
	var candidate_path := _write_valid_candidate_pack()
	_check(not candidate_path.is_empty(), "a valid candidate pack was generated")

	var staged = store.stage(candidate_path)
	_check(staged.is_staged(), "a valid candidate stages")
	_check(staged.registry != null, "a staged candidate carries its inactive registry")
	_check(staged.errors.is_empty(), "a valid candidate reports no errors")
	_check(store.active == original, "staging does not activate the candidate")
	_check(store.previous == null, "staging does not change the previous pack")
	_check(store.last_result == staged, "staging records the last result")
	_check(store.last_outcome_name() == "staged", "staging exposes the staged outcome")
	_check(store.last_errors.is_empty(), "staging a valid candidate exposes no errors")
	_check(
		staged.registry != null and staged.registry.has_id("candidate_skill"),
		"the candidate registry loaded its real resource"
	)

	_check(store.activate(staged), "activating a staged candidate succeeds")
	_check(staged.is_activated(), "a successful candidate reports the activated outcome")
	_check(store.last_outcome_name() == "activated", "activation exposes the activated outcome")
	_check(store.last_errors.is_empty(), "activation clears validation errors")
	_check(store.active == staged.registry, "activation publishes the candidate registry")
	_check(store.previous == original, "activation retains the previous registry")
	_check(
		store.active.content_version == "2.0.0-candidate",
		"activation publishes the candidate content version"
	)
	var candidate_skill: SkillDef = store.active.get_skill("candidate_skill")
	_check(candidate_skill != null, "the activated pack resolves its candidate resource by stable ID")
	_check(
		candidate_skill != null
			and candidate_skill.cooldown == 4.5
			and candidate_skill.resource_path == TEMP_CANDIDATE_SKILL_PATH,
		"the activated pack loaded the candidate resource data from its temporary path"
	)
	_check(not store.activate(staged), "an already activated candidate cannot activate twice")

	_check(store.can_rollback(), "a successful activation can be rolled back")
	_check(store.rollback(), "rollback succeeds")
	_check(
		store.last_result != null and store.last_result.is_rolled_back(),
		"rollback reports the rolled-back outcome"
	)
	_check(store.last_outcome_name() == "rolled_back", "rollback exposes the rolled-back outcome")
	_check(store.last_result.registry == original, "the rollback result exposes the restored pack")
	_check(store.active == original, "rollback restores the previous registry")
	_check(
		store.active.content_version == original_version,
		"rollback restores the previous content version"
	)
	_check(store.previous == staged.registry, "rollback retains the replaced pack")
	_check(
		not store.active.has_id("candidate_skill"),
		"the rolled-back pack is no longer active"
	)

	_check(store.rollback(), "a second rollback swaps the candidate back in")
	_check(store.active == staged.registry, "the second rollback restores the candidate registry")
	_check(store.rollback(), "a third rollback restores the original pack again")
	_check(store.active == original, "the third rollback restores the original registry")
	_check(store.previous == staged.registry, "the third rollback retains the candidate")


func _test_invalid_candidates(store) -> void:
	var live: ContentRegistry = store.active
	var previous: ContentRegistry = store.previous

	var data := _base_manifest()
	data["resources"][0].erase("id")
	_assert_invalid(
		store,
		"manifest with a missing stable ID",
		_write_pack("missing_id", data),
		["missing required field 'id'"]
	)

	data = _base_manifest()
	data["resources"][0]["id"] = ""
	_assert_invalid(
		store,
		"manifest with an empty stable ID",
		_write_pack("empty_id", data),
		["field 'id' must not be empty"]
	)

	data = _base_manifest()
	data["resources"][1]["id"] = data["resources"][0]["id"]
	_assert_invalid(
		store,
		"manifest with a duplicate stable ID",
		_write_pack("duplicate_id", data),
		["duplicate stable id"]
	)

	data = _base_manifest()
	var bow_index := _entry_index(data, "bow")
	data["resources"][bow_index]["references"][0] = "missing_skill"
	_assert_invalid(
		store,
		"manifest with a dangling reference",
		_write_pack("dangling_reference", data),
		["unresolved reference 'missing_skill'"]
	)

	data = _base_manifest()
	data["content_schema_version"] = 999
	_assert_invalid(
		store,
		"manifest with an unsupported schema version",
		_write_pack("unsupported_schema", data),
		["unsupported content_schema_version"]
	)

	data = _base_manifest()
	data["content_schema_version"] = 999
	data["compatibility"]["min_protocol_version"] = 2
	data["compatibility"]["max_protocol_version"] = 2
	_assert_invalid(
		store,
		"manifest that is both unparseable and incompatible",
		_write_pack("unparseable_and_incompatible", data),
		["unsupported content_schema_version"]
	)

	data = _base_manifest()
	data["compatibility"]["min_protocol_version"] = 2
	data["compatibility"]["max_protocol_version"] = 1
	_assert_invalid(
		store,
		"manifest with malformed compatibility metadata",
		_write_pack("malformed_compatibility", data),
		["exceeds maximum"]
	)

	var invalid_skill_path := _write_invalid_skill_resource()
	_check(not invalid_skill_path.is_empty(), "an out-of-range resource fixture was generated")
	data = _base_manifest()
	data["resources"].append(
		{
			"id": "invalid_values_skill",
			"type": "skill",
			"path": invalid_skill_path,
			"references": [],
		}
	)
	_assert_invalid(
		store,
		"manifest with out-of-range resource values",
		_write_pack("out_of_range", data),
		["cooldown must be >= 0", "range must be > 0"]
	)

	_check(store.active == live, "invalid candidates leave the active pack unchanged")
	_check(store.previous == previous, "invalid candidates leave the previous pack unchanged")

	_check(store.rollback(), "rollback still works after a failed staging attempt")
	_check(store.active == previous, "rollback after a failure restores the retained pack")
	_check(
		store.last_outcome_name() == "rolled_back",
		"rollback after a failure exposes the rolled-back outcome"
	)
	_check(store.rollback(), "rollback after a failure can be reversed")
	_check(store.active == live, "the reversed rollback restores the original active pack")


func _test_incompatible_candidates(store) -> void:
	var live: ContentRegistry = store.active
	var previous: ContentRegistry = store.previous

	var data := _base_manifest()
	data["compatibility"]["min_protocol_version"] = 2
	data["compatibility"]["max_protocol_version"] = 2
	var protocol_pack := _write_pack("incompatible_protocol", data)
	var protocol_result = store.stage(protocol_pack)
	_check(protocol_result.is_incompatible(), "a future-protocol pack is incompatible")
	_check(not protocol_result.is_invalid(), "an incompatible pack is not classified invalid")
	_check(protocol_result.registry == null, "an incompatible candidate has no registry")
	_check(
		_errors_contain(protocol_result.errors, "requires protocol"),
		"protocol incompatibility explains the mismatch"
	)
	_check(store.active == live, "incompatible protocol leaves the active pack unchanged")
	_check(store.previous == previous, "incompatible protocol leaves the previous pack unchanged")
	_check(store.last_result == protocol_result, "incompatible staging is exposed")
	_check(
		store.last_outcome_name() == "incompatible",
		"incompatible staging exposes the incompatible outcome"
	)
	_check(
		store.last_errors == protocol_result.errors,
		"incompatible staging exposes the compatibility errors"
	)

	var schema_result = store.stage(
		MANIFEST_PATH,
		ContentRegistryScript.CURRENT_PROTOCOL_VERSION,
		2,
		ResourceLoader.CACHE_MODE_REUSE
	)
	_check(
		schema_result.is_incompatible(),
		"a build supporting a future content schema treats this pack as incompatible"
	)
	_check(
		_errors_contain(schema_result.errors, "requires content schema"),
		"content-schema incompatibility explains the mismatch"
	)
	_check(store.active == live, "incompatible schema leaves the active pack unchanged")
	_check(store.previous == previous, "incompatible schema leaves the previous pack unchanged")

	var invalid = store.stage(_write_pack("distinct_duplicate", _duplicate_id_manifest()))
	_check(
		invalid.outcome_name() != protocol_result.outcome_name(),
		"invalid and incompatible candidates produce distinct staging outcomes"
	)
	_check(invalid.outcome_name() == "invalid", "the broken candidate is invalid")
	_check(protocol_result.outcome_name() == "incompatible", "the future candidate is incompatible")


func _test_registry_failure_classification() -> void:
	var valid = ContentRegistryScript.load_and_validate(MANIFEST_PATH)
	_check(
		valid.failure == ContentRegistryScript.Failure.NONE,
		"a valid pack reports no registry failure classification"
	)
	var incompatible = ContentRegistryScript.load_and_validate(MANIFEST_PATH, 2)
	_check(
		incompatible.failure == ContentRegistryScript.Failure.INCOMPATIBLE,
		"the registry classifies protocol mismatches as incompatible"
	)
	var data := _duplicate_id_manifest()
	var path := _write_pack("registry_invalid", data)
	var invalid = ContentRegistryScript.load_and_validate(path)
	_check(
		invalid.failure == ContentRegistryScript.Failure.INVALID,
		"the registry classifies broken packs as invalid"
	)


func _assert_invalid(store, label: String, path: String, expected_fragments: Array) -> void:
	if path.is_empty():
		_check(false, "%s: generated pack was not created" % label)
		return

	var live: ContentRegistry = store.active
	var previous: ContentRegistry = store.previous
	var result = store.stage_and_activate(path)
	_check(result.is_invalid(), "%s is classified invalid" % label)
	_check(not result.is_incompatible(), "%s is not classified incompatible" % label)
	_check(result.registry == null, "%s exposes no candidate registry" % label)
	_check(store.active == live, "%s leaves the active pack unchanged" % label)
	_check(store.previous == previous, "%s leaves the previous pack unchanged" % label)
	_check(store.last_result == result, "%s records the staging result" % label)
	_check(store.last_outcome_name() == "invalid", "%s exposes the invalid outcome" % label)
	_check(store.last_errors == result.errors, "%s exposes the validation errors" % label)
	_check(not store.activate(result), "%s cannot be activated" % label)
	_check(store.active == live, "%s cannot change the active pack through activate" % label)
	for fragment in expected_fragments:
		_check(
			_errors_contain(result.errors, fragment),
			"%s reports '%s'" % [label, fragment]
		)


func _write_valid_candidate_pack() -> String:
	var source: SkillDef = load("res://resources/skills/dash_attack.tres")
	if source == null:
		_check(false, "could not load a source SkillDef for the candidate pack")
		return ""
	var candidate: SkillDef = source.duplicate(true)
	candidate.id = &"candidate_skill"
	candidate.display_name = "Candidate Skill"
	candidate.cooldown = 4.5
	var error := _save_resource(candidate, TEMP_CANDIDATE_SKILL_PATH)
	if error != OK:
		_check(false, "could not generate candidate skill fixture: %s" % error_string(error))
		return ""

	var data := _base_manifest()
	data["content_version"] = "2.0.0-candidate"
	data["resources"] = [
		{
			"id": "candidate_skill",
			"type": "skill",
			"path": TEMP_CANDIDATE_SKILL_PATH,
			"references": [],
		}
	]
	return _write_pack("valid_candidate", data)


func _write_invalid_skill_resource() -> String:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_RESOURCE_DIR))
	var source: SkillDef = load("res://resources/skills/dash_attack.tres")
	if source == null:
		_check(false, "could not load a source SkillDef for the range fixture")
		return ""
	var invalid: SkillDef = source.duplicate(true)
	invalid.id = &"invalid_values_skill"
	invalid.display_name = "Invalid Values"
	invalid.cooldown = -1.0
	invalid.range = 0.0
	invalid.dash_hit_radius = 0.0
	invalid.arc_degrees = 361.0
	var error := _save_resource(invalid, TEMP_INVALID_SKILL_PATH)
	if error != OK:
		_check(false, "could not generate invalid skill fixture: %s" % error_string(error))
		return ""
	return TEMP_INVALID_SKILL_PATH


func _save_resource(resource: Resource, path: String) -> Error:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_RESOURCE_DIR))
	var error := ResourceSaver.save(resource, path)
	if error == OK:
		_temp_files.append(path)
	return error


func _duplicate_id_manifest() -> Dictionary:
	var data := _base_manifest()
	data["resources"][1]["id"] = data["resources"][0]["id"]
	return data


func _base_manifest() -> Dictionary:
	var text := FileAccess.get_file_as_string(MANIFEST_PATH)
	var parsed: Variant = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		_check(false, "could not parse the checked-in manifest as a JSON object")
		return {}
	return (parsed as Dictionary).duplicate(true)


func _write_pack(name: String, data: Dictionary) -> String:
	var directory := TEMP_PACK_ROOT.path_join(name)
	var absolute_directory := ProjectSettings.globalize_path(directory)
	DirAccess.make_dir_recursive_absolute(absolute_directory)
	var path := directory.path_join("manifest.json")
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		_check(
			false,
			"could not write generated pack %s: %s"
			% [path, error_string(FileAccess.get_open_error())]
		)
		return ""
	file.store_string(JSON.stringify(data, "\t", false) + "\n")
	file.close()
	return path


func _entry_index(data: Dictionary, id: String) -> int:
	var resources: Array = data.get("resources", [])
	for index in resources.size():
		if String(resources[index].get("id", "")) == id:
			return index
	return -1


func _errors_contain(errors: Array[String], fragment: String) -> bool:
	var joined := "\n".join(PackedStringArray(errors)).to_lower()
	return joined.contains(fragment.to_lower())


func _cleanup_temp_files() -> void:
	for path in _temp_files:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	_temp_files.clear()
	_remove_dir_recursive(TEMP_PACK_ROOT)
	_remove_dir_recursive(TEMP_RESOURCE_DIR)


func _remove_dir_recursive(path: String) -> void:
	var dir := DirAccess.open(path)
	if dir != null:
		for file_name in dir.get_files():
			dir.remove(file_name)
		for subdir in dir.get_directories():
			_remove_dir_recursive(path.path_join(subdir))
	var absolute := ProjectSettings.globalize_path(path)
	if DirAccess.dir_exists_absolute(absolute):
		DirAccess.remove_absolute(absolute)


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
