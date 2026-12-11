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
const TEMP_INVALID_PLAYER_PATH := "res://tests/.content_registry_tmp/invalid_player_tunables.tres"
const TEMP_INVALID_ENEMY_PATH := "res://tests/.content_registry_tmp/invalid_enemy_tunables.tres"
const TEMP_INVALID_LAYOUT_PATH := "res://tests/.content_registry_tmp/invalid_town_spawns.tres"
const TEMP_INVALID_RULES_PATH := "res://tests/.content_registry_tmp/invalid_town_rules.tres"
const TEMP_INVALID_SUMMON_PATH := "res://tests/.content_registry_tmp/invalid_summon_tunables.tres"
const TEMP_INVALID_EQUIPMENT_SLOT_PATH := "res://tests/.content_registry_tmp/invalid_equipment_slot.tres"
const TEMP_WRONG_TYPE_EQUIPMENT_PATH := "res://tests/.content_registry_tmp/wrong_type_equipment.tres"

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
	_test_equipment(registry)
	_test_skills(registry)
	_test_saved_equipment_references(registry)
	_test_tunables(registry)
	_test_town_content(registry)
	_test_server_client_agreement(registry)
	_test_protocol_compatibility()
	_test_invalid_manifests()


func _test_stable_ids(registry) -> void:
	var all_ids: Array = registry.get_ids()
	_check(all_ids.size() == 36, "registry contains all 36 manifest entries")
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
	var player_ids: Array[String] = registry.get_ids("player_tunables")
	var enemy_ids: Array[String] = registry.get_ids("enemy_tunables")
	var layout_ids: Array[String] = registry.get_ids("town_spawn_layout")
	var rules_ids: Array[String] = registry.get_ids("town_rules")
	var equipment_ids: Array[String] = registry.get_ids("equipment")
	var disk_weapons := _scan_resource_ids("res://resources/weapons", "WeaponDef")
	var disk_skills := _scan_resource_ids("res://resources/skills", "SkillDef")
	var disk_players := _scan_resource_ids("res://resources/tunables", "PlayerTunables")
	var disk_enemies := _scan_resource_ids("res://resources/tunables", "EnemyTunables")
	var disk_layouts := _scan_resource_ids("res://resources/town", "TownSpawnLayout")
	var disk_rules := _scan_resource_ids("res://resources/town", "TownRules")
	var disk_equipment := _scan_resource_ids("res://resources/equipment", "EquipmentDef")

	_check(weapon_ids.size() == 2, "all 2 weapons have stable IDs (got %d)" % weapon_ids.size())
	_check(set_ids.size() == 2, "all 2 weapon skill sets have stable IDs (got %d)" % set_ids.size())
	_check(
		skill_ids.size() == 10,
		"all 10 checked-in SkillDefs have stable IDs (got %d)" % skill_ids.size()
	)
	_check(
		player_ids.size() == 1,
		"the 1 checked-in PlayerTunables resource has a stable ID (got %d)" % player_ids.size()
	)
	_check(
		enemy_ids.size() == 5,
		"all 5 checked-in EnemyTunables resources have stable IDs (got %d)" % enemy_ids.size()
	)
	_check(
		layout_ids.size() == 1,
		"the checked-in town spawn layout has a stable ID (got %d)" % layout_ids.size()
	)
	_check(
		rules_ids.size() == 1,
		"the checked-in town rules have a stable ID (got %d)" % rules_ids.size()
	)
	_check(
		equipment_ids.size() == 14,
		"all 14 checked-in EquipmentDefs have stable IDs (got %d)" % equipment_ids.size()
	)
	_check(
		_same_ids(disk_weapons, weapon_ids),
		"manifest registers every checked-in WeaponDef (%d)" % disk_weapons.size()
	)
	_check(
		_same_ids(disk_skills, skill_ids),
		"manifest registers every checked-in SkillDef (%d)" % disk_skills.size()
	)
	_check(
		_same_ids(disk_players, player_ids),
		"manifest registers every checked-in PlayerTunables (%d)" % disk_players.size()
	)
	_check(
		_same_ids(disk_enemies, enemy_ids),
		"manifest registers every checked-in EnemyTunables (%d)" % disk_enemies.size()
	)
	_check(
		_same_ids(disk_layouts, layout_ids),
		"manifest registers every checked-in TownSpawnLayout (%d)" % disk_layouts.size()
	)
	_check(
		_same_ids(disk_rules, rules_ids),
		"manifest registers every checked-in TownRules (%d)" % disk_rules.size()
	)
	_check(
		_same_ids(disk_equipment, equipment_ids),
		"manifest registers every checked-in EquipmentDef (%d)" % disk_equipment.size()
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
		_check(
			weapon.projectile_speed > 0.0 and weapon.projectile_lifetime > 0.0,
			"weapon '%s' owns positive projectile speed and lifetime" % id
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


func _test_equipment(registry) -> void:
	var expected_slots := {
		"travellers_hood": EquipmentDef.Slot.HELMET,
		"iron_helm": EquipmentDef.Slot.HELMET,
		"leather_jerkin": EquipmentDef.Slot.CHEST,
		"bronze_cuirass": EquipmentDef.Slot.CHEST,
		"cloth_leggings": EquipmentDef.Slot.LEGGINGS,
		"padded_greaves": EquipmentDef.Slot.LEGGINGS,
		"worn_boots": EquipmentDef.Slot.BOOTS,
		"iron_toed_boots": EquipmentDef.Slot.BOOTS,
		"wooden_buckler": EquipmentDef.Slot.OFF_HAND,
		"hand_lantern": EquipmentDef.Slot.OFF_HAND,
		"copper_ring": EquipmentDef.Slot.ACCESSORY_1,
		"beaded_bracelet": EquipmentDef.Slot.ACCESSORY_1,
		"wolf_fang_charm": EquipmentDef.Slot.ACCESSORY_2,
		"fox_tail_charm": EquipmentDef.Slot.ACCESSORY_2,
	}
	_check(registry.get_ids("equipment").size() == 14, "the pack has exactly 14 cosmetic items")

	for equipment_id in registry.get_ids("equipment"):
		var id := String(equipment_id)
		var entry: Dictionary = registry.get_entry(id)
		var item: EquipmentDef = registry.get_equipment(id)
		_check(item != null, "equipment '%s' resolves by stable ID" % id)
		if item == null:
			continue
		_check(String(item.id) == id, "equipment '%s' carries its own stable ID" % id)
		_check(
			String(entry.get("type", "")) == "equipment",
			"equipment '%s' is registered under the equipment type" % id
		)
		_check(
			(entry.get("references", []) as Array).is_empty(),
			"equipment '%s' does not declare gameplay references" % id
		)
		_check(
			EquipmentDef.is_valid_slot(int(item.slot)) and
				item.slot != EquipmentDef.Slot.WEAPON,
			"equipment '%s' declares a valid cosmetic slot" % id
		)
		if expected_slots.has(id):
			_check(
				int(item.slot) == int(expected_slots[id]),
				"equipment '%s' uses slot '%s'"
					% [id, EquipmentDef.slot_name(int(expected_slots[id]))]
			)
		_check(not item.display_name.is_empty(), "equipment '%s' has a display name" % id)
		_check(not String(item.visual_style).is_empty(), "equipment '%s' has a visual style" % id)
		_check(
			_content_color_valid(item.primary_color)
				and _content_color_valid(item.secondary_color),
			"equipment '%s' has unit-range colours" % id
		)

		var by_path: EquipmentDef = load(entry.get("path", ""))
		_check(
			by_path != null and by_path.resource_path == item.resource_path
				and String(by_path.id) == id,
			"equipment '%s' loads the same resource by path and ID" % id
		)

	var greatsword: WeaponDef = registry.get_weapon("greatsword")
	var bow: WeaponDef = registry.get_weapon("bow")
	_check(
		greatsword != null and greatsword.two_handed,
		"the greatsword declares two_handed content data"
	)
	_check(bow != null and bow.two_handed, "the bow declares two_handed content data")
	for weapon_id in registry.get_ids("weapon"):
		var weapon: WeaponDef = registry.get_weapon(String(weapon_id))
		_check(
			weapon != null and typeof(weapon.two_handed) == TYPE_BOOL,
			"weapon '%s' exposes two_handed data-driven" % String(weapon_id)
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


func _test_saved_equipment_references(registry) -> void:
	var valid: ContentRegistry.WeaponLoadout = registry.resolve_weapon_loadout(
		["greatsword", "bow"], "greatsword"
	)
	_check(valid.is_valid(), "a saved greatsword/bow loadout resolves")
	_check(
		valid.weapon_ids == ["greatsword", "bow"],
		"a saved loadout preserves the ordered stable weapon IDs"
	)
	_check(valid.active_index == 0, "a saved loadout preserves the equipped index")
	_check(
		valid.weapons.size() == 2
			and valid.weapons[0] == registry.get_weapon("greatsword")
			and valid.weapons[1] == registry.get_weapon("bow"),
		"a saved loadout resolves to the validated registry resources"
	)

	var bow_equipped: ContentRegistry.WeaponLoadout = registry.resolve_weapon_loadout(
		["greatsword", "bow"], "bow"
	)
	_check(
		bow_equipped.is_valid() and bow_equipped.active_index == 1,
		"a saved loadout preserves a non-first equipped weapon"
	)

	var unknown: ContentRegistry.WeaponLoadout = registry.resolve_weapon_loadout(
		["greatsword", "missing_weapon"], "greatsword"
	)
	_check(
		not unknown.is_valid() and unknown.weapons.is_empty(),
		"an unknown saved weapon ID is rejected without returning weapons"
	)
	_check(_errors_contain(unknown.errors, "not registered"), "unknown weapon rejection explains the missing ID")

	var skill_as_weapon: ContentRegistry.WeaponLoadout = registry.resolve_weapon_loadout(
		["dash_attack"], "dash_attack"
	)
	_check(
		not skill_as_weapon.is_valid() and skill_as_weapon.weapons.is_empty(),
		"a skill ID used as a saved weapon is rejected"
	)
	_check(
		_errors_contain(skill_as_weapon.errors, "expected 'weapon'"),
		"wrong-type saved weapon rejection names the expected type"
	)

	var set_as_weapon: ContentRegistry.WeaponLoadout = registry.resolve_weapon_loadout(
		["greatsword_skills"], "greatsword_skills"
	)
	_check(not set_as_weapon.is_valid(), "a skill-set ID used as a saved weapon is rejected")
	_check(
		_errors_contain(set_as_weapon.errors, "expected 'weapon'"),
		"a skill-set saved as a weapon names the expected weapon type"
	)

	var duplicate: ContentRegistry.WeaponLoadout = registry.resolve_weapon_loadout(
		["greatsword", "greatsword"], "greatsword"
	)
	_check(not duplicate.is_valid(), "a duplicated saved weapon is rejected")
	_check(_errors_contain(duplicate.errors, "duplicated"), "duplicate saved weapon rejection explains the cause")

	var empty: ContentRegistry.WeaponLoadout = registry.resolve_weapon_loadout(
		[], "greatsword"
	)
	_check(not empty.is_valid(), "an empty saved weapon list is rejected")

	var missing_equipped: ContentRegistry.WeaponLoadout = registry.resolve_weapon_loadout(
		["greatsword"], "bow"
	)
	_check(not missing_equipped.is_valid(), "an equipped weapon outside the saved list is rejected")
	_check(
		_errors_contain(missing_equipped.errors, "not in weapon_ids"),
		"missing equipped selection rejection explains the mismatch"
	)

	var path_reference: ContentRegistry.WeaponLoadout = registry.resolve_weapon_loadout(
		["res://resources/weapons/greatsword.tres"], "greatsword"
	)
	_check(
		not path_reference.is_valid() and path_reference.weapons.is_empty(),
		"a resource path used as a saved weapon reference is rejected"
	)
	_check(
		_errors_contain(path_reference.errors, "not a valid stable id"),
		"resource-path rejection names the stable-ID grammar"
	)

	var padded_list: ContentRegistry.WeaponLoadout = registry.resolve_weapon_loadout(
		[" greatsword ", "bow"], "greatsword"
	)
	_check(
		not padded_list.is_valid() and padded_list.weapons.is_empty(),
		"a padded saved weapon ID is rejected instead of trimmed"
	)
	_check(
		_errors_contain(padded_list.errors, "not a valid stable id"),
		"padded weapon rejection names the stable-ID grammar"
	)

	var padded_equipped: ContentRegistry.WeaponLoadout = registry.resolve_weapon_loadout(
		["greatsword", "bow"], " bow "
	)
	_check(not padded_equipped.is_valid(), "a padded equipped weapon ID is rejected")
	_check(
		_errors_contain(padded_equipped.errors, "not a valid stable id"),
		"padded equipped rejection names the stable-ID grammar"
	)

	var saved_loadout: PlayerLoadout = PlayerLoadout.new()
	saved_loadout.equipped_weapon_id = "greatsword"
	_check(
		saved_loadout.validate(registry, ["greatsword", "bow"]),
		"a stable-ID PlayerLoadout validates through the registry"
	)
	_check(
		saved_loadout.to_dictionary() == {"equipped_weapon_id": "greatsword"},
		"a saved loadout serializes only the equipped stable ID"
	)

	var decoded_loadout: PlayerLoadout = PlayerLoadout.from_dictionary(
		saved_loadout.to_dictionary()
	)
	_check(
		decoded_loadout.validate(registry, ["greatsword", "bow"]),
		"a serialized PlayerLoadout round-trips through the registry"
	)

	saved_loadout.equipped_weapon_id = " greatsword "
	_check(
		not saved_loadout.validate(registry, ["greatsword", "bow"]),
		"a padded saved equipped weapon ID is rejected instead of trimmed"
	)
	_check(
		_errors_contain(saved_loadout.errors, "leading or trailing whitespace"),
		"padded saved equipped rejection explains the whitespace"
	)

	saved_loadout.equipped_weapon_id = "res://resources/weapons/greatsword.tres"
	_check(
		not saved_loadout.validate(registry, ["greatsword", "bow"]),
		"a resource path saved as the equipped weapon is rejected"
	)
	_check(
		_errors_contain(saved_loadout.errors, "not a valid stable id"),
		"path-like saved equipped rejection names the stable-ID grammar"
	)

	saved_loadout.equipped_weapon_id = "dash_attack"
	_check(
		not saved_loadout.validate(registry, ["greatsword", "bow"]),
		"a skill ID saved as the equipped weapon is rejected"
	)
	_check(
		_errors_contain(saved_loadout.errors, "not in weapon_ids"),
		"wrong-type saved equipped rejection explains the weapon list mismatch"
	)


func _test_tunables(registry) -> void:
	var player: PlayerTunables = registry.get_player_tunables("player_default")
	_check(player != null, "player tunables resolve by stable ID")
	if player != null:
		var player_entry: Dictionary = registry.get_entry("player_default")
		var player_by_path: PlayerTunables = load(player_entry.get("path", ""))
		_check(
			player_by_path != null
				and player_by_path.resource_path == player.resource_path
				and String(player_by_path.id) == "player_default",
			"player tunables load the same resource by path and ID"
		)
		_check(player.max_health == 100.0, "player tunables preserve max health")
		_check(player.walk_speed == 5.5, "player tunables preserve walk speed")
		_check(player.sprint_speed == 12.0, "player tunables preserve sprint speed")
		_check(player.jump_height == 1.6, "player tunables preserve jump height")
		_check(player.wall_jump_height == 1.5, "player tunables preserve wall jump height")
		_check(player.wall_jump_push == 5.0, "player tunables preserve wall jump push")
		_check(player.zoom_fov == 50.0, "player tunables preserve the zoom FOV")
		_check(player.zoom_speed == 120.0, "player tunables preserve the zoom speed")
		_check(player.dodge_max_charges == 2, "player tunables preserve dodge charges")
		_check(
			player.dodge_sprint_blend_time == 0.15,
			"player tunables preserve the dodge-to-sprint blend"
		)
		_check(player.vertical_hit_band == 1.2, "player tunables preserve the vertical hit band")

	for enemy_id in ["grunt", "brute", "dagger", "archer", "summoner"]:
		var enemy: EnemyTunables = registry.get_enemy_tunables(enemy_id)
		_check(enemy != null, "enemy tunables '%s' resolve by stable ID" % enemy_id)
		if enemy == null:
			continue
		var enemy_entry: Dictionary = registry.get_entry(enemy_id)
		var enemy_by_path: EnemyTunables = load(enemy_entry.get("path", ""))
		_check(
			enemy_by_path != null
				and enemy_by_path.resource_path == enemy.resource_path
				and String(enemy_by_path.id) == enemy_id,
			"enemy tunables '%s' load the same resource by path and ID" % enemy_id
		)

	var grunt: EnemyTunables = registry.get_enemy_tunables("grunt")
	_check(grunt != null and grunt.max_health == 80.0, "grunt tunables preserve max health")
	_check(grunt != null and grunt.damage == 16.0, "grunt tunables preserve damage")
	_check(grunt != null and not grunt.is_brute, "grunt tunables preserve the archetype flag")

	var brute: EnemyTunables = registry.get_enemy_tunables("brute")
	_check(brute != null and brute.max_health == 320.0, "brute tunables preserve max health")
	_check(brute != null and brute.damage == 40.0, "brute tunables preserve damage")
	_check(brute != null and brute.is_brute, "brute tunables preserve the archetype flag")
	_check(
		brute != null and brute.light_stun_immune,
		"brute tunables preserve light-stun immunity"
	)
	_check(brute != null and brute.body_height == 2.6, "brute tunables preserve body height")

	var dagger: EnemyTunables = registry.get_enemy_tunables("dagger")
	_check(dagger != null and dagger.max_health == 40.0, "dagger tunables preserve max health")
	_check(dagger != null and dagger.move_speed == 5.8, "dagger tunables preserve move speed")
	_check(dagger != null and dagger.behavior == "melee", "dagger is a melee archetype")
	_check(dagger != null and dagger.weapon_kind == "dagger", "dagger carries the dagger prop")

	var archer: EnemyTunables = registry.get_enemy_tunables("archer")
	_check(archer != null and archer.max_health == 55.0, "archer tunables preserve max health")
	_check(archer != null and archer.attack_range == 14.0, "archer tunables preserve ranged reach")
	_check(archer != null and archer.behavior == "archer", "archer is an archer archetype")
	_check(archer != null and archer.weapon_kind == "bow", "archer carries the bow prop")
	_check(archer != null and archer.preferred_range == 10.0, "archer preserves its hold distance")
	_check(archer != null and archer.bash_range == 3.0, "archer preserves its bow bash reach")
	_check(archer != null and archer.bash_damage == 6.0, "archer preserves its bow bash damage")
	_check(archer != null and archer.bash_knockback == 14.0, "archer preserves its bow bash shove")
	_check(archer != null and archer.bash_windup_time == 0.2, "archer preserves its bow bash windup")

	var summoner: EnemyTunables = registry.get_enemy_tunables("summoner")
	_check(summoner != null and summoner.max_health == 150.0, "summoner tunables preserve max health")
	_check(summoner != null and summoner.behavior == "summoner", "summoner is a summoner archetype")
	_check(summoner != null and summoner.summon_interval == 5.0, "summoner preserves its summon interval")
	_check(summoner != null and summoner.max_summons == 4, "summoner preserves its minion cap")
	_check(summoner != null and summoner.weapon_kind == "staff", "summoner carries the staff prop")
	_check(summoner != null and summoner.wear_hat, "summoner wears the cone hat")


func _test_town_content(registry) -> void:
	var layout: TownSpawnLayout = registry.get_town_spawn_layout("coastal_town_spawns")
	_check(layout != null, "the coastal town spawn layout resolves by stable ID")
	if layout != null:
		_check(
			layout.player_post_ids.size() == 4,
			"the layout authors four co-op entry posts (got %d)" % layout.player_post_ids.size()
		)
		for post_id in layout.player_post_ids:
			_check(
				TownPosts.has_post(String(post_id)),
				"player entry post '%s' resolves to a deploy-time anchor" % String(post_id)
			)
		_check(
			layout.slots.size() == 15,
			"the layout posts the fifteen-enemy occupying force (got %d)" % layout.slots.size()
		)
		var counts := {"grunt": 0, "brute": 0, "dagger": 0, "archer": 0, "summoner": 0}
		var seen_slots: Dictionary = {}
		var seen_posts: Dictionary = {}
		for slot in layout.slots:
			_check(not seen_slots.has(slot.slot), "spawn slot %d is unique" % slot.slot)
			seen_slots[slot.slot] = true
			var enemy_id := String(slot.enemy_id)
			_check(
				registry.get_enemy_tunables(enemy_id) != null,
				"slot %d references existing enemy content '%s'" % [slot.slot, enemy_id]
			)
			if counts.has(enemy_id):
				counts[enemy_id] += 1
			var post_id := String(slot.post_id)
			_check(
				TownPosts.has_post(post_id),
				"slot %d references existing post '%s'" % [slot.slot, post_id]
			)
			_check(not seen_posts.has(post_id), "post '%s' is used once" % post_id)
			seen_posts[post_id] = true
		_check(counts["grunt"] == 6, "the layout posts six grunts")
		_check(counts["brute"] == 2, "the layout posts two brutes")
		_check(counts["dagger"] == 3, "the layout posts three dagger skirmishers")
		_check(counts["archer"] == 3, "the layout posts three archers")
		_check(counts["summoner"] == 1, "the layout posts one summoner")

	var rules: TownRules = registry.get_town_rules("coastal_town_rules")
	_check(rules != null, "the coastal town rules resolve by stable ID")
	if rules != null:
		_check(
			rules.clear_countdown_ms == 60_000,
			"the clear countdown comes from town rules (got %d ms)" % rules.clear_countdown_ms
		)
		_check(
			rules.respawn_cooldown_ms >= 0,
			"the respawn cooldown is a non-negative content timing"
		)
		_check(
			rules.respawn_min_player_distance_m > 0.0,
			"the respawn safe distance is a positive content value"
		)
		_check(rules.waypoints.size() == 1, "the town rules author exactly one waypoint")
		if rules.waypoints.size() == 1:
			var waypoint: RespawnWaypointDef = rules.waypoints[0]
			_check(String(waypoint.id) == "town_spawn", "the waypoint has its stable ID")
			_check(String(waypoint.display_name) == "Town Spawn", "the waypoint has a display name")
			_check(TownPosts.has_post(String(waypoint.post_id)), "the waypoint names a valid post")
			_check(
				ResourceLoader.exists(waypoint.halo_scene_path),
				"the waypoint names an existing halo scene"
			)

	var summoner: EnemyTunables = registry.get_enemy_tunables("summoner")
	_check(
		summoner != null and String(summoner.summon_enemy_id) == "dagger",
		"the summoner names its minion archetype by stable content ID"
	)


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
		elif server_resource is PlayerTunables and client_resource is PlayerTunables:
			var server_player := server_resource as PlayerTunables
			var client_player := client_resource as PlayerTunables
			if (
				server_player.max_health != client_player.max_health
				or server_player.walk_speed != client_player.walk_speed
				or server_player.sprint_speed != client_player.sprint_speed
				or server_player.jump_height != client_player.jump_height
				or server_player.dodge_max_charges != client_player.dodge_max_charges
				or server_player.vertical_hit_band != client_player.vertical_hit_band
			):
				same_data = false
		elif server_resource is EquipmentDef and client_resource is EquipmentDef:
			var server_item := server_resource as EquipmentDef
			var client_item := client_resource as EquipmentDef
			if (
				int(server_item.slot) != int(client_item.slot)
				or String(server_item.visual_style) != String(client_item.visual_style)
				or server_item.primary_color != client_item.primary_color
				or server_item.secondary_color != client_item.secondary_color
			):
				same_data = false
		elif server_resource is EnemyTunables and client_resource is EnemyTunables:
			var server_enemy := server_resource as EnemyTunables
			var client_enemy := client_resource as EnemyTunables
			if (
				server_enemy.max_health != client_enemy.max_health
				or server_enemy.move_speed != client_enemy.move_speed
				or server_enemy.damage != client_enemy.damage
				or server_enemy.attack_range != client_enemy.attack_range
				or server_enemy.windup_time != client_enemy.windup_time
				or server_enemy.aggro_radius != client_enemy.aggro_radius
				or server_enemy.behavior != client_enemy.behavior
				or server_enemy.preferred_range != client_enemy.preferred_range
				or server_enemy.summon_interval != client_enemy.summon_interval
				or server_enemy.max_summons != client_enemy.max_summons
				or server_enemy.weapon_kind != client_enemy.weapon_kind
				or server_enemy.body_height != client_enemy.body_height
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
	var greatsword_index := _entry_index(data, "greatsword")
	data["resources"][greatsword_index]["references"][0] = "bow"
	path = _write_manifest("weapon_as_skill_reference", data)
	_assert_rejected(
		"manifest with a weapon used as a skill reference", path, ["expected 'skill'"]
	)

	data = _base_manifest()
	greatsword_index = _entry_index(data, "greatsword")
	data["resources"][greatsword_index]["skill_set"] = "missing_skill_set"
	path = _write_manifest("missing_skill_set", data)
	_assert_rejected(
		"weapon with a missing skill set", path, ["unresolved skill_set 'missing_skill_set'"]
	)

	data = _base_manifest()
	greatsword_index = _entry_index(data, "greatsword")
	data["resources"][greatsword_index]["skill_set"] = "dash_attack"
	path = _write_manifest("skill_as_skill_set", data)
	_assert_rejected(
		"weapon with a skill used as its skill set",
		path,
		["expected 'weapon_skill_set'"]
	)

	data = _base_manifest()
	var set_index := _entry_index(data, "greatsword_skills")
	data["resources"].remove_at(set_index)
	path = _write_manifest("missing_skill_set_entry", data)
	_assert_rejected(
		"manifest missing a weapon skill-set entry",
		path,
		["unresolved skill_set 'greatsword_skills'"]
	)

	data = _base_manifest()
	var player_index := _entry_index(data, "player_default")
	data["resources"][player_index]["references"] = ["missing_tunable"]
	path = _write_manifest("unresolved_tunables_reference", data)
	_assert_rejected(
		"tunables entry with a declared reference", path, ["must not declare references"]
	)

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

	var invalid_player_path := _write_invalid_player_tunables_resource()
	data = _base_manifest()
	data["resources"].append(
		{
			"id": "invalid_player_tunables",
			"type": "player_tunables",
			"path": invalid_player_path,
			"references": [],
		}
	)
	path = _write_manifest("bad_player_tunables", data)
	_assert_rejected(
		"player tunables with invalid ranges",
		path,
		[
			"max_health must be > 0",
			"walk_speed must be > 0",
			"dodge_duration must be > 0",
			"dodge_max_charges must be >= 1",
			"wall_jump_height must be > 0",
			"wall_jump_push must be > 0",
			"wall_jump_cooldown_time must be >= 0",
			"zoom_fov must be < 180",
			"zoom_speed must be > 0",
			"min_pitch_deg must be less than max_pitch_deg",
		]
	)

	var invalid_enemy_path := _write_invalid_enemy_tunables_resource()
	data = _base_manifest()
	data["resources"].append(
		{
			"id": "invalid_enemy_tunables",
			"type": "enemy_tunables",
			"path": invalid_enemy_path,
			"references": [],
		}
	)
	path = _write_manifest("bad_enemy_tunables", data)
	_assert_rejected(
		"enemy tunables with invalid ranges",
		path,
		[
			"max_health must be > 0",
			"move_speed must be > 0",
			"attack_range must be > 0",
			"aggro_radius must be > 0",
			"body_height must be > 0",
			"body_color must be in [0, 1]",
			"behavior must be one of",
			"summon_interval must be > 0",
			"max_summons must be >= 0",
			"bash_range must be > 0",
			"bash_damage must be >= 0",
			"bash_knockback must be >= 0",
			"bash_windup_time must be >= 0",
		]
	)

	var invalid_layout_path := _write_invalid_town_layout_resource()
	data = _base_manifest()
	var layout_index := _entry_index(data, "coastal_town_spawns")
	data["resources"][layout_index]["path"] = invalid_layout_path
	path = _write_manifest("bad_town_layout", data)
	_assert_rejected(
		"town layout with a dangling enemy, unknown post, and duplicate slot",
		path,
		[
			"unknown enemy content id 'missing_enemy'",
			"unknown post 'missing_post'",
			"duplicate spawn slot",
		]
	)

	var invalid_rules_path := _write_invalid_town_rules_resource()
	data = _base_manifest()
	var rules_index := _entry_index(data, "coastal_town_rules")
	data["resources"][rules_index]["path"] = invalid_rules_path
	path = _write_manifest("bad_town_rules", data)
	_assert_rejected(
		"town rules with negative and zero timings",
		path,
		[
			"clear_countdown_ms must be >= 0",
			"respawn_cooldown_ms must be >= 0",
			"respawn_min_player_distance_m must be > 0",
			"display_name must not be empty",
			"references unknown post 'missing_post'",
			"duplicate waypoint ID 'town_spawn'",
		]
	)

	var invalid_summon_path := _write_invalid_summon_tunables_resource()
	data = _base_manifest()
	data["resources"].append(
		{
			"id": "invalid_summon_tunables",
			"type": "enemy_tunables",
			"path": invalid_summon_path,
			"references": [],
		}
	)
	path = _write_manifest("bad_summon_reference", data)
	_assert_rejected(
		"summoner with a dangling minion archetype",
		path,
		["summon_enemy_id references unknown enemy content id 'missing_enemy'"]
	)

	data = _base_manifest()
	var wrong_type_path := _write_wrong_type_equipment_resource()
	data["resources"].append(
		{
			"id": "wrong_type_equipment",
			"type": "equipment",
			"path": wrong_type_path,
			"references": [],
		}
	)
	path = _write_manifest("bad_equipment_type", data)
	_assert_rejected(
		"equipment entry pointing at a WeaponDef",
		path,
		["is not a equipmentdef"]
	)

	data = _base_manifest()
	var invalid_slot_path := _write_invalid_equipment_slot_resource()
	data["resources"].append(
		{
			"id": "invalid_equipment_slot",
			"type": "equipment",
			"path": invalid_slot_path,
			"references": [],
		}
	)
	path = _write_manifest("bad_equipment_slot", data)
	_assert_rejected(
		"equipment with an invalid slot",
		path,
		["slot 99 is outside valid range"]
	)

	data = _base_manifest()
	var iron_index := _entry_index(data, "iron_helm")
	data["resources"][iron_index]["id"] = "travellers_hood"
	path = _write_manifest("duplicate_equipment_id", data)
	_assert_rejected(
		"duplicate equipment stable ID", path, ["duplicate stable id"]
	)

	data = _base_manifest()
	iron_index = _entry_index(data, "iron_helm")
	data["resources"][iron_index]["references"] = ["dash_attack"]
	path = _write_manifest("equipment_references", data)
	_assert_rejected(
		"equipment declaring a skill reference",
		path,
		["equipment entries must not declare references"]
	)

	data = _base_manifest()
	iron_index = _entry_index(data, "iron_helm")
	data["resources"][iron_index]["path"] = "res://resources/equipment/missing_helm.tres"
	path = _write_manifest("missing_equipment_path", data)
	_assert_rejected(
		"equipment with a missing resource", path, ["does not exist"]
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


func _errors_contain(errors: Array[String], fragment: String) -> bool:
	var joined := "\n".join(PackedStringArray(errors)).to_lower()
	return joined.contains(fragment.to_lower())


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


func _write_invalid_player_tunables_resource() -> String:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_RESOURCE_DIR))
	var source: PlayerTunables = load("res://resources/tunables/player_default.tres")
	if source == null:
		_check(false, "could not load source PlayerTunables for range fixture")
		return ""
	var invalid: PlayerTunables = source.duplicate(true)
	invalid.id = &"invalid_player_tunables"
	invalid.max_health = 0.0
	invalid.walk_speed = 0.0
	invalid.dodge_duration = 0.0
	invalid.dodge_max_charges = 0
	invalid.wall_jump_height = 0.0
	invalid.wall_jump_push = 0.0
	invalid.wall_jump_cooldown_time = -1.0
	invalid.zoom_fov = 180.0
	invalid.zoom_speed = 0.0
	invalid.min_pitch_deg = 90.0
	invalid.max_pitch_deg = -90.0
	var error := ResourceSaver.save(invalid, TEMP_INVALID_PLAYER_PATH)
	if error != OK:
		_check(false, "could not generate invalid player tunables: %s" % error_string(error))
		return ""
	_temp_files.append(TEMP_INVALID_PLAYER_PATH)
	return TEMP_INVALID_PLAYER_PATH


func _write_invalid_enemy_tunables_resource() -> String:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_RESOURCE_DIR))
	var source: EnemyTunables = load("res://resources/tunables/brute.tres")
	if source == null:
		_check(false, "could not load source EnemyTunables for range fixture")
		return ""
	var invalid: EnemyTunables = source.duplicate(true)
	invalid.id = &"invalid_enemy_tunables"
	invalid.max_health = 0.0
	invalid.move_speed = 0.0
	invalid.attack_range = 0.0
	invalid.aggro_radius = -1.0
	invalid.body_height = 0.0
	invalid.body_color = Color(2.0, 0.0, 0.0, 1.0)
	invalid.behavior = "flyer"
	invalid.summon_interval = -1.0
	invalid.max_summons = -1
	invalid.bash_range = 0.0
	invalid.bash_damage = -1.0
	invalid.bash_knockback = -1.0
	invalid.bash_windup_time = -1.0
	var error := ResourceSaver.save(invalid, TEMP_INVALID_ENEMY_PATH)
	if error != OK:
		_check(false, "could not generate invalid enemy tunables: %s" % error_string(error))
		return ""
	_temp_files.append(TEMP_INVALID_ENEMY_PATH)
	return TEMP_INVALID_ENEMY_PATH


func _write_invalid_town_layout_resource() -> String:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_RESOURCE_DIR))
	var source: TownSpawnLayout = load("res://resources/town/coastal_town_spawns.tres")
	if source == null:
		_check(false, "could not load source TownSpawnLayout for fixture")
		return ""
	var invalid: TownSpawnLayout = source.duplicate(true)
	# The manifest keeps the checked-in ID, so the fixture keeps it too.
	# Duplicate the first slot index on the second slot.
	invalid.slots[1].slot = invalid.slots[0].slot
	invalid.slots[2].enemy_id = &"missing_enemy"
	invalid.slots[3].post_id = &"missing_post"
	var error := ResourceSaver.save(invalid, TEMP_INVALID_LAYOUT_PATH)
	if error != OK:
		_check(false, "could not generate invalid town layout: %s" % error_string(error))
		return ""
	_temp_files.append(TEMP_INVALID_LAYOUT_PATH)
	return TEMP_INVALID_LAYOUT_PATH


func _write_invalid_town_rules_resource() -> String:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_RESOURCE_DIR))
	var source: TownRules = load("res://resources/town/coastal_town_rules.tres")
	if source == null:
		_check(false, "could not load source TownRules for fixture")
		return ""
	var invalid: TownRules = source.duplicate(true)
	invalid.clear_countdown_ms = -1
	invalid.respawn_cooldown_ms = -1
	invalid.respawn_min_player_distance_m = 0.0
	# Resource references are shared by a shallow duplicate at this depth, so
	# copy each waypoint before mutating the fixture.
	var copied_waypoints: Array[RespawnWaypointDef] = []
	for waypoint in invalid.waypoints:
		copied_waypoints.append(waypoint.duplicate(true))
	invalid.waypoints = copied_waypoints
	if not invalid.waypoints.is_empty():
		invalid.waypoints[0].display_name = ""
		invalid.waypoints[0].post_id = &"missing_post"
		var duplicate: RespawnWaypointDef = invalid.waypoints[0].duplicate(true)
		duplicate.display_name = "Duplicate spawn"
		duplicate.post_id = &"player_east_gate"
		invalid.waypoints.append(duplicate)
	var error := ResourceSaver.save(invalid, TEMP_INVALID_RULES_PATH)
	if error != OK:
		_check(false, "could not generate invalid town rules: %s" % error_string(error))
		return ""
	_temp_files.append(TEMP_INVALID_RULES_PATH)
	return TEMP_INVALID_RULES_PATH


func _write_invalid_summon_tunables_resource() -> String:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_RESOURCE_DIR))
	var source: EnemyTunables = load("res://resources/tunables/summoner.tres")
	if source == null:
		_check(false, "could not load source summoner tunables for fixture")
		return ""
	var invalid: EnemyTunables = source.duplicate(true)
	invalid.id = &"invalid_summon_tunables"
	invalid.summon_enemy_id = &"missing_enemy"
	var error := ResourceSaver.save(invalid, TEMP_INVALID_SUMMON_PATH)
	if error != OK:
		_check(false, "could not generate invalid summon tunables: %s" % error_string(error))
		return ""
	_temp_files.append(TEMP_INVALID_SUMMON_PATH)
	return TEMP_INVALID_SUMMON_PATH


func _write_wrong_type_equipment_resource() -> String:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_RESOURCE_DIR))
	var source: WeaponDef = load("res://resources/weapons/greatsword.tres")
	if source == null:
		_check(false, "could not load a source WeaponDef for the equipment-type fixture")
		return ""
	var wrong_type: WeaponDef = source.duplicate(true)
	wrong_type.id = &"wrong_type_equipment"
	var error := ResourceSaver.save(wrong_type, TEMP_WRONG_TYPE_EQUIPMENT_PATH)
	if error != OK:
		_check(false, "could not generate wrong-type equipment fixture: %s" % error_string(error))
		return ""
	_temp_files.append(TEMP_WRONG_TYPE_EQUIPMENT_PATH)
	return TEMP_WRONG_TYPE_EQUIPMENT_PATH


func _write_invalid_equipment_slot_resource() -> String:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_RESOURCE_DIR))
	var source: EquipmentDef = load("res://resources/equipment/travellers_hood.tres")
	if source == null:
		_check(false, "could not load a source EquipmentDef for the slot fixture")
		return ""
	var invalid: EquipmentDef = source.duplicate(true)
	invalid.id = &"invalid_equipment_slot"
	invalid.slot = 99
	var error := ResourceSaver.save(invalid, TEMP_INVALID_EQUIPMENT_SLOT_PATH)
	if error != OK:
		_check(false, "could not generate invalid equipment slot fixture: %s" % error_string(error))
		return ""
	_temp_files.append(TEMP_INVALID_EQUIPMENT_SLOT_PATH)
	return TEMP_INVALID_EQUIPMENT_SLOT_PATH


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
		if class_name_filter == "PlayerTunables" and not resource is PlayerTunables:
			continue
		if class_name_filter == "EnemyTunables" and not resource is EnemyTunables:
			continue
		if class_name_filter == "TownSpawnLayout" and not resource is TownSpawnLayout:
			continue
		if class_name_filter == "TownRules" and not resource is TownRules:
			continue
		if class_name_filter == "EquipmentDef" and not resource is EquipmentDef:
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
	if resource is PlayerTunables:
		return String((resource as PlayerTunables).id)
	if resource is EnemyTunables:
		return String((resource as EnemyTunables).id)
	if resource is TownSpawnLayout:
		return String((resource as TownSpawnLayout).id)
	if resource is TownRules:
		return String((resource as TownRules).id)
	if resource is EquipmentDef:
		return String((resource as EquipmentDef).id)
	return ""


func _content_color_valid(color: Color) -> bool:
	return (
		color.r >= 0.0 and color.r <= 1.0
		and color.g >= 0.0 and color.g <= 1.0
		and color.b >= 0.0 and color.b <= 1.0
		and color.a >= 0.0 and color.a <= 1.0
	)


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
