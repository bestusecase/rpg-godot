extends Node

## Headless acceptance scenario for the runtime content applier.
## Run: godot --headless --path . res://tests/content_applier_smoke.tscn
##
## Loads the real coastal town, then stages real candidate packs from temporary
## .tres resources. It proves scalar updates apply at a tick boundary while
## preserving health ratios, cooldown progress, dodge progress, state machines,
## HUD bindings, and structural additions; then it stages a removal and proves
## the live enemy keeps its old validated resource while new spawns lose the ID.

const TEMP_PACK_ROOT := "user://content_applier_smoke/packs"
const TEMP_RESOURCE_ROOT := "res://tests/.content_applier_tmp"
const MANIFEST_PATH := "res://content/manifest.json"

var failures: Array[String] = []
var _temp_files: Array[String] = []

var town: LevelSimulation
var player: PlayerCharacter
var hud: Hud
var applier: RuntimeContentApplier

var candidate_one_path := ""
var candidate_two_path := ""
var candidate_one_weapon_path := ""
var candidate_two_weapon_path := ""


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_cleanup_temp_files()
	await _run()
	_cleanup_temp_files()

	print("")
	if failures.is_empty():
		print("CONTENT APPLIER SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("CONTENT APPLIER SMOKE FAIL: ", failure)
		print("CONTENT APPLIER SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_PACK_ROOT))
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TEMP_RESOURCE_ROOT))

	await _spawn_town()
	if town == null or player == null or hud == null:
		return
	applier = town.content_applier
	_check(applier != null, "the town exposes the runtime content applier")
	if applier == null:
		return
	town.auto_apply_content_updates = false

	_park_world()
	_prepare_candidates()
	if candidate_one_path.is_empty() or candidate_two_path.is_empty():
		return

	_test_staging_does_not_leak()
	await _test_attack_defers_update()
	_test_scalar_update_preserves_state()
	_test_structural_addition_new_spawns()
	await _test_effect_finishes_old_values()
	await _test_removal_is_quarantined()


func _spawn_town() -> void:
	town = load("res://scenes/town.tscn").instantiate()
	add_child(town)
	await _wait(0.8)
	player = town.get_node_or_null("Player")
	hud = town.get_node_or_null("HUD")


func _park_world() -> void:
	player.set_physics_process(true)
	for enemy in town.enemies:
		enemy.set_physics_process(false)
		enemy.stage_at_post(
			enemy.global_position,
			CombatEnums.EnemyState.IDLE,
			enemy.health,
			999.0
		)


func _prepare_candidates() -> void:
	# Candidate one: scalar updates plus a new enemy archetype.
	var skill_one := _clone_skill(
		"res://resources/skills/repulse.tres",
		TEMP_RESOURCE_ROOT.path_join("one/repulse.tres"),
		"Repulse Mk II",
		10.0,
		24.0
	)
	var set_one := _clone_skill_set(
		"res://resources/skills/greatsword.tres",
		TEMP_RESOURCE_ROOT.path_join("one/greatsword_skills.tres"),
		"greatsword_skills",
		1,
		skill_one
	)
	var weapon_one := _clone_weapon(
		"res://resources/weapons/greatsword.tres",
		TEMP_RESOURCE_ROOT.path_join("one/greatsword_weapon.tres"),
		"greatsword",
		set_one
	)
	var player_one := _clone_player_tunables(
		"res://resources/tunables/player_default.tres",
		TEMP_RESOURCE_ROOT.path_join("one/player_default.tres"),
		200.0,
		8.0
	)
	var grunt_one := _clone_enemy_tunables(
		"res://resources/tunables/grunt.tres",
		TEMP_RESOURCE_ROOT.path_join("one/grunt.tres"),
		"grunt",
		160.0,
		""
	)
	var sentinel := _clone_enemy_tunables(
		"res://resources/tunables/grunt.tres",
		TEMP_RESOURCE_ROOT.path_join("one/sentinel.tres"),
		"sentinel",
		150.0,
		""
	)
	if skill_one == null or set_one == null or weapon_one == null \
			or player_one == null or grunt_one == null or sentinel == null:
		return
	candidate_one_weapon_path = weapon_one.resource_path

	var data := _base_manifest()
	data["content_version"] = "1.9.0-applier"
	_replace_path(data, "greatsword", weapon_one.resource_path)
	_replace_path(data, "greatsword_skills", set_one.resource_path)
	_replace_path(data, "repulse", skill_one.resource_path)
	_replace_path(data, "player_default", player_one.resource_path)
	_replace_path(data, "grunt", grunt_one.resource_path)
	data["resources"].append({
		"id": "sentinel",
		"type": "enemy_tunables",
		"path": sentinel.resource_path,
		"references": [],
	})
	candidate_one_path = _write_pack("one", data)

	# Candidate two: another scalar update plus a structural removal of dagger.
	var skill_two := _clone_skill(
		skill_one.resource_path,
		TEMP_RESOURCE_ROOT.path_join("two/repulse.tres"),
		"Repulse Mk III",
		12.0,
		99.0
	)
	var set_two := _clone_skill_set(
		set_one.resource_path,
		TEMP_RESOURCE_ROOT.path_join("two/greatsword_skills.tres"),
		"greatsword_skills",
		1,
		skill_two
	)
	var weapon_two := _clone_weapon(
		weapon_one.resource_path,
		TEMP_RESOURCE_ROOT.path_join("two/greatsword_weapon.tres"),
		"greatsword",
		set_two
	)
	var grunt_two := _clone_enemy_tunables(
		grunt_one.resource_path,
		TEMP_RESOURCE_ROOT.path_join("two/grunt.tres"),
		"grunt",
		170.0,
		""
	)
	var summoner_two := _clone_enemy_tunables(
		"res://resources/tunables/summoner.tres",
		TEMP_RESOURCE_ROOT.path_join("two/summoner.tres"),
		"summoner",
		150.0,
		"grunt"
	)
	var layout_two := _clone_town_layout_without(
		"res://resources/town/coastal_town_spawns.tres",
		TEMP_RESOURCE_ROOT.path_join("two/coastal_town_spawns.tres"),
		"dagger",
		"grunt"
	)
	if skill_two == null or set_two == null or weapon_two == null \
			or grunt_two == null or summoner_two == null or layout_two == null:
		return
	candidate_two_weapon_path = weapon_two.resource_path

	var data_two := _read_json(candidate_one_path)
	if data_two.is_empty():
		return
	data_two["content_version"] = "1.10.0-applier-removal"
	_replace_path(data_two, "greatsword", weapon_two.resource_path)
	_replace_path(data_two, "greatsword_skills", set_two.resource_path)
	_replace_path(data_two, "repulse", skill_two.resource_path)
	_replace_path(data_two, "grunt", grunt_two.resource_path)
	_replace_path(data_two, "summoner", summoner_two.resource_path)
	_replace_path(data_two, "coastal_town_spawns", layout_two.resource_path)
	_remove_entry(data_two, "dagger")
	candidate_two_path = _write_pack("two", data_two)


func _test_staging_does_not_leak() -> void:
	var original_version := town.content.content_version
	var original_health := player.max_health
	var original_hud_name: String = hud.skill_slots[1].skill.display_name

	var staged := town.stage_content_update(candidate_one_path)
	_check(staged != null and staged.outcome == "staged", "a compatible candidate stages")
	if staged == null:
		return
	_check(staged.added.has("sentinel"), "the plan reports the new sentinel addition")
	_check(staged.changed.has("player_default"), "the plan reports changed player tunables")
	_check(staged.changed.has("repulse"), "the plan reports the changed skill")
	_check(applier.has_pending_update(), "the staged pack is pending")
	_check(
		town.content.content_version == original_version,
		"staging leaves the live content version unchanged"
	)
	_check(player.max_health == original_health, "staging does not change a live body")
	_check(
		hud.skill_slots[1].skill.display_name == original_hud_name,
		"staging does not rebind the live HUD"
	)


func _test_attack_defers_update() -> void:
	player.reset_scenario(60.0)
	player.set_skill_cooldown(1, 2.0)
	player._moveset.restore_dodge_state(1, 2.0, 0.25)
	hud.set_health(player.health, player.max_health)
	hud.set_skill_state(player.get_skill_ratios(), player.get_skill_remaining())
	hud.set_dodge_state(
		player.get_dodge_charges(),
		player.dodge_max_charges,
		player.get_dodge_recharge_ratio()
	)

	player.begin_attack(0)
	_check(player.is_attacking(), "the player starts an in-flight attack")
	var deferred := town.apply_content_update()
	_check(deferred != null and deferred.is_deferred(), "an in-flight attack defers the update")
	_check(
		player.max_health == 100.0,
		"the in-flight attack keeps the old content while deferred"
	)
	_check(applier.has_pending_update(), "the candidate stays pending while deferred")

	var deadline := Time.get_ticks_msec() + 4000
	while player.is_attacking() and Time.get_ticks_msec() < deadline:
		await get_tree().physics_frame
	_check(not player.is_attacking(), "the in-flight attack finishes before the update")


func _test_scalar_update_preserves_state() -> void:
	# Capture progress immediately before the synchronous tick-boundary apply so
	# no physics step can move the timers between the two observations.
	var old_health_ratio := player.health / player.max_health
	var old_skill_ratio := 1.0 - player.get_skill_remaining()[1] / 5.0
	var old_dodge_charge_ratio := player.get_dodge_recharge_ratio()
	var old_dodge_gate_ratio := player._moveset.dodge_cooldown / player.dodge_cooldown_time

	var grunt: EnemyCharacter = _first_enemy("grunt")
	_check(grunt != null, "the town has a live grunt")
	if grunt != null:
		grunt.stage_at_post(grunt.global_position, CombatEnums.EnemyState.IDLE, 40.0, 999.0)
	var old_grunt_ratio := grunt.health / grunt.max_health if grunt != null else 0.0

	var applied := town.apply_content_update()
	_check(applied != null and applied.is_applied(), "the candidate applies at a tick boundary")
	if applied == null or not applied.is_applied():
		return
	_check(applied.changed.has("player_default"), "the applied plan reports player tunables")
	_check(town.content.content_version == "1.9.0-applier", "the live pack version updates")
	_check(player.max_health == 200.0, "existing player tunables rebind by stable ID")
	_check(
		is_equal_approx(old_health_ratio, player.health / player.max_health),
		"the player health ratio is preserved across the update"
	)
	_check(
		absf(player.health - 120.0) < 0.01,
		"60%% of the new 200 max health is 120 (got %.1f)" % player.health
	)
	_check(
		is_equal_approx(old_skill_ratio, 1.0 - player.get_skill_remaining()[1] / 10.0),
		"skill cooldown progress is preserved when the cooldown changes"
	)
	_check(
		is_equal_approx(
			old_dodge_charge_ratio, player.get_dodge_recharge_ratio()
		),
		"dodge recharge progress is preserved when charge time changes"
	)
	_check(
		absf(
			player._moveset.dodge_cooldown / player.dodge_cooldown_time
			- old_dodge_gate_ratio
		) < 0.001,
		"the dodge gate keeps its progress fraction"
	)
	_check(
		player.weapons[0].resource_path == candidate_one_weapon_path,
		"the live player resolves the candidate weapon resource"
	)
	_check(
		player.skill_set.skills[1].display_name == "Repulse Mk II",
		"the live skill set resolves the candidate skill by stable ID"
	)

	if grunt != null:
		_check(grunt.max_health == 160.0, "existing enemies rebind to the new tunables")
		_check(
			is_equal_approx(old_grunt_ratio, grunt.health / grunt.max_health),
			"the enemy health ratio is preserved across the update"
		)
		_check(absf(grunt.health - 80.0) < 0.01, "half of the new grunt health is 80")

	# HUD binding follows the same stable IDs and keeps its progress.
	_check(hud.skill_slots.size() == 5, "the HUD still builds five slots")
	_check(
		String(hud.skill_slots[1].skill.id) == "repulse",
		"the HUD slot stays bound to the stable skill ID"
	)
	_check(
		hud.skill_slots[1].skill.display_name == "Repulse Mk II"
			and hud.skill_slots[1].skill.cooldown == 10.0,
		"the HUD slot renders the candidate skill resource"
	)
	_check(
		is_equal_approx(hud.skill_slots[1].ratio, old_skill_ratio),
		"the HUD cooldown ratio is preserved by stable ID"
	)


func _test_structural_addition_new_spawns() -> void:
	var existing_count := town.enemies.size()
	_check(town.content.get_enemy_tunables("sentinel") != null, "the new ID is live")
	_check(existing_count == 15, "no existing entity was added by the structural update")

	var probe := town.spawn_enemy(
		"SentinelProbe", Vector3(-20.0, 0.1, 20.0), "sentinel"
	)
	_check(probe != null, "a new spawn resolves the added archetype")
	if probe != null:
		probe.set_physics_process(false)
		_check(probe.tunables_id == &"sentinel", "the new spawn records the new stable ID")
		_check(probe.max_health == 150.0, "the new spawn uses the added tunables")

	var grunt_probe := town.spawn_enemy(
		"UpdatedGruntProbe", Vector3(-18.0, 0.1, 20.0), "grunt"
	)
	_check(
		grunt_probe != null and grunt_probe.max_health == 160.0,
		"a new spawn uses the updated content values"
	)
	if grunt_probe != null:
		grunt_probe.set_physics_process(false)
	_check(town.enemies.size() == existing_count + 2, "remote spawns stay new entities")
	_check(applier.effect_count() == 0, "no effect binding exists before a shot")


func _test_effect_finishes_old_values() -> void:
	var arrow = player.spawn_arrow({
		"content_id": &"repulse",
		"direction": Vector3.ZERO,
		"speed": 0.0,
		"lifetime": 100.0,
		"damage": 24.0,
		"hit_kind": "spin",
	})
	_check(arrow != null, "an effect spawns with the live content")
	if arrow == null:
		return
	arrow.set_physics_process(false)
	arrow.global_position = Vector3(-10.0, 30.0, 20.0)
	_check(applier.effect_count() == 1, "the effect is bound by stable content ID")

	var staged := town.stage_content_update(candidate_two_path)
	_check(staged != null and staged.outcome == "staged", "the removal candidate stages")
	var applied := town.apply_content_update()
	_check(applied != null and applied.is_applied(), "the second candidate applies")
	if applied == null or not applied.is_applied():
		return
	_check(is_instance_valid(arrow), "an in-flight effect survives the update")
	_check(arrow.damage == 24.0, "an in-flight effect finishes with its old damage")
	_check(
		town.content.get_skill("repulse").damage == 99.0,
		"the live skill resource changed for new effects"
	)
	_check(node_persists(arrow), "the bound effect is still tracked until it leaves")


func _test_removal_is_quarantined() -> void:
	_check(
		applier.is_quarantined("dagger"),
		"a removed ID referenced by a live enemy is quarantined"
	)
	_check(
		town.content.get_enemy_tunables("dagger") == null,
		"the removed ID is absent from the live registry"
	)
	var dagger: EnemyCharacter = _first_enemy("dagger")
	_check(dagger != null, "an existing dagger body survives the removal")
	if dagger != null:
		_check(dagger.tunables_id == &"dagger", "the existing body keeps its stable ID")
		_check(dagger.max_health == 40.0, "the existing body keeps its old validated stats")
		_check(dagger.is_alive(), "the existing body keeps valid state")
		var before := dagger.health
		dagger.apply_hit(5.0, 0.0, Vector3.ZERO, "light")
		_check(dagger.health == before - 5.0, "the retained old resource still works")
		var retained := applier.get_retained_resource("dagger")
		_check(
			retained is EnemyTunables and (retained as EnemyTunables).max_health == 40.0,
			"the quarantine retains the validated old resource"
		)
	_check(
		not applier.commit_quarantine(),
		"a live quarantined binding keeps the removal staged"
	)
	_check(applier.is_quarantined("dagger"), "the removal is still staged while in use")

	# The compatible part of the same candidate still applied atomically.
	var grunt: EnemyCharacter = _first_enemy("grunt")
	_check(grunt != null and grunt.max_health == 170.0, "compatible changes apply alongside the staged removal")
	_check(town.content.get_enemy_tunables("sentinel") != null, "additions survive the removal pack")

	var daggers: Array = []
	for enemy in town.enemies:
		if String(enemy.tunables_id) == "dagger":
			daggers.append(enemy)
	for enemy in daggers:
		town._remove_enemy_slot(String(enemy.name))
	_check(applier.commit_quarantine(), "the removal commits after every dagger body is gone")
	_check(not applier.is_quarantined("dagger"), "the committed removal leaves quarantine")
	_check(
		applier.get_retained_resource("dagger") == null,
		"the committed removal releases the retained resource"
	)
	_check(
		town.content.get_enemy_tunables("dagger") == null,
		"new spawns still cannot resolve the removed ID"
	)


func _first_enemy(tunables_id: String) -> EnemyCharacter:
	for enemy in town.enemies:
		if String(enemy.tunables_id) == tunables_id:
			return enemy
	return null


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds, true, false, true).timeout


# --- Candidate resource construction ---------------------------------------


func _clone_skill(
	source_path: String,
	destination: String,
	display_name: String,
	cooldown: float,
	damage: float
) -> SkillDef:
	var source: SkillDef = load(source_path)
	if source == null:
		_check(false, "could not load source skill %s" % source_path)
		return null
	var clone: SkillDef = source.duplicate(true)
	clone.display_name = display_name
	clone.cooldown = cooldown
	clone.damage = damage
	_save_resource(clone, destination)
	return clone


func _clone_skill_set(
	source_path: String,
	destination: String,
	id: String,
	slot: int,
	replacement: SkillDef
) -> WeaponSkillSet:
	var source: WeaponSkillSet = load(source_path)
	if source == null:
		_check(false, "could not load source skill set %s" % source_path)
		return null
	var clone: WeaponSkillSet = source.duplicate(true)
	clone.id = StringName(id)
	clone.skills[slot] = replacement
	_save_resource(clone, destination)
	return clone


func _clone_weapon(
	source_path: String,
	destination: String,
	id: String,
	skill_set: WeaponSkillSet
) -> WeaponDef:
	var source: WeaponDef = load(source_path)
	if source == null:
		_check(false, "could not load source weapon %s" % source_path)
		return null
	var clone: WeaponDef = source.duplicate(true)
	clone.id = StringName(id)
	clone.skills = skill_set
	_save_resource(clone, destination)
	return clone


func _clone_player_tunables(
	source_path: String,
	destination: String,
	max_health: float,
	dodge_charge_time: float
) -> PlayerTunables:
	var source: PlayerTunables = load(source_path)
	if source == null:
		_check(false, "could not load source player tunables %s" % source_path)
		return null
	var clone: PlayerTunables = source.duplicate(true)
	clone.max_health = max_health
	clone.dodge_charge_time = dodge_charge_time
	_save_resource(clone, destination)
	return clone


func _clone_enemy_tunables(
	source_path: String,
	destination: String,
	id: String,
	max_health: float,
	summon_enemy_id: String
) -> EnemyTunables:
	var source: EnemyTunables = load(source_path)
	if source == null:
		_check(false, "could not load source enemy tunables %s" % source_path)
		return null
	var clone: EnemyTunables = source.duplicate(true)
	clone.id = StringName(id)
	clone.max_health = max_health
	if not summon_enemy_id.is_empty():
		clone.summon_enemy_id = StringName(summon_enemy_id)
	_save_resource(clone, destination)
	return clone


func _clone_town_layout_without(
	source_path: String,
	destination: String,
	removed_enemy_id: String,
	replacement_enemy_id: String
) -> TownSpawnLayout:
	var source: TownSpawnLayout = load(source_path)
	if source == null:
		_check(false, "could not load source town layout %s" % source_path)
		return null
	var clone: TownSpawnLayout = source.duplicate(true)
	for slot in clone.slots:
		if slot != null and String(slot.enemy_id) == removed_enemy_id:
			slot.enemy_id = StringName(replacement_enemy_id)
	_save_resource(clone, destination)
	return clone


func _save_resource(resource: Resource, destination: String) -> void:
	DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path(destination.get_base_dir())
	)
	var error := ResourceSaver.save(resource, destination)
	if error != OK:
		_check(false, "could not save %s: %s" % [destination, error_string(error)])
		return
	resource.take_over_path(destination)
	if not _temp_files.has(destination):
		_temp_files.append(destination)


# --- Manifest helpers ------------------------------------------------------


func _base_manifest() -> Dictionary:
	return _read_json(MANIFEST_PATH)


func _read_json(path: String) -> Dictionary:
	var text := FileAccess.get_file_as_string(path)
	var parsed: Variant = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		_check(false, "could not parse JSON at %s" % path)
		return {}
	return (parsed as Dictionary).duplicate(true)


func _replace_path(data: Dictionary, id: String, path: String) -> void:
	for entry in data.get("resources", []):
		if String(entry.get("id", "")) == id:
			entry["path"] = path
			return
	_check(false, "candidate manifest has no entry '%s'" % id)


func _remove_entry(data: Dictionary, id: String) -> void:
	var resources: Array = data.get("resources", [])
	for index in range(resources.size() - 1, -1, -1):
		if String(resources[index].get("id", "")) == id:
			resources.remove_at(index)
			return
	_check(false, "candidate manifest has no removable entry '%s'" % id)


func _write_pack(name: String, data: Dictionary) -> String:
	var directory := TEMP_PACK_ROOT.path_join(name)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(directory))
	var path := directory.path_join("manifest.json")
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		_check(false, "could not write candidate pack %s" % path)
		return ""
	file.store_string(JSON.stringify(data, "\t", false) + "\n")
	file.close()
	return path


# --- Assertions and cleanup ------------------------------------------------


func node_persists(node: Node) -> bool:
	return is_instance_valid(node) and node.is_inside_tree()


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)


func _cleanup_temp_files() -> void:
	_temp_files.clear()
	_remove_dir_recursive(TEMP_RESOURCE_ROOT)
	_remove_dir_recursive(TEMP_PACK_ROOT)


func _remove_dir_recursive(path: String) -> void:
	var directory := DirAccess.open(path)
	if directory != null:
		for file_name in directory.get_files():
			directory.remove(file_name)
		for subdir in directory.get_directories():
			_remove_dir_recursive(path.path_join(subdir))
	var absolute := ProjectSettings.globalize_path(path)
	if DirAccess.dir_exists_absolute(absolute):
		DirAccess.remove_absolute(absolute)
