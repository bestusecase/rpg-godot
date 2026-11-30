extends Node

## Headless acceptance test for the content manifest and stable-ID registry.
## Run: godot --headless --path . res://tests/content_registry_smoke.tscn
##
## The test loads the checked-in content pack through the same static entry
## point the deploy worker and server/client use, then feeds generated invalid
## packs through that entry point and asserts each is rejected before a
## registry can become active.

const ContentRegistryScript = preload("res://scripts/content/content_registry.gd")

const MANIFEST_PATH := "res://content/manifest.json"
const TEMP_MANIFEST_DIR := "user://content_registry_smoke"
const TEMP_RESOURCE_DIR := "res://tests/.content_registry_tmp"
const TEMP_INVALID_SKILL_PATH := "res://tests/.content_registry_tmp/invalid_values_skill.tres"
const TEMP_INVALID_SET_PATH := "res://tests/.content_registry_tmp/invalid_slot_count.tres"

var failures: Array[String] = []
var _temp_files: Array[String] = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_cleanup_temp_files()
	_run()
	_cleanup_temp_files()

	print("")
	if failures.is_empty():
		print("CONTENT REGISTRY SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("CONTENT REGISTRY SMOKE FAIL: ", failure)
		print("CONTENT REGISTRY SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_MANIFEST_DIR))

	var result = ContentRegistryScript.load_and_validate(MANIFEST_PATH)
	_check(result.is_valid(), "checked-in manifest validates")
	if not result.is_valid():
		for error in result.errors:
			printerr("  ", error)
		return

	var registry = result.registry
	_check(registry != null, "valid manifest activates a registry")
	if registry == null:
		return

	print("loaded: ", registry.describe())
	_check(registry.content_schema_version == 1, "manifest reports content schema version 1")
	_check(not registry.content_version.is_empty(), "manifest reports a content version")
	_check(
		registry.source_commit.length() >= 7 or registry.source_commit == "local" or registry.source_commit == "dev",
		"manifest reports a valid source commit"
	)
	_check(
		registry.min_protocol_version <= 1 and registry.max_protocol_version >= 1,
		"manifest is compatible with protocol 1"
	)
	_check(
		registry.min_content_schema_version <= 1 and registry.max_content_schema_version >= 1,
		"manifest compatibility range includes its schema"
	)

	_test_stable_ids(registry)
	_test_discovered_resources(registry)
	_test_weapons(registry)
	_test_skills(registry)
	_test_server_client_agreement(registry)
	_test_protocol_compatibility()
	_test_invalid_manifests()


func _test_stable_ids(registry) -> void:
	var all_ids: Array = registry.get_ids()
	_check(all_ids.size() == 14, "registry contains all 14 manifest entries")
	var seen: Dictionary = {}
	for id in all_ids:
		var stable_id := String(id)
		_check(not stable_id.is_empty(), "stable ID is non-empty")
		_check(not seen.has(stable_id), "stable ID '%s' is unique" % stable_id)
		seen[stable_id] = true
		var resource: Resource = registry.get_resource(stable_id)
		_check(resource != null, "stable ID '%s' resolves to a resource" % stable_id)
		if resource != null:
			_check(
				_resource_stable_id(resource) == stable_id,
				"stable ID '%s' matches the resource's own id" % stable_id
			)
			var entry: Dictionary = registry.get_entry(stable_id)
			_check(
				resource.resource_path == entry.get("path", ""),
				"stable ID '%s' resolves to the manifest path" % stable_id
			)


func _test_discovered_resources(registry) -> void:
	var weapon_ids: Array[String] = registry.get_ids("weapon")
	var set_ids: Array[String] = registry.get_ids("weapon_skill_set")
	var skill_ids: Array[String] = registry.get_ids("skill")
	var disk_weapons := _scan_resource_ids("res://resources/weapons", "WeaponDef")
	var disk_skills := _scan_resource_ids("res://resources/skills", "SkillDef")

	_check(weapon_ids.size() == 2, "all 2 weapons have stable IDs (got %d)" % weapon_ids.size())
	_check(set_ids.size() == 2, "all 2 weapon skill sets have stable IDs (got %d)" % set_ids.size())
	_check(
		skill_ids.size() == 10,
		"all 10 checked-in SkillDefs have stable IDs (got %d)" % skill_ids.size()
	)
	_check(
		_same_ids(disk_weapons, weapon_ids),
		"manifest registers every checked-in WeaponDef (%d)" % disk_weapons.size()
	)
	_check(
		_same_ids(disk_skills, skill_ids),
		"manifest registers every checked-in SkillDef (%d)" % disk_skills.size()
	)


func _test_weapons(registry) -> void:
	for weapon_id in registry.get_ids("weapon"):
		var id := String(weapon_id)
		var entry: Dictionary = registry.get_entry(id)
		var weapon: WeaponDef = registry.get_weapon(id)
		_check(weapon != null, "weapon '%s' resolves by stable ID" % id)
		if weapon == null:
			continue

		var by_path: WeaponDef = load(entry.get("path", ""))
		_check(by_path != null, "weapon '%s' loads by manifest path" % id)
		if by_path == null:
			continue
		_check(
			String(by_path.id) == id and by_path.resource_path == weapon.resource_path,
			"weapon '%s' is identical when loaded by ID and by path" % id
		)
		_check(
			by_path.light1_damage == weapon.light1_damage
				and by_path.finisher_damage == weapon.finisher_damage
				and by_path.attack_mode == weapon.attack_mode,
			"weapon '%s' ID and path preserve the same data" % id
		)

		_check(weapon.skills != null, "weapon '%s' has a SkillSet" % id)
		if weapon.skills == null:
			continue

		var set_id: String = entry.get("skill_set", "")
		var registered_set: WeaponSkillSet = registry.get_weapon_skill_set(set_id)
		_check(registered_set != null, "weapon '%s' skill_set '%s' resolves" % [id, set_id])
		_check(
			registered_set == weapon.skills,
			"weapon '%s' points at the registered SkillSet instance" % id
		)
		_check(
			weapon.skills.skills.size() == 5,
			"weapon '%s' SkillSet has exactly 5 slots" % id
		)

		var declared: Array = entry.get("references", [])
		_check(declared.size() == 5, "weapon '%s' declares 5 skill references" % id)
		for slot in mini(weapon.skills.skills.size(), declared.size()):
			var skill: SkillDef = weapon.skills.skills[slot]
			_check(skill != null, "weapon '%s' slot %d is a SkillDef" % [id, slot + 1])
			if skill == null:
				continue
			var skill_id := String(skill.id)
			_check(
				skill_id == String(declared[slot]),
				"weapon '%s' slot %d declares skill '%s'" % [id, slot + 1, skill_id]
			)

			var by_id: SkillDef = registry.get_skill(skill_id)
			var by_skill_path: SkillDef = load(registry.get_entry(skill_id).get("path", ""))
			_check(by_id != null, "weapon '%s' skill '%s' resolves by ID" % [id, skill_id])
			_check(
				by_skill_path != null,
				"weapon '%s' skill '%s' resolves by path" % [id, skill_id]
			)
			if by_id == null or by_skill_path == null:
				continue
			_check(
				by_id.resource_path == by_skill_path.resource_path
					and String(by_id.id) == String(by_skill_path.id),
				"weapon '%s' skill '%s' is the same data by ID and path" % [id, skill_id]
			)
			_check(
				by_id.cooldown == by_skill_path.cooldown
					and by_id.damage == by_skill_path.damage
					and by_id.behavior == by_skill_path.behavior,
				"weapon '%s' skill '%s' preserves cooldown, damage, and behavior" % [id, skill_id]
			)


func _test_skills(registry) -> void:
	for skill_id in registry.get_ids("skill"):
		var id := String(skill_id)
		var entry: Dictionary = registry.get_entry(id)
		var skill: SkillDef = registry.get_skill(id)
		_check(skill != null, "skill '%s' resolves by stable ID" % id)
		if skill == null:
			continue
		var by_path: SkillDef = load(entry.get("path", ""))
		_check(
			by_path != null and by_path.resource_path == skill.resource_path and String(by_path.id) == id,
			"skill '%s' loads the same resource by path and ID" % id
		)
		_check(skill.cooldown >= 0.0, "skill '%s' cooldown is non-negative" % id)
		_check(skill.range > 0.0, "skill '%s' range is positive" % id)
		_check(
			skill.behavior >= SkillDef.Behavior.DASH and skill.behavior <= SkillDef.Behavior.STORM,
			"skill '%s' behavior is a valid enum value" % id
		)
		_check(skill.projectile_count >= 0, "skill '%s' projectile count is non-negative" % id)


func _test_server_client_agreement(server_registry) -> void:
	# CACHE_MODE_IGNORE forces a second, independent read from disk. This keeps
	# the comparison meaningful instead of comparing the same cached instances.
	var client_result = ContentRegistryScript.load_and_validate(
		MANIFEST_PATH, ContentRegistryScript.CURRENT_PROTOCOL_VERSION,
		ResourceLoader.CACHE_MODE_IGNORE
	)
	_check(client_result.is_valid(), "independent client registry validates the same pack")
	if not client_result.is_valid():
		return
	var client_registry = client_result.registry
	_check(
		client_registry.content_version == server_registry.content_version,
		"server and client agree on the active content version"
	)
	_check(
		client_registry.content_schema_version == server_registry.content_schema_version,
		"server and client agree on the content schema version"
	)

	var same_ids := true
	var same_data := true
	for id in server_registry.get_ids():
		var server_resource: Resource = server_registry.get_resource(id)
		var client_resource: Resource = client_registry.get_resource(id)
		if server_resource == null or client_resource == null:
			same_ids = false
			continue
		if server_resource.resource_path != client_resource.resource_path:
			same_ids = false
		if _resource_stable_id(server_resource) != _resource_stable_id(client_resource):
			same_ids = false
		if server_resource is SkillDef and client_resource is SkillDef:
			if (
				server_resource.cooldown != client_resource.cooldown
				or server_resource.damage != client_resource.damage
				or server_resource.behavior != client_resource.behavior
			):
				same_data = false
		elif server_resource is WeaponDef and client_resource is WeaponDef:
			if (
				server_resource.light1_damage != client_resource.light1_damage
				or server_resource.finisher_damage != client_resource.finisher_damage
				or server_resource.attack_mode != client_resource.attack_mode
			):
				same_data = false
	_check(same_ids, "server and client resolve every stable ID to the same path and ID")
	_check(same_data, "server and client resolve every stable ID to the same gameplay data")


func _test_protocol_compatibility() -> void:
	var incompatible = ContentRegistryScript.load_and_validate(MANIFEST_PATH, 2)
	_check(
		not incompatible.is_valid() and incompatible.registry == null,
		"a build speaking protocol 2 rejects this protocol 1 pack"
	)
	var joined := "\n".join(PackedStringArray(incompatible.errors)).to_lower()
	_check(joined.contains("protocol"), "protocol rejection explains the mismatch")


func _test_invalid_manifests() -> void:
	var data := _base_manifest()
	data["resources"][0].erase("id")
	var path := _write_manifest("missing_id", data)
	_assert_rejected("manifest with a missing stable ID", path, ["missing required field 'id'"])

	data = _base_manifest()
	data["resources"][1]["id"] = data["resources"][0]["id"]
	path = _write_manifest("duplicate_id", data)
	_assert_rejected("manifest with a duplicate stable ID", path, ["duplicate stable id"])

	data = _base_manifest()
	data["resources"][0]["path"] = "res://resources/weapons/missing_weapon.tres"
	path = _write_manifest("missing_path", data)
	_assert_rejected("manifest with a missing resource path", path, ["does not exist"])

	data = _base_manifest()
	var bow_index := _entry_index(data, "bow")
	data["resources"][bow_index]["references"][0] = "missing_skill"
	path = _write_manifest("unresolved_reference", data)
	_assert_rejected("manifest with an unresolved skill reference", path, ["unresolved reference"])

	data = _base_manifest()
	data["content_schema_version"] = 999
	path = _write_manifest("bad_schema", data)
	_assert_rejected("manifest with an unsupported schema version", path, ["unsupported content_schema_version"])

	data = _base_manifest()
	data["content_schema_version"] = 0
	path = _write_manifest("zero_schema", data)
	_assert_rejected("manifest with a zero schema version", path, ["positive integer"])

	data = _base_manifest()
	data["resources"][0]["type"] = "enemy"
	path = _write_manifest("unknown_type", data)
	_assert_rejected("manifest with an unknown resource type", path, ["unknown resource type"])

	data = _base_manifest()
	data["source_commit"] = "not-a-commit"
	path = _write_manifest("bad_commit", data)
	_assert_rejected("manifest with an invalid source commit", path, ["source_commit"])

	var invalid_skill_path := _write_invalid_skill_resource()
	data = _base_manifest()
	data["resources"].append(
		{
			"id": "invalid_values_skill",
			"type": "skill",
			"path": invalid_skill_path,
			"references": [],
		}
	)
	path = _write_manifest("bad_ranges", data)
	_assert_rejected(
		"manifest with a negative cooldown and zero range",
		path,
		[
			"cooldown must be >= 0",
			"range must be > 0",
			"dash_hit_radius must be > 0",
			"arc_degrees must be in (0, 360]",
		]
	)

	var invalid_set_path := _write_invalid_skill_set_resource()
	data = _base_manifest()
	data["resources"].append(
		{
			"id": "invalid_slot_count",
			"type": "weapon_skill_set",
			"path": invalid_set_path,
			"references": ["dash_attack", "repulse", "weakening_overhead", "jump_slam"],
		}
	)
	path = _write_manifest("bad_slot_count", data)
	_assert_rejected(
		"skill set with four slots", path, ["must contain exactly 5 skills"]
	)


func _assert_rejected(label: String, path: String, expected_fragments: Array) -> void:
	if path.is_empty():
		_check(false, "%s: generated manifest was not created" % label)
		return

	var result = ContentRegistryScript.load_and_validate(path)
	var rejected: bool = (
		result != null
		and not result.is_valid()
		and result.registry == null
		and not result.errors.is_empty()
	)
	_check(rejected, "%s is rejected with no active registry" % label)
	if not rejected:
		for error in result.errors:
			printerr("  ", error)
		return

	var joined := "\n".join(PackedStringArray(result.errors)).to_lower()
	for fragment in expected_fragments:
		_check(
			joined.contains(String(fragment).to_lower()),
			"%s reports '%s'" % [label, fragment]
		)


func _write_invalid_skill_resource() -> String:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_RESOURCE_DIR))
	var source: SkillDef = load("res://resources/skills/dash_attack.tres")
	if source == null:
		_check(false, "could not load a source SkillDef for range fixture")
		return ""
	var invalid: SkillDef = source.duplicate(true)
	invalid.id = &"invalid_values_skill"
	invalid.display_name = "Invalid Values"
	invalid.cooldown = -1.0
	invalid.range = 0.0
	invalid.dash_hit_radius = 0.0
	invalid.arc_degrees = 361.0
	var error := ResourceSaver.save(invalid, TEMP_INVALID_SKILL_PATH)
	if error != OK:
		_check(false, "could not generate invalid skill fixture: %s" % error_string(error))
		return ""
	_temp_files.append(TEMP_INVALID_SKILL_PATH)
	return TEMP_INVALID_SKILL_PATH


func _write_invalid_skill_set_resource() -> String:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_RESOURCE_DIR))
	var source: WeaponSkillSet = load("res://resources/skills/greatsword.tres")
	if source == null:
		_check(false, "could not load a source WeaponSkillSet for slot fixture")
		return ""
	var invalid: WeaponSkillSet = source.duplicate(true)
	invalid.id = &"invalid_slot_count"
	invalid.display_name = "Invalid Slots"
	invalid.skills.resize(4)
	var error := ResourceSaver.save(invalid, TEMP_INVALID_SET_PATH)
	if error != OK:
		_check(false, "could not generate invalid skill set fixture: %s" % error_string(error))
		return ""
	_temp_files.append(TEMP_INVALID_SET_PATH)
	return TEMP_INVALID_SET_PATH


func _base_manifest() -> Dictionary:
	var text := FileAccess.get_file_as_string(MANIFEST_PATH)
	var parsed: Variant = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		_check(false, "could not parse the checked-in manifest as a JSON object")
		return {}
	return (parsed as Dictionary).duplicate(true)


func _write_manifest(name: String, data: Dictionary) -> String:
	var path := TEMP_MANIFEST_DIR.path_join(name + ".json")
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		_check(
			false,
			"could not write generated manifest %s: %s"
			% [path, error_string(FileAccess.get_open_error())]
		)
		return ""
	file.store_string(JSON.stringify(data, "\t", false) + "\n")
	file.close()
	_temp_files.append(path)
	return path


func _entry_index(data: Dictionary, id: String) -> int:
	var resources: Array = data.get("resources", [])
	for index in resources.size():
		if String(resources[index].get("id", "")) == id:
			return index
	return -1


func _scan_resource_ids(dir_path: String, class_name_filter: String) -> Array[String]:
	var ids: Array[String] = []
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return ids
	for file_name in dir.get_files():
		if not file_name.ends_with(".tres"):
			continue
		var resource: Resource = load(dir_path.path_join(file_name))
		if resource == null:
			continue
		if class_name_filter == "SkillDef" and not resource is SkillDef:
			continue
		if class_name_filter == "WeaponDef" and not resource is WeaponDef:
			continue
		var id := _resource_stable_id(resource)
		if not id.is_empty():
			ids.append(id)
	ids.sort()
	return ids


func _resource_stable_id(resource: Resource) -> String:
	if resource is WeaponDef:
		return String((resource as WeaponDef).id)
	if resource is SkillDef:
		return String((resource as SkillDef).id)
	if resource is WeaponSkillSet:
		return String((resource as WeaponSkillSet).id)
	return ""


func _same_ids(left: Array[String], right: Array[String]) -> bool:
	if left.size() != right.size():
		return false
	for index in left.size():
		if left[index] != right[index]:
			return false
	return true


func _cleanup_temp_files() -> void:
	for path in _temp_files:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	_temp_files.clear()
	_remove_dir_recursive(TEMP_MANIFEST_DIR)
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
