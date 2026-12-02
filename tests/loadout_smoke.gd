extends Node

## Headless acceptance test for stable-ID weapon/skill loadouts.
## Run: godot --headless --path . res://tests/loadout_smoke.tscn
##
## The test loads the checked-in pack, spawns a player through LevelSimulation,
## proves the weapons and skills are the validated registry resources, captures
## and restores a stable-ID-only loadout, rejects corrupt references without
## applying them, and resolves the same saved IDs through an independently
## loaded registry.

const ContentRegistryScript = preload("res://scripts/content/content_registry.gd")
const LevelSimulationScript = preload("res://scripts/simulation/level_simulation.gd")
const PlayerScene = preload("res://scenes/player.tscn")

const MANIFEST_PATH := "res://content/manifest.json"
const TEMP_MANIFEST_DIR := "user://loadout_smoke"

var failures: Array[String] = []
var registry: ContentRegistry
var independent_registry: ContentRegistry


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()

	print("")
	if failures.is_empty():
		print("LOADOUT SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("LOADOUT SMOKE FAIL: ", failure)
		print("LOADOUT SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	_cleanup_temp_files()
	var result = ContentRegistryScript.load_and_validate(MANIFEST_PATH)
	_check(result.is_valid(), "checked-in content pack validates")
	if not result.is_valid():
		for error in result.errors:
			printerr("  ", error)
		return
	registry = result.registry

	var independent_result = ContentRegistryScript.load_and_validate(
		MANIFEST_PATH,
		ContentRegistryScript.CURRENT_PROTOCOL_VERSION,
		ResourceLoader.CACHE_MODE_IGNORE
	)
	_check(independent_result.is_valid(), "an independent registry load validates the same pack")
	if independent_result.is_valid():
		independent_registry = independent_result.registry

	var simulation: LevelSimulation = LevelSimulationScript.new()
	simulation.spawn_local_player = false
	add_child(simulation)
	await _wait(0.1)
	_check(simulation.content == null or simulation.content_error.is_empty(), "simulation loads content without errors")
	if simulation.content == null:
		_check(false, "simulation exposes the validated active registry")
		return
	registry = simulation.content

	# Swapping in the independently loaded registry proves the spawn path reads
	# the active registry rather than returning the cached preload fallback.
	var spawn_registry: ContentRegistry = independent_registry
	if spawn_registry != null:
		_check(
			spawn_registry.get_weapon("greatsword") != registry.get_weapon("greatsword"),
			"the independent registry holds distinct resource instances"
		)
		simulation.content = spawn_registry
	else:
		spawn_registry = registry

	var player: PlayerCharacter = simulation.spawn_player_slot(0, Vector3(0.0, 1.0, 0.0), false)
	_check(player != null, "the simulation spawns a player slot from validated content")
	if player == null:
		return
	player.set_physics_process(false)

	_test_spawned_loadout(player, spawn_registry)
	var saved := _test_capture_and_serialize(player, spawn_registry)
	if saved.is_empty():
		simulation.queue_free()
		return
	await _test_round_trip_and_restore(saved, player)
	_test_override_cleared(player, saved)
	_test_rejections(player)
	await _test_independent_registry_agreement(saved)
	_test_default_loadout_requirement()

	await _wait(0.05)
	simulation.queue_free()
	_cleanup_temp_files()
	await _wait(0.05)


func _test_spawned_loadout(player: PlayerCharacter, active_registry: ContentRegistry) -> void:
	_check(
		player.get_weapon_ids() == [&"greatsword", &"bow"],
		"spawned player records the stable weapon IDs in content order"
	)
	_check(
		player.get_active_weapon_id() == &"greatsword",
		"spawned player starts on the greatsword stable ID"
	)
	_check(
		player.get_active_skill_set_id() == &"greatsword_skills",
		"spawned player reports the greatsword skill-set stable ID"
	)
	_check(
		player.get_active_weapon() == active_registry.get_weapon("greatsword"),
		"the active weapon is the validated registry resource"
	)
	_check(not player.has_method("swap_weapon"), "the instant swap API is removed")
	if active_registry != registry:
		_check(
			player.get_active_weapon() != registry.get_weapon("greatsword"),
			"the spawned body does not use the cached preload weapon instance"
		)
	_check(
		_same_skill_set(player.skill_set, active_registry.get_weapon_skill_set("greatsword_skills")),
		"the active skill set matches the validated registry skill set"
	)

	for index in player.weapons.size():
		var weapon := player.weapons[index]
		var weapon_id := String(player.get_weapon_ids()[index])
		_check(weapon == active_registry.get_weapon(weapon_id), "weapon %d resolves to the registry resource" % index)
		if weapon == null or weapon.skills == null:
			continue
		var declared_set := active_registry.get_weapon_skill_set(String(weapon.skills.id))
		_check(_same_skill_set(weapon.skills, declared_set), "weapon '%s' uses the registered skill-set data" % weapon_id)
		for slot in weapon.skills.skills.size():
			var skill: SkillDef = weapon.skills.skills[slot]
			var skill_id := String(skill.id) if skill != null else ""
			_check(
				_same_skill(skill, active_registry.get_skill(skill_id)),
				"weapon '%s' slot %d uses the registered SkillDef data" % [weapon_id, slot + 1]
			)

	_check(
		player.get_active_weapon().light1_damage
			== active_registry.get_weapon("greatsword").light1_damage,
		"combo values come from the active registry resource"
	)
	_check(
		player.skill_set.skills[0].cooldown
			== active_registry.get_skill("dash_attack").cooldown,
		"skill values come from the active registry resource"
	)


func _test_capture_and_serialize(
	player: PlayerCharacter, active_registry: ContentRegistry
) -> Dictionary:
	_check(player.equip_item(&"bow").is_ok(), "the player can equip the bow")
	_check(player.get_active_weapon_id() == &"bow", "equipping records the bow stable ID")
	_check(
		player.get_active_skill_set_id() == &"bow_skills",
		"equipping updates the active skill-set stable ID"
	)
	_check(
		player.get_active_weapon() == active_registry.get_weapon("bow"),
		"the equipped weapon is the validated registry resource"
	)
	_check(
		_same_skill_set(player.skill_set, active_registry.get_weapon_skill_set("bow_skills")),
		"the equipped skill set matches the validated registry skill set"
	)

	var loadout: PlayerLoadout = player.capture_loadout()
	_check(loadout != null, "the player captures a loadout")
	if loadout == null:
		return {}

	var data := loadout.to_dictionary()
	_check(data.size() == 1, "the saved loadout has exactly the required stable-ID field")
	_check(
		data.get("equipped_weapon_id") == "bow",
		"the saved loadout preserves the equipped weapon ID"
	)
	_check(not data.has("weapon_ids"), "the saved loadout does not duplicate the content-defined weapon list")
	_check(not data.has("skill_set_id"), "the saved loadout does not persist the derived skill-set ID")

	var only_ids := true
	for value in data.values():
		if not _is_stable_id_value(value):
			only_ids = false
	_check(only_ids, "every saved value is a stable string ID (no paths or objects)")
	var json := JSON.stringify(data)
	_check(not json.contains("res://"), "the serialized loadout contains no res:// path")
	_check(not json.contains(".tres"), "the serialized loadout contains no resource path")
	_check(not json.contains(".tscn"), "the serialized loadout contains no scene path")
	_check(not json.contains("instance_id"), "the serialized loadout contains no instance ID field")

	print("saved loadout: ", json)
	return data


func _test_round_trip_and_restore(data: Dictionary, player: PlayerCharacter) -> void:
	var parsed: Variant = JSON.parse_string(JSON.stringify(data))
	_check(typeof(parsed) == TYPE_DICTIONARY, "the serialized loadout round-trips through JSON")
	if typeof(parsed) != TYPE_DICTIONARY:
		return

	var decoded: PlayerLoadout = PlayerLoadout.from_dictionary(parsed)
	_check(
		decoded.validate(registry, ["greatsword", "bow"]),
		"the round-tripped loadout validates through the registry"
	)
	_check(decoded.to_dictionary() == data, "the round trip preserves the serialized contract")

	# Restore before _ready, the same timing the simulation uses for new slots.
	var fresh: PlayerCharacter = PlayerScene.instantiate()
	fresh.local_control = false
	fresh.apply_tunables(registry.get_player_tunables("player_default"))
	var restored := fresh.restore_loadout(decoded, registry)
	_check(restored, "a fresh player restores the saved loadout before _ready")
	add_child(fresh)
	fresh.set_physics_process(false)
	await _wait(0.05)

	_check(fresh.get_active_weapon_id() == &"bow", "the restored player equips the saved weapon ID")
	_check(
		fresh.get_weapon_ids() == [&"greatsword", &"bow"],
		"the restored player uses the content-defined weapon order"
	)
	_check(
		fresh.get_active_skill_set_id() == &"bow_skills",
		"the restored player derives the skill-set selection from the saved weapon"
	)
	_check(
		fresh.get_active_weapon() == registry.get_weapon("bow"),
		"the restored player uses the validated registry weapon"
	)
	_check(
		fresh.skill_set == registry.get_weapon_skill_set("bow_skills"),
		"the restored player uses the validated registry skill set"
	)
	_check(
		fresh.capture_loadout().to_dictionary() == data,
		"the restored player captures the same stable-ID loadout"
	)
	fresh.queue_free()

	# Restore onto an already-live slot through the same public seam.
	var simulation := player.get_parent() as LevelSimulation
	if simulation == null:
		_check(false, "the spawned player belongs to a simulation")
		return
	var live: PlayerCharacter = simulation.spawn_player_slot(1, Vector3(2.0, 1.0, 0.0), false)
	_check(live != null, "the simulation spawns a second player slot")
	if live == null:
		return
	live.set_physics_process(false)
	_check(live.get_active_weapon_id() == &"greatsword", "the second slot starts on the default weapon")
	_check(live.restore_loadout(decoded, registry), "a live player restores the saved loadout")
	_check(live.get_active_weapon_id() == &"bow", "the live restore preserves the equipped selection")
	_check(
		live.skill_set == registry.get_weapon_skill_set("bow_skills"),
		"the live restore rebuilds the skill set from the registry"
	)


func _test_override_cleared(player: PlayerCharacter, saved: Dictionary) -> void:
	var override := WeaponSkillSet.new()
	override.id = &"test_override"
	override.display_name = "Test Override"
	override.skills = [registry.get_skill("dash_attack")] as Array[SkillDef]
	player.skill_set = override
	_check(
		player.get_active_skill_set_id() == &"test_override",
		"the override is active before restore"
	)
	_check(
		player.get_active_weapon_id() == &"bow",
		"the override regression starts on the saved weapon"
	)

	var decoded: PlayerLoadout = PlayerLoadout.from_dictionary(saved)
	_check(
		player.restore_loadout(decoded, registry),
		"restoring clears a live skill-set override"
	)
	_check(
		player.get_active_weapon_id() == &"bow",
		"the restore preserves the saved equipped weapon"
	)
	_check(
		player.get_active_skill_set_id() == &"bow_skills",
		"the restored skill-set ID is derived from the validated weapon"
	)
	_check(
		player.skill_set == registry.get_weapon_skill_set("bow_skills"),
		"the validated bow skill set is active after restore"
	)


func _test_rejections(player: PlayerCharacter) -> void:
	_assert_rejected(
		player,
		"an unknown equipped weapon ID",
		{"equipped_weapon_id": "missing_weapon"},
		"not in weapon_ids"
	)
	_assert_rejected(
		player,
		"a skill ID used as the equipped weapon",
		{"equipped_weapon_id": "dash_attack"},
		"not in weapon_ids"
	)
	_assert_rejected(
		player,
		"a padded equipped weapon ID",
		{"equipped_weapon_id": " greatsword "},
		"leading or trailing whitespace"
	)
	_assert_rejected(
		player,
		"a resource path used as the equipped weapon",
		{"equipped_weapon_id": "res://resources/weapons/greatsword.tres"},
		"not a valid stable id"
	)
	_assert_rejected(
		player,
		"an empty equipped weapon ID",
		{"equipped_weapon_id": ""},
		"is empty"
	)
	_assert_rejected(
		player,
		"a non-string equipped weapon ID",
		{"equipped_weapon_id": 42},
		"must be a stable-id string"
	)
	_assert_rejected(
		player,
		"a missing equipped weapon ID",
		{},
		"must be a stable-id string"
	)

	var no_candidates: PlayerLoadout = PlayerLoadout.from_dictionary(
		{"equipped_weapon_id": "greatsword"}
	)
	_check(
		not no_candidates.validate(registry, []),
		"a saved loadout needs a candidate weapon list"
	)
	_check(not player.restore_loadout(null, registry), "a null loadout cannot restore")
	_check(
		not player.restore_loadout(PlayerLoadout.from_dictionary({}), registry),
		"a malformed loadout cannot restore"
	)
	_check(
		not player.restore_loadout(
			PlayerLoadout.from_dictionary({"equipped_weapon_id": "greatsword"}), null
		),
		"restoring without a registry is rejected"
	)


func _assert_rejected(
	player: PlayerCharacter, label: String, data: Dictionary, expected_fragment: String
) -> void:
	var before := player.capture_loadout().to_dictionary()
	var loadout: PlayerLoadout = PlayerLoadout.from_dictionary(data)
	var invalid := not loadout.validate(registry, ["greatsword", "bow"])
	_check(invalid, "%s is rejected" % label)
	if invalid:
		_check(
			_errors_contain(loadout.errors, expected_fragment),
			"%s reports '%s'" % [label, expected_fragment]
		)
	_check(not player.restore_loadout(loadout, registry), "%s cannot restore onto the player" % label)
	_check(
		player.capture_loadout().to_dictionary() == before,
		"%s leaves the equipped loadout unchanged" % label
	)


func _test_independent_registry_agreement(saved: Dictionary) -> void:
	_check(independent_registry != null, "an independent registry is available")
	if independent_registry == null:
		return

	var same_paths := true
	var same_weapons := true
	var same_skills := true
	var same_sets := true

	for weapon_id in registry.get_ids("weapon"):
		var left: WeaponDef = registry.get_weapon(weapon_id)
		var right: WeaponDef = independent_registry.get_weapon(weapon_id)
		if left == null or right == null or left.resource_path != right.resource_path:
			same_paths = false
			continue
		if _weapon_data(left) != _weapon_data(right):
			same_weapons = false
			print("weapon mismatch: ", weapon_id)

	for skill_id in registry.get_ids("skill"):
		var left: SkillDef = registry.get_skill(skill_id)
		var right: SkillDef = independent_registry.get_skill(skill_id)
		if left == null or right == null or left.resource_path != right.resource_path:
			same_paths = false
			continue
		if _skill_data(left) != _skill_data(right):
			same_skills = false
			print("skill mismatch: ", skill_id)

	for set_id in registry.get_ids("weapon_skill_set"):
		var left: WeaponSkillSet = registry.get_weapon_skill_set(set_id)
		var right: WeaponSkillSet = independent_registry.get_weapon_skill_set(set_id)
		if left == null or right == null or left.resource_path != right.resource_path:
			same_paths = false
			continue
		if left.skills.size() != right.skills.size():
			same_sets = false
			continue
		for slot in left.skills.size():
			if String(left.skills[slot].id) != String(right.skills[slot].id):
				same_sets = false

	_check(same_paths, "independent registries resolve saved IDs to the same resource paths")
	_check(same_weapons, "independent registries resolve weapon IDs to the same gameplay data")
	_check(same_skills, "independent registries resolve skill IDs to the same gameplay data")
	_check(same_sets, "independent registries resolve skill-set IDs to the same slot order")

	var decoded: PlayerLoadout = PlayerLoadout.from_dictionary(saved)
	var fresh: PlayerCharacter = PlayerScene.instantiate()
	fresh.local_control = false
	fresh.apply_tunables(independent_registry.get_player_tunables("player_default"))
	_check(
		fresh.restore_loadout(decoded, independent_registry),
		"a saved loadout restores through the independent registry"
	)
	add_child(fresh)
	fresh.set_physics_process(false)
	await _wait(0.05)
	if fresh.get_active_weapon() != null and independent_registry.get_weapon("bow") != null:
		_check(
			fresh.get_active_weapon() == independent_registry.get_weapon("bow"),
			"the cross-registry restore equips the independent registry resource"
		)
		_check(
			fresh.get_active_weapon().light1_damage
				== registry.get_weapon("bow").light1_damage,
			"the cross-registry restore preserves the saved weapon values"
		)
	fresh.queue_free()


func _test_default_loadout_requirement() -> void:
	var path := _write_manifest_without_default_weapons()
	_check(not path.is_empty(), "a pack without default weapons was generated")
	if path.is_empty():
		return

	var result = ContentRegistryScript.load_and_validate(path)
	_check(result.is_valid(), "a pack without default weapons still validates")
	if not result.is_valid():
		for error in result.errors:
			printerr("  ", error)
		return

	var simulation: LevelSimulation = LevelSimulationScript.new()
	simulation.content_manifest_path = path
	_check(
		not simulation._load_content(),
		"LevelSimulation refuses a validating pack without default weapons"
	)
	_check(
		simulation.content == null,
		"a refused default loadout leaves the simulation without active content"
	)
	_check(
		simulation.content_error.contains("default weapon loadout"),
		"the simulation refusal names the default weapon loadout requirement"
	)
	simulation.free()


func _write_manifest_without_default_weapons() -> String:
	var text := FileAccess.get_file_as_string(MANIFEST_PATH)
	var parsed: Variant = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		_check(false, "could not parse the checked-in manifest for the refused-pack fixture")
		return ""

	var data: Dictionary = (parsed as Dictionary).duplicate(true)
	var kept: Array = []
	for entry in data.get("resources", []):
		var type := String(entry.get("type", ""))
		if type == "player_tunables" or type == "enemy_tunables":
			kept.append(entry)
	data["resources"] = kept
	data["content_version"] = "1.1.0-no-default-weapons"

	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_MANIFEST_DIR))
	var path := TEMP_MANIFEST_DIR.path_join("manifest_without_default_weapons.json")
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		_check(
			false,
			"could not write the refused-pack fixture: %s"
			% error_string(FileAccess.get_open_error())
		)
		return ""
	file.store_string(JSON.stringify(data, "\t", false) + "\n")
	file.close()
	return path


func _cleanup_temp_files() -> void:
	var dir := DirAccess.open(TEMP_MANIFEST_DIR)
	if dir != null:
		for file_name in dir.get_files():
			dir.remove(file_name)
	var absolute := ProjectSettings.globalize_path(TEMP_MANIFEST_DIR)
	if DirAccess.dir_exists_absolute(absolute):
		DirAccess.remove_absolute(absolute)


func _same_skill(skill: SkillDef, registered: SkillDef) -> bool:
	if skill == null or registered == null:
		return false
	if skill == registered:
		return true
	if skill.resource_path.is_empty() or skill.resource_path != registered.resource_path:
		return false
	return _skill_data(skill) == _skill_data(registered)


func _same_skill_set(left: WeaponSkillSet, right: WeaponSkillSet) -> bool:
	if left == null or right == null:
		return false
	if left == right:
		return true
	if left.resource_path.is_empty() or left.resource_path != right.resource_path:
		return false
	if String(left.id) != String(right.id) or left.skills.size() != right.skills.size():
		return false
	for slot in left.skills.size():
		if not _same_skill(left.skills[slot], right.skills[slot]):
			return false
	return true


func _weapon_data(weapon: WeaponDef) -> Array:
	return [
		String(weapon.id),
		weapon.display_name,
		int(weapon.visual_style),
		int(weapon.attack_mode),
		int(weapon.air_mode),
		String(weapon.skills.id) if weapon.skills != null else "",
		weapon.light1_damage,
		weapon.light2_damage,
		weapon.finisher_damage,
		weapon.light_range,
		weapon.finisher_range,
		weapon.light_windup,
		weapon.light_active,
		weapon.light_recovery,
		weapon.finisher_windup,
		weapon.finisher_active,
		weapon.finisher_recovery,
		weapon.light_strafe_multiplier,
		weapon.light_stun,
		weapon.finisher_stun,
		weapon.finisher_knockback,
		weapon.light_knockback,
		weapon.projectile_speed,
		weapon.two_handed,
		weapon.air_slash_damage,
		weapon.air_slash_stun,
		weapon.air_slash_knockback,
		weapon.air_slash_range,
		weapon.air_slash_arc_degrees,
		weapon.air_slash_windup,
		weapon.air_slash_active,
		weapon.air_slash_recovery,
	]


func _skill_data(skill: SkillDef) -> Array:
	return [
		String(skill.id),
		skill.display_name,
		skill.color,
		int(skill.behavior),
		skill.cooldown,
		skill.damage,
		skill.hit_kind,
		skill.stun_time,
		skill.knockback_speed,
		skill.weakness_duration,
		skill.range,
		skill.radius,
		skill.arc_degrees,
		skill.aim_assist_radius,
		skill.line_length,
		skill.line_width,
		skill.line_offset,
		skill.windup_time,
		skill.active_time,
		skill.recovery_time,
		skill.charge_time,
		skill.dash_distance,
		skill.dash_duration,
		skill.dash_hit_radius,
		skill.dash_release_stun,
		skill.hop_height,
		skill.hop_up_time,
		skill.hop_down_time,
		skill.dive_speed,
		skill.projectile_count,
		skill.shot_interval,
		skill.launch_distance,
		skill.launch_duration,
		skill.pierce,
		skill.storm_radius,
		skill.storm_duration,
		skill.storm_tick_interval,
		skill.storm_tick_damage,
		skill.storm_height_band,
		skill.storm_cast_range,
	]


func _is_stable_id_value(value: Variant) -> bool:
	if typeof(value) == TYPE_STRING or typeof(value) == TYPE_STRING_NAME:
		var text := String(value)
		return (
			not text.is_empty()
			and not text.contains("res://")
			and not text.contains("/")
			and not text.contains("\\")
			and not text.contains(".tres")
			and not text.contains(".tscn")
			and not text.contains(".gd")
		)
	if typeof(value) == TYPE_ARRAY:
		var list: Array = value
		for item in list:
			if not _is_stable_id_value(item):
				return false
		return true
	return false


func _errors_contain(errors: Array[String], fragment: String) -> bool:
	var joined := "\n".join(PackedStringArray(errors)).to_lower()
	return joined.contains(fragment.to_lower())


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
