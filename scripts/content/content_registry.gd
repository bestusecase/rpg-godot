class_name ContentRegistry
extends RefCounted

## Validated, immutable-by-convention content lookup for both headless servers
## and clients. This class intentionally has no Node, HUD, input, or scene-tree
## dependencies so the same validation path runs in tests, the dedicated server,
## the deploy worker, and a connected client.
##
## Entry point:
##     var result := ContentRegistry.load_and_validate("res://content/manifest.json")
##     if result.is_valid():
##         var greatsword := result.registry.get_weapon("greatsword")
##
## A Result only exposes a registry after every manifest, resource, identifier,
## reference, and range check succeeds. Callers therefore never activate a
## partially loaded content pack. Result.failure further distinguishes a broken
## pack (INVALID) from a well-formed pack this build cannot speak
## (INCOMPATIBLE).

const ManifestReader = preload("res://scripts/content/content_manifest.gd")
const TownPostsScript = preload("res://scripts/town_posts.gd")

## Why a load failed. Structural, identifier, reference, resource, and range
## problems are INVALID: the pack itself is broken. A well-formed pack whose
## compatibility range excludes the local protocol or content schema is
## INCOMPATIBLE: the pack is valid, but this build cannot speak it.
enum Failure {
	NONE,
	INVALID,
	INCOMPATIBLE,
}

const CURRENT_PROTOCOL_VERSION := 1
const CURRENT_CONTENT_SCHEMA_VERSION := ManifestReader.SCHEMA_VERSION
const REQUIRED_SKILL_SLOTS := 5

const PLAYER_POSITIVE_FIELDS: Array[String] = [
	"max_health",
	"walk_speed",
	"sprint_speed",
	"acceleration",
	"gravity",
	"mouse_sensitivity",
	"turn_speed",
	"jump_height",
	"air_jump_height",
	"wall_jump_height",
	"wall_jump_push",
	"camera_height",
	"zoom_fov",
	"zoom_speed",
	"dodge_distance",
	"dodge_duration",
	"dodge_charge_time",
	"vertical_hit_band",
]
const PLAYER_NON_NEGATIVE_FIELDS: Array[String] = [
	"regen_delay",
	"regen_per_second",
	"air_drag",
	"shoulder_offset",
	"coyote_time",
	"jump_buffer_time",
	"wall_jump_cooldown_time",
	"dodge_iframes",
	"dodge_cooldown_time",
	"dodge_sprint_blend_time",
	"aim_assist_radius",
	"combo_window",
	"input_buffer_time",
]

const ENEMY_POSITIVE_FIELDS: Array[String] = [
	"max_health",
	"move_speed",
	"attack_range",
	"attack_interval",
	"gravity",
	"aggro_radius",
	"give_up_time",
	"vertical_hit_band",
	"body_height",
	"body_radius",
	"preferred_range",
	"bash_range",
	"summon_interval",
	"projectile_speed",
	"orb_speed",
	"orb_interval",
	"orb_range",
	"projectile_lifetime",
]
const ENEMY_NON_NEGATIVE_FIELDS: Array[String] = [
	"damage",
	"windup_time",
	"active_time",
	"recovery_time",
	"return_tolerance",
	"weapon_length",
	"carried_release_stun",
	"bash_damage",
	"bash_knockback",
	"bash_windup_time",
	"max_summons",
]

const WEAPON_NON_NEGATIVE_FIELDS: Array[String] = [
	"light1_damage",
	"light2_damage",
	"finisher_damage",
	"light_windup",
	"light_active",
	"light_recovery",
	"finisher_windup",
	"finisher_active",
	"finisher_recovery",
	"light_strafe_multiplier",
	"light_stun",
	"finisher_stun",
	"finisher_knockback",
	"light_knockback",
]
const WEAPON_POSITIVE_FIELDS: Array[String] = [
	"light_range",
	"finisher_range",
	"projectile_speed",
	"projectile_lifetime",
]

const SKILL_NON_NEGATIVE_FIELDS: Array[String] = [
	"cooldown",
	"damage",
	"stun_time",
	"knockback_speed",
	"weakness_duration",
	"windup_time",
	"active_time",
	"recovery_time",
	"charge_time",
	"aim_assist_radius",
	"line_offset",
	"dash_distance",
	"dash_release_stun",
	"hop_height",
	"hop_up_time",
	"hop_down_time",
	"shot_interval",
	"launch_distance",
	"launch_duration",
	"storm_duration",
	"storm_height_band",
	"storm_tick_damage",
]
const SKILL_POSITIVE_FIELDS: Array[String] = [
	"range",
	"radius",
	"line_length",
	"line_width",
	"dash_hit_radius",
	"dash_duration",
	"dive_speed",
	"storm_radius",
	"storm_tick_interval",
	"storm_cast_range",
]


class Result:
	extends RefCounted

	## Empty when the pack passed every check; otherwise human-readable,
	## deterministic validation messages.
	var errors: Array[String] = []
	## Null unless the pack passed every check. Never partially populated.
	var registry: ContentRegistry = null
	## Failure.NONE on success, otherwise the reason class for the errors.
	var failure: Failure = Failure.NONE

	func is_valid() -> bool:
		return errors.is_empty() and registry != null and failure == Failure.NONE

	func is_invalid() -> bool:
		return failure == Failure.INVALID

	func is_incompatible() -> bool:
		return failure == Failure.INCOMPATIBLE

	func error_text() -> String:
		return "\n".join(PackedStringArray(errors))


## Resolved result of a saved or configured equipment loadout. The weapons array
## stays empty whenever any reference failed, so callers can never apply a
## partially validated loadout.
class WeaponLoadout:
	extends RefCounted

	var weapons: Array[WeaponDef] = []
	var weapon_ids: Array[String] = []
	var active_index := 0
	var errors: Array[String] = []

	func is_valid() -> bool:
		return (
			errors.is_empty()
			and not weapons.is_empty()
			and weapons.size() == weapon_ids.size()
			and active_index >= 0
			and active_index < weapons.size()
		)

	func error_text() -> String:
		return "\n".join(PackedStringArray(errors))


var manifest: ContentManifest = null

var content_schema_version := 0
var content_version := ""
var source_commit := ""
var min_protocol_version := 0
var max_protocol_version := 0
var min_content_schema_version := 0
var max_content_schema_version := 0

var _entries_by_id: Dictionary = {}
var _resources_by_id: Dictionary = {}
var _ids_by_type: Dictionary = {}


## Loads and fully validates a content pack. local_protocol_version is the
## speaking service's protocol version (server or client); packs whose
## compatibility range does not include it are rejected as incompatible.
## local_content_schema_version lets a future build prove the same contract for
## its own manifest shape; it defaults to the schema this build understands.
## Result.failure distinguishes INVALID packs from INCOMPATIBLE ones while
## Result.registry stays null for both.
static func load_and_validate(
	manifest_path: String,
	local_protocol_version: int = CURRENT_PROTOCOL_VERSION,
	cache_mode: ResourceLoader.CacheMode = ResourceLoader.CACHE_MODE_REUSE,
	local_content_schema_version: int = CURRENT_CONTENT_SCHEMA_VERSION
) -> Result:
	var result := Result.new()
	var parsed_manifest: ContentManifest = ManifestReader.read_and_validate(manifest_path, result.errors)
	if parsed_manifest == null:
		result.failure = Failure.INVALID
		return result

	var registry := ContentRegistry.new()
	result.failure = registry._load(
		parsed_manifest,
		result.errors,
		local_protocol_version,
		local_content_schema_version,
		cache_mode
	)
	if result.failure == Failure.NONE and result.errors.is_empty():
		result.registry = registry
	elif result.failure == Failure.NONE:
		# A validator without errors but without a valid pack is a bug; never
		# publish it and make the failure classification conservative.
		result.failure = Failure.INVALID
	return result


func _load(
	parsed_manifest: ContentManifest,
	errors: Array[String],
	local_protocol_version: int,
	local_content_schema_version: int,
	cache_mode: ResourceLoader.CacheMode
) -> Failure:
	manifest = parsed_manifest
	content_schema_version = manifest.schema_version
	content_version = manifest.content_version
	source_commit = manifest.source_commit
	min_protocol_version = manifest.min_protocol_version
	max_protocol_version = manifest.max_protocol_version
	min_content_schema_version = manifest.min_content_schema_version
	max_content_schema_version = manifest.max_content_schema_version

	if (
		local_protocol_version < min_protocol_version
		or local_protocol_version > max_protocol_version
	):
		errors.append(
			(
				"content '%s' requires protocol %d..%d, but this build speaks protocol %d"
				% [
					content_version,
					min_protocol_version,
					max_protocol_version,
					local_protocol_version,
				]
			)
		)
		return Failure.INCOMPATIBLE

	if (
		local_content_schema_version < min_content_schema_version
		or local_content_schema_version > max_content_schema_version
	):
		errors.append(
			(
				"content '%s' requires content schema %d..%d, but this build supports schema %d"
				% [
					content_version,
					min_content_schema_version,
					max_content_schema_version,
					local_content_schema_version,
				]
			)
		)
		return Failure.INCOMPATIBLE

	_load_resources(errors, cache_mode)
	if not errors.is_empty():
		return Failure.INVALID

	_validate_resources(errors)
	if not errors.is_empty():
		return Failure.INVALID

	return Failure.NONE


func _load_resources(errors: Array[String], cache_mode: ResourceLoader.CacheMode) -> void:
	for index in manifest.entries.size():
		var entry: Dictionary = manifest.entries[index]
		var id: String = entry["id"]
		var expected_type: String = entry["type"]
		var path: String = entry["path"]
		var label := "%s '%s'" % [expected_type, id]

		var resource: Resource = ResourceLoader.load(path, "", cache_mode)
		if resource == null:
			errors.append("%s: could not load resource %s" % [label, path])
			continue
		if not _resource_has_type(resource, expected_type):
			errors.append(
				"%s: resource at %s is not a %s" % [label, path, _expected_class(expected_type)]
			)
			continue

		var resource_id := _resource_stable_id(resource)
		if resource_id != id:
			errors.append(
				"%s: resource declares id '%s' at %s, expected '%s'"
				% [label, resource_id, path, id]
			)
			continue

		_entries_by_id[id] = entry
		_resources_by_id[id] = resource
		if not _ids_by_type.has(expected_type):
			_ids_by_type[expected_type] = []
		_ids_by_type[expected_type].append(id)


func _validate_resources(errors: Array[String]) -> void:
	for entry in manifest.entries:
		match entry["type"]:
			"weapon":
				_validate_weapon(entry, errors)
			"skill":
				_validate_skill(entry, errors)
			"weapon_skill_set":
				_validate_skill_set(entry, errors)
			"player_tunables":
				_validate_player_tunables(entry, errors)
			"enemy_tunables":
				_validate_enemy_tunables(entry, errors)
			"town_spawn_layout":
				_validate_town_spawn_layout(entry, errors)
			"town_rules":
				_validate_town_rules(entry, errors)
			"equipment":
				_validate_equipment(entry, errors)


func _validate_weapon(entry: Dictionary, errors: Array[String]) -> void:
	var id: String = entry["id"]
	var weapon: WeaponDef = get_weapon(id)
	var label := "weapon '%s'" % id
	if weapon == null:
		errors.append("%s: resource was not loaded" % label)
		return

	_validate_enum(
		int(weapon.visual_style),
		0,
		int(WeaponDef.VisualStyle.BOW),
		"visual_style",
		label,
		errors
	)
	_validate_enum(
		int(weapon.attack_mode),
		0,
		int(WeaponDef.AttackMode.PROJECTILE),
		"attack_mode",
		label,
		errors
	)
	_validate_enum(
		int(weapon.air_mode),
		0,
		int(WeaponDef.AirMode.CONTINUE_COMBO),
		"air_mode",
		label,
		errors
	)

	for field in WEAPON_NON_NEGATIVE_FIELDS:
		_validate_non_negative(float(weapon.get(field)), field, label, errors)
	for field in WEAPON_POSITIVE_FIELDS:
		_validate_positive(float(weapon.get(field)), field, label, errors)

	if weapon.attack_mode == WeaponDef.AttackMode.PROJECTILE:
		_validate_positive(weapon.projectile_speed, "projectile_speed", label, errors)

	if weapon.air_mode == WeaponDef.AirMode.AIR_SLASH:
		_validate_non_negative(weapon.air_slash_damage, "air_slash_damage", label, errors)
		_validate_non_negative(weapon.air_slash_stun, "air_slash_stun", label, errors)
		_validate_non_negative(
			weapon.air_slash_knockback, "air_slash_knockback", label, errors
		)
		_validate_positive(weapon.air_slash_range, "air_slash_range", label, errors)
		_validate_arc(weapon.air_slash_arc_degrees, "air_slash_arc_degrees", label, errors)
		_validate_non_negative(weapon.air_slash_windup, "air_slash_windup", label, errors)
		_validate_non_negative(weapon.air_slash_active, "air_slash_active", label, errors)
		_validate_non_negative(weapon.air_slash_recovery, "air_slash_recovery", label, errors)

	var skill_set_id: String = entry.get("skill_set", "")
	if skill_set_id.is_empty():
		errors.append("%s: manifest entry has no skill_set reference" % label)
		return
	var skill_set: WeaponSkillSet = get_weapon_skill_set(skill_set_id)
	if skill_set == null:
		errors.append("%s: unresolved skill set '%s'" % [label, skill_set_id])
		return
	if weapon.skills == null:
		errors.append("%s: has no WeaponSkillSet assigned" % label)
		return
	if weapon.skills.resource_path != skill_set.resource_path:
		errors.append(
			"%s: assigned skill set is %s but manifest skill_set '%s' is %s"
			% [label, weapon.skills.resource_path, skill_set_id, skill_set.resource_path]
		)
	if String(weapon.skills.id) != skill_set_id:
		errors.append(
			"%s: assigned skill set declares id '%s', expected '%s'"
			% [label, String(weapon.skills.id), skill_set_id]
		)

	var actual_ids := _skill_ids(skill_set, "%s skill_set '%s'" % [label, skill_set_id], errors)
	var declared_ids: Array[String] = entry["references"]
	if not _same_ids(declared_ids, actual_ids):
		errors.append(
			"%s: manifest references %s do not match skill set order %s"
			% [label, _join_ids(declared_ids), _join_ids(actual_ids)]
		)


func _validate_skill_set(entry: Dictionary, errors: Array[String]) -> void:
	var id: String = entry["id"]
	var skill_set: WeaponSkillSet = get_weapon_skill_set(id)
	var label := "weapon_skill_set '%s'" % id
	if skill_set == null:
		errors.append("%s: resource was not loaded" % label)
		return

	if skill_set.skills.size() != REQUIRED_SKILL_SLOTS:
		errors.append(
			"%s: must contain exactly %d skills (got %d)"
			% [label, REQUIRED_SKILL_SLOTS, skill_set.skills.size()]
		)

	var actual_ids := _skill_ids(skill_set, label, errors)
	var declared_ids: Array[String] = entry["references"]
	if not _same_ids(declared_ids, actual_ids):
		errors.append(
			"%s: manifest references %s do not match slot order %s"
			% [label, _join_ids(declared_ids), _join_ids(actual_ids)]
		)


func _validate_skill(entry: Dictionary, errors: Array[String]) -> void:
	var id: String = entry["id"]
	var skill: SkillDef = get_skill(id)
	var label := "skill '%s'" % id
	if skill == null:
		errors.append("%s: resource was not loaded" % label)
		return

	_validate_enum(
		int(skill.behavior), 0, int(SkillDef.Behavior.STORM), "behavior", label, errors
	)
	for field in SKILL_NON_NEGATIVE_FIELDS:
		_validate_non_negative(float(skill.get(field)), field, label, errors)
	for field in SKILL_POSITIVE_FIELDS:
		_validate_positive(float(skill.get(field)), field, label, errors)
	_validate_arc(skill.arc_degrees, "arc_degrees", label, errors)

	if skill.projectile_count < 0:
		errors.append(
			"%s: projectile_count must be >= 0 (got %d)" % [label, skill.projectile_count]
		)
	if skill.hit_kind.strip_edges().is_empty():
		errors.append("%s: hit_kind must not be empty" % label)


func _validate_player_tunables(entry: Dictionary, errors: Array[String]) -> void:
	var id: String = entry["id"]
	var tunables: PlayerTunables = get_player_tunables(id)
	var label := "player_tunables '%s'" % id
	if tunables == null:
		errors.append("%s: resource was not loaded" % label)
		return

	for field in PLAYER_POSITIVE_FIELDS:
		_validate_positive(float(tunables.get(field)), field, label, errors)
	for field in PLAYER_NON_NEGATIVE_FIELDS:
		_validate_non_negative(float(tunables.get(field)), field, label, errors)

	_validate_unit(tunables.air_control, "air_control", label, errors)
	if tunables.dodge_max_charges < 1:
		errors.append(
			"%s: dodge_max_charges must be >= 1 (got %d)"
			% [label, tunables.dodge_max_charges]
		)
	_validate_pitch(
		tunables.min_pitch_deg, tunables.max_pitch_deg, label, errors
	)
	if tunables.zoom_fov >= 180.0:
		errors.append(
			"%s: zoom_fov must be < 180 (got %s)" % [label, tunables.zoom_fov]
		)


func _validate_enemy_tunables(entry: Dictionary, errors: Array[String]) -> void:
	var id: String = entry["id"]
	var tunables: EnemyTunables = get_enemy_tunables(id)
	var label := "enemy_tunables '%s'" % id
	if tunables == null:
		errors.append("%s: resource was not loaded" % label)
		return

	for field in ENEMY_POSITIVE_FIELDS:
		_validate_positive(float(tunables.get(field)), field, label, errors)
	for field in ENEMY_NON_NEGATIVE_FIELDS:
		_validate_non_negative(float(tunables.get(field)), field, label, errors)

	if not EnemyTunables.BEHAVIORS.has(tunables.behavior):
		errors.append(
			"%s: behavior must be one of %s (got '%s')"
			% [label, ", ".join(PackedStringArray(EnemyTunables.BEHAVIORS)), tunables.behavior]
		)
	if not EnemyTunables.WEAPON_KINDS.has(tunables.weapon_kind):
		errors.append(
			"%s: weapon_kind must be one of %s (got '%s')"
			% [
				label,
				", ".join(PackedStringArray(EnemyTunables.WEAPON_KINDS)),
				tunables.weapon_kind,
			]
		)

	_validate_color(tunables.body_color, "body_color", label, errors)

	if tunables.behavior == "summoner":
		var summon_id := String(tunables.summon_enemy_id)
		if not ManifestReader.is_valid_stable_id(summon_id):
			errors.append(
				"%s: summon_enemy_id '%s' must be a valid stable ID"
				% [label, summon_id]
			)
		elif get_enemy_tunables(summon_id) == null:
			errors.append(
				"%s: summon_enemy_id references unknown enemy content ID '%s'"
				% [label, summon_id]
			)


func _validate_town_spawn_layout(entry: Dictionary, errors: Array[String]) -> void:
	var id: String = entry["id"]
	var layout: TownSpawnLayout = get_town_spawn_layout(id)
	var label := "town_spawn_layout '%s'" % id
	if layout == null:
		errors.append("%s: resource was not loaded" % label)
		return

	if layout.player_post_ids.is_empty():
		errors.append("%s: player_post_ids must not be empty" % label)
	var seen_player_posts: Dictionary = {}
	for index in layout.player_post_ids.size():
		var post_id := String(layout.player_post_ids[index])
		if not TownPostsScript.has_post(post_id):
			errors.append(
				"%s: player_post_ids[%d] references unknown post '%s'"
				% [label, index, post_id]
			)
			continue
		if seen_player_posts.has(post_id):
			errors.append(
				"%s: player_post_ids has duplicate post '%s'" % [label, post_id]
			)
			continue
		seen_player_posts[post_id] = true

	if layout.slots.is_empty():
		errors.append("%s: slots must not be empty" % label)
	var seen_slots: Dictionary = {}
	var seen_posts: Dictionary = {}
	for index in layout.slots.size():
		var slot: TownSpawnSlot = layout.slots[index]
		var slot_label := "%s slots[%d]" % [label, index]
		if slot == null:
			errors.append("%s: entry must be a TownSpawnSlot" % slot_label)
			continue
		if slot.slot < 0:
			errors.append("%s: slot must be >= 0 (got %d)" % [slot_label, slot.slot])
		elif seen_slots.has(slot.slot):
			errors.append("%s: duplicate spawn slot %d" % [slot_label, slot.slot])
		else:
			seen_slots[slot.slot] = true

		var enemy_id := String(slot.enemy_id)
		if not ManifestReader.is_valid_stable_id(enemy_id):
			errors.append(
				"%s: enemy_id '%s' is not a valid stable ID" % [slot_label, enemy_id]
			)
		elif get_enemy_tunables(enemy_id) == null:
			errors.append(
				"%s: references unknown enemy content ID '%s'" % [slot_label, enemy_id]
			)

		var post_id := String(slot.post_id)
		if not TownPostsScript.has_post(post_id):
			errors.append("%s: references unknown post '%s'" % [slot_label, post_id])
		elif seen_posts.has(post_id):
			errors.append(
				"%s: post '%s' is already used by slot %d"
				% [slot_label, post_id, int(seen_posts[post_id])]
			)
		else:
			seen_posts[post_id] = slot.slot


func _validate_equipment(entry: Dictionary, errors: Array[String]) -> void:
	var id: String = entry["id"]
	var equipment: EquipmentDef = get_equipment(id)
	var label := "equipment '%s'" % id
	if equipment == null:
		errors.append("%s: resource was not loaded" % label)
		return

	if not EquipmentDef.is_valid_slot(int(equipment.slot)):
		errors.append(
			"%s: slot %d is outside valid range %d..%d"
			% [
				label,
				int(equipment.slot),
				int(EquipmentDef.Slot.WEAPON),
				int(EquipmentDef.Slot.ACCESSORY_2),
			]
		)
	elif equipment.slot == EquipmentDef.Slot.WEAPON:
		errors.append("%s: cosmetic equipment cannot use the weapon slot" % label)
	if equipment.display_name.strip_edges().is_empty():
		errors.append("%s: display_name must not be empty" % label)
	if String(equipment.visual_style).strip_edges().is_empty():
		errors.append("%s: visual_style must not be empty" % label)
	_validate_color(equipment.primary_color, "primary_color", label, errors)
	_validate_color(equipment.secondary_color, "secondary_color", label, errors)


func _validate_town_rules(entry: Dictionary, errors: Array[String]) -> void:
	var id: String = entry["id"]
	var rules: TownRules = get_town_rules(id)
	var label := "town_rules '%s'" % id
	if rules == null:
		errors.append("%s: resource was not loaded" % label)
		return

	if rules.clear_countdown_ms < 0:
		errors.append(
			"%s: clear_countdown_ms must be >= 0 (got %d)"
			% [label, rules.clear_countdown_ms]
		)
	if rules.respawn_cooldown_ms < 0:
		errors.append(
			"%s: respawn_cooldown_ms must be >= 0 (got %d)"
			% [label, rules.respawn_cooldown_ms]
		)
	_validate_positive(
		rules.respawn_min_player_distance_m,
		"respawn_min_player_distance_m",
		label,
		errors
	)
	if rules.respawn_invulnerability_ms < 0:
		errors.append(
			"%s: respawn_invulnerability_ms must be >= 0 (got %d)"
			% [label, rules.respawn_invulnerability_ms]
		)

	var seen_waypoints: Dictionary = {}
	for index in rules.waypoints.size():
		var waypoint: RespawnWaypointDef = rules.waypoints[index]
		var waypoint_label := "%s waypoints[%d]" % [label, index]
		if waypoint == null:
			errors.append("%s: entry must be a RespawnWaypointDef" % waypoint_label)
			continue
		var waypoint_id := String(waypoint.id)
		if not ManifestReader.is_valid_stable_id(waypoint_id):
			errors.append(
				"%s: id '%s' is not a valid stable ID" % [waypoint_label, waypoint_id]
			)
		elif seen_waypoints.has(waypoint_id):
			errors.append(
				"%s: duplicate waypoint ID '%s' (already used by waypoints[%d])"
				% [waypoint_label, waypoint_id, int(seen_waypoints[waypoint_id])]
			)
		else:
			seen_waypoints[waypoint_id] = index
		if String(waypoint.display_name).strip_edges().is_empty():
			errors.append("%s: display_name must not be empty" % waypoint_label)
		var post_id := String(waypoint.post_id)
		if not TownPostsScript.has_post(post_id):
			errors.append(
				"%s: references unknown post '%s'" % [waypoint_label, post_id]
			)
		var halo_path := String(waypoint.halo_scene_path)
		if halo_path.strip_edges().is_empty():
			errors.append("%s: halo_scene_path must not be empty" % waypoint_label)
		elif not ResourceLoader.exists(halo_path):
			errors.append(
				"%s: halo_scene_path does not exist: %s" % [waypoint_label, halo_path]
			)
		elif not ResourceLoader.load(halo_path) is PackedScene:
			errors.append(
				"%s: halo_scene_path is not a PackedScene: %s"
				% [waypoint_label, halo_path]
			)


func _skill_ids(
	skill_set: WeaponSkillSet, label: String, errors: Array[String]
) -> Array[String]:
	var ids: Array[String] = []
	for slot in skill_set.skills.size():
		var skill = skill_set.skills[slot]
		if skill == null:
			errors.append("%s: slot %d is empty" % [label, slot + 1])
			continue
		if not skill is SkillDef:
			errors.append("%s: slot %d is not a SkillDef" % [label, slot + 1])
			continue

		var skill_id := String(skill.id)
		if skill_id.is_empty():
			errors.append("%s: slot %d has an empty stable ID" % [label, slot + 1])
			continue
		ids.append(skill_id)

		if not _resources_by_id.has(skill_id):
			errors.append("%s: slot %d references unregistered skill '%s'" % [label, slot + 1, skill_id])
			continue
		var registered: SkillDef = get_skill(skill_id)
		if registered == null:
			errors.append(
				"%s: slot %d stable ID '%s' is not registered as a skill"
				% [label, slot + 1, skill_id]
			)
		elif registered.resource_path != skill.resource_path:
			errors.append(
				"%s: slot %d skill '%s' loads %s but the manifest maps it to %s"
				% [
					label,
					slot + 1,
					skill_id,
					skill.resource_path,
					registered.resource_path,
				]
			)
	return ids


func _validate_enum(
	value: int, minimum: int, maximum: int, field: String, label: String, errors: Array[String]
) -> void:
	if value < minimum or value > maximum:
		errors.append(
			"%s: %s %d is outside valid range %d..%d"
			% [label, field, value, minimum, maximum]
		)


func _validate_non_negative(
	value: float, field: String, label: String, errors: Array[String]
) -> void:
	if not is_finite(value):
		errors.append("%s: %s must be finite" % [label, field])
	elif value < 0.0:
		errors.append("%s: %s must be >= 0 (got %s)" % [label, field, value])


func _validate_positive(
	value: float, field: String, label: String, errors: Array[String]
) -> void:
	if not is_finite(value):
		errors.append("%s: %s must be finite" % [label, field])
	elif value <= 0.0:
		errors.append("%s: %s must be > 0 (got %s)" % [label, field, value])


func _validate_arc(
	value: float, field: String, label: String, errors: Array[String]
) -> void:
	if not is_finite(value):
		errors.append("%s: %s must be finite" % [label, field])
	elif value <= 0.0 or value > 360.0:
		errors.append("%s: %s must be in (0, 360] (got %s)" % [label, field, value])


func _validate_unit(
	value: float, field: String, label: String, errors: Array[String]
) -> void:
	if not is_finite(value):
		errors.append("%s: %s must be finite" % [label, field])
	elif value < 0.0 or value > 1.0:
		errors.append("%s: %s must be in [0, 1] (got %s)" % [label, field, value])


func _validate_pitch(
	minimum: float, maximum: float, label: String, errors: Array[String]
) -> void:
	if not is_finite(minimum) or not is_finite(maximum):
		errors.append("%s: camera pitch limits must be finite" % label)
		return
	if minimum < -90.0 or maximum > 90.0:
		errors.append(
			"%s: camera pitch limits must stay within -90..90 (got %s..%s)"
			% [label, minimum, maximum]
		)
	if minimum >= maximum:
		errors.append(
			"%s: min_pitch_deg must be less than max_pitch_deg (got %s..%s)"
			% [label, minimum, maximum]
		)


func _validate_color(
	value: Color, field: String, label: String, errors: Array[String]
) -> void:
	for component in [value.r, value.g, value.b, value.a]:
		_validate_unit(float(component), field, label, errors)


func _resource_has_type(resource: Resource, type: String) -> bool:
	match type:
		"weapon":
			return resource is WeaponDef
		"skill":
			return resource is SkillDef
		"weapon_skill_set":
			return resource is WeaponSkillSet
		"player_tunables":
			return resource is PlayerTunables
		"enemy_tunables":
			return resource is EnemyTunables
		"town_spawn_layout":
			return resource is TownSpawnLayout
		"town_rules":
			return resource is TownRules
		"equipment":
			return resource is EquipmentDef
	return false


func _expected_class(type: String) -> String:
	match type:
		"weapon":
			return "WeaponDef"
		"skill":
			return "SkillDef"
		"weapon_skill_set":
			return "WeaponSkillSet"
		"player_tunables":
			return "PlayerTunables"
		"enemy_tunables":
			return "EnemyTunables"
		"town_spawn_layout":
			return "TownSpawnLayout"
		"town_rules":
			return "TownRules"
		"equipment":
			return "EquipmentDef"
	return type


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


## Saved references are strings (or StringNames when built in memory). Values
## are returned verbatim so padded IDs and resource paths fail the stable-ID
## grammar instead of being trimmed into a match.
func _saved_id(value: Variant) -> String:
	if typeof(value) == TYPE_STRING or typeof(value) == TYPE_STRING_NAME:
		return String(value)
	return ""


func _same_ids(left: Array[String], right: Array[String]) -> bool:
	if left.size() != right.size():
		return false
	for index in left.size():
		if left[index] != right[index]:
			return false
	return true


func _join_ids(ids: Array[String]) -> String:
	var parts := PackedStringArray()
	for id in ids:
		parts.append(id)
	return ", ".join(parts)


## Returns the stable ID of every entry, optionally filtered by manifest type.
## The result is sorted for deterministic snapshots and diagnostics.
func get_ids(type_filter: String = "") -> Array[String]:
	var ids: Array[String] = []
	if type_filter.is_empty():
		for entry in manifest.entries:
			ids.append(entry["id"])
	else:
		for id in _ids_by_type.get(type_filter, []):
			ids.append(String(id))
	ids.sort()
	return ids


## Returns the stable IDs in manifest (content) order, optionally filtered by
## manifest type. The equipment screen uses this ordering for its inventory so
## content authors control the display order inside a slot.
func get_ids_in_order(type_filter: String = "") -> Array[String]:
	var ids: Array[String] = []
	for entry in manifest.entries:
		if not type_filter.is_empty() and String(entry["type"]) != type_filter:
			continue
		ids.append(String(entry["id"]))
	return ids


func has_id(id: String) -> bool:
	return _resources_by_id.has(id)


## Returns the manifest type of a registered stable ID, or an empty string when
## the ID is unknown.
func get_id_type(id: String) -> String:
	var entry := get_entry(id)
	return String(entry.get("type", ""))


## Resolves an ordered saved equipment loadout and its equipped selection
## through this validated registry. IDs are checked for registration, duplicate
## entries, and the expected `weapon` type before anything is returned. Invalid
## results carry no weapons, so a caller cannot partially equip a corrupt save.
func resolve_weapon_loadout(
	weapon_ids: Array, equipped_weapon_id: String
) -> WeaponLoadout:
	var result := WeaponLoadout.new()

	for value in weapon_ids:
		var id := _saved_id(value)
		if id.is_empty():
			result.errors.append("loadout weapon reference must be a non-empty stable ID")
			continue
		if not ManifestReader.is_valid_stable_id(id):
			result.errors.append("loadout weapon '%s' is not a valid stable ID" % id)
			continue
		if result.weapon_ids.has(id):
			result.errors.append("loadout weapon '%s' is duplicated" % id)
			continue
		var entry := get_entry(id)
		if entry.is_empty():
			result.errors.append("loadout weapon '%s' is not registered" % id)
			continue
		var type := String(entry.get("type", ""))
		if type != "weapon":
			result.errors.append(
				"loadout weapon '%s' is a %s, expected 'weapon'" % [id, type]
			)
			continue
		var weapon := get_weapon(id)
		if weapon == null:
			result.errors.append("loadout weapon '%s' did not load as a WeaponDef" % id)
			continue
		result.weapon_ids.append(id)
		result.weapons.append(weapon)

	if result.weapons.is_empty() and result.errors.is_empty():
		result.errors.append("loadout must contain at least one weapon")

	var equipped := _saved_id(equipped_weapon_id)
	if equipped.is_empty():
		result.errors.append("loadout equipped_weapon_id must be a non-empty stable ID")
	elif not ManifestReader.is_valid_stable_id(equipped):
		result.errors.append(
			"loadout equipped_weapon_id '%s' is not a valid stable ID" % equipped
		)
	else:
		result.active_index = result.weapon_ids.find(equipped)
		if result.active_index < 0:
			result.errors.append(
				"loadout equipped weapon '%s' is not in weapon_ids" % equipped
			)

	if not result.errors.is_empty():
		result.weapons.clear()
		result.weapon_ids.clear()
		result.active_index = 0
	return result


## Returns a defensive copy of the manifest entry for id, or an empty dictionary.
func get_entry(id: String) -> Dictionary:
	if not _entries_by_id.has(id):
		return {}
	return (_entries_by_id[id] as Dictionary).duplicate(true)


func get_resource(id: String) -> Resource:
	return _resources_by_id.get(id) as Resource


func get_weapon(id: String) -> WeaponDef:
	return _resources_by_id.get(id) as WeaponDef


func get_skill(id: String) -> SkillDef:
	return _resources_by_id.get(id) as SkillDef


func get_weapon_skill_set(id: String) -> WeaponSkillSet:
	return _resources_by_id.get(id) as WeaponSkillSet


func get_player_tunables(id: String) -> PlayerTunables:
	return _resources_by_id.get(id) as PlayerTunables


func get_enemy_tunables(id: String) -> EnemyTunables:
	return _resources_by_id.get(id) as EnemyTunables


func get_town_spawn_layout(id: String) -> TownSpawnLayout:
	return _resources_by_id.get(id) as TownSpawnLayout


func get_town_rules(id: String) -> TownRules:
	return _resources_by_id.get(id) as TownRules


func get_equipment(id: String) -> EquipmentDef:
	return _resources_by_id.get(id) as EquipmentDef


func describe() -> String:
	return (
		"content %s (schema %d, source %s): %d weapons, %d skill sets, %d skills, %d player tunables, %d enemy tunables, %d town layouts, %d town rule sets, %d equipment"
		% [
			content_version,
			content_schema_version,
			source_commit,
			get_ids("weapon").size(),
			get_ids("weapon_skill_set").size(),
			get_ids("skill").size(),
			get_ids("player_tunables").size(),
			get_ids("enemy_tunables").size(),
			get_ids("town_spawn_layout").size(),
			get_ids("town_rules").size(),
			get_ids("equipment").size(),
		]
	)
