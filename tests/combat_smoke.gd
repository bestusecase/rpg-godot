extends Node

## Headless smoke test for the combat prototype.
## Run: godot --headless --path . res://tests/combat_smoke.tscn

const EnemyScript = preload("res://scripts/enemy.gd")
const PlayerScript = preload("res://scripts/player.gd")

var arena: Node
var player: Node
var hud: Node
var failures: Array[String] = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("SMOKE FAIL: ", failure)
		print("SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	await _spawn_flat_arena()
	await _test_hit_zone_nodes()
	await _test_skill_resources()
	await _test_combo()
	await _test_basic_attack_movement()
	await _test_light_hit_zones()
	await _test_camera_framing()
	await _test_camera_zoom()
	await _test_reticle_targeting()
	await _test_brute_stun_rules()
	await _test_dash_carry()
	await _test_dash_forward_only()
	await _test_dash_down_aim()
	await _test_dash_brute_exclusion()
	await _test_repulse()
	await _test_overhead_weakness()
	await _test_jump_slam()
	await _test_charged_sweep()
	await _test_skill_hit_zones()
	await _test_priority_rules()
	await _test_hit_zone_cancels()
	await _test_hotbar()
	await _test_dodge_iframes()
	await _test_dodge_charges()
	await _test_air_dodge_charge_and_vertical()
	await _test_air_dodge_directions()
	await _test_air_dodge_air_slash_frames()
	await _test_air_dodge_touchdown()
	await _test_air_dodge_exit()
	await _test_air_dodge_gate_and_charges()
	await _test_air_dodge_jump_interaction()
	await _test_air_dodge_skill_rules()
	await _test_dodge_into_sprint()
	await _test_health_regen()
	await _test_enemy_attack()
	await _test_enemy_friendly_fire()
	await _test_enemy_hit_zones()
	await _test_jump()
	await _test_double_jump_reset()
	await _test_wall_jump()
	await _test_jump_cancels_attacks()
	await _test_jump_cancels_cancelable_skill()
	await _test_coyote_and_buffer()
	await _test_sprint_jump()
	await _test_dash_directions()
	await _test_dash_slide()
	await _test_dash_carry_slight_up()
	await _test_dash_carry_dive()
	await _test_vertical_hit_bands()
	await _test_aim_below_from_ledge()
	await _test_air_slash()
	await _test_air_slash_hit_zone()
	await _test_overlapping_hit_zone_owner()
	await _test_enemy_jump_over_swing()
	await _test_weapon_data_and_swap()
	await _test_player_appearance()
	await _test_arrow_projectile()
	await _test_bow_combo()
	await _test_evasive_shot()
	await _test_triple_volley()
	await _test_arrow_storm()
	await _test_concussive_shot()
	await _test_charged_shot()
	await _test_bow_feedback()

	await _spawn_vertical_arena()
	await _test_vertical_arena_spawns()
	await _test_arrow_storm_vertical()
	await _test_camera_tiers()
	await _test_navmesh()
	await _test_stairs()
	await _test_double_jump_tier_climb()
	await _test_enemy_chase_across_tiers()
	await _test_awareness_aggro()
	await _test_damage_provokes()
	await _test_awareness_los_give_up()
	await _test_awareness_no_leash()
	await _test_vertical_return_to_post()
	await _test_attack_cover()
	await _test_enemy_attack_cover()
	await _test_dash_carry_wall_block()
	await _test_dash_carry_tier_edge()
	await _test_enemy_vertical_band()
	await _test_storm_persists_through_death()
	await _test_vertical_death_flow()
	await _test_vertical_clear_flow()


func _spawn_flat_arena() -> void:
	arena = load("res://tests/flat_arena.tscn").instantiate()
	add_child(arena)
	await _wait(0.2)
	player = arena.get_node("Player")
	hud = arena.get_node("HUD")
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)
	_check(InputMap.has_action("attack"), "attack action registered")
	_check(InputMap.has_action("jump"), "jump action registered")
	_check(InputMap.has_action("skill_1"), "skill 1 action registered")
	_check(InputMap.has_action("dodge"), "dodge action registered")
	_check(player.health == 100.0, "player starts at 100 HP")
	_check(get_tree().get_nodes_in_group("enemies").size() == 7, "seven enemies spawned")


func _spawn_vertical_arena() -> void:
	arena.queue_free()
	await _wait(0.1)
	arena = load("res://scenes/arena.tscn").instantiate()
	add_child(arena)
	await _wait(0.3)
	player = arena.get_node("Player")
	hud = arena.get_node("HUD")
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)


func _test_skill_resources() -> void:
	_check(player.skill_set != null, "player exports a weapon skill set")
	if player.skill_set == null:
		return
	_check(player.skill_set.skills.size() == 5, "skill set has five ordered definitions")
	var expected_cooldowns := [3.0, 5.0, 5.0, 5.0, 5.0]
	for i in range(player.skill_set.skills.size()):
		var skill = player.skill_set.skills[i]
		_check(skill != null, "slot %d has a definition" % (i + 1))
		if skill != null:
			_check(
				is_equal_approx(skill.cooldown, expected_cooldowns[i]),
				"slot %d has its expected cooldown" % (i + 1)
			)
	for i in range(1, 6):
		_check(InputMap.has_action("skill_%d" % i), "skill_%d action registered" % i)
	_check(not InputMap.has_action("dash_attack"), "old dash_attack action removed")
	_check(hud.skill_slots.size() == 5, "hotbar builds five slots")
	for i in range(hud.skill_slots.size()):
		_check(hud.skill_slots[i].key_label.text == str(i + 1), "hotbar slot %d shows its key" % (i + 1))


func _test_hit_zone_nodes() -> void:
	await _reset_all()
	_check_hit_zone_nodes()


func _check_hit_zone_nodes() -> void:
	var player_zone: Node = player.get_node_or_null("HitZone")
	_check(player_zone != null, "player owns a HitZone child")
	if player_zone != null:
		_check(not player_zone.visible, "player hit zone starts hidden")
		_check(not _node_has_collision(player_zone), "player hit zone has no collision")

	for enemy in get_tree().get_nodes_in_group("enemies"):
		var zone: Node = enemy.get_node_or_null("HitZone")
		_check(zone != null, "%s owns a HitZone child" % enemy.name)
		if zone != null:
			_check(not zone.visible, "%s hit zone starts hidden" % enemy.name)
			_check(not _node_has_collision(zone), "%s hit zone has no collision" % enemy.name)


func _test_combo() -> void:
	var grunt1: Node = _enemy("Grunt1")
	var grunt2: Node = _enemy("Grunt2")
	var grunt3: Node = _enemy("Grunt3")
	var brute: Node = _enemy("Brute")

	_park_all_except([])
	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.camera_yaw.rotation.y = 0.0
	player.visual.rotation.y = 0.0
	await _wait(0.1)
	_check(player.light_stun == 0.0 and player.finisher_stun == 0.0, "basic attacks are configured without stun")

	grunt1.global_position = Vector3(0.0, 0.05, -1.1)
	await _press("attack")
	await _wait(0.2)
	_check(grunt1.health == 68.0, "first light deals 12 (got %.1f)" % grunt1.health)
	_check(not grunt1.is_stunned(), "first light does not stun the grunt")
	_check(grunt2.health == 80.0, "first light is single-target")

	await _wait_until_attack_idle()
	await _press("attack")
	await _wait(0.2)
	_check(grunt1.health == 54.0, "second light deals 14 (got %.1f)" % grunt1.health)

	await _wait_until_attack_idle()
	_park_all_except([grunt1, grunt2, grunt3])
	grunt1.global_position = Vector3(0.0, 0.05, -1.1)
	grunt2.global_position = Vector3(1.2, 0.05, -1.8)
	grunt3.global_position = Vector3(-1.2, 0.05, -1.8)
	await _press("attack")
	await _wait(0.3)
	_check(grunt1.health == 19.0, "finisher leaves the damaged grunt at 19 (got %.1f)" % grunt1.health)
	_check(grunt2.health == 45.0, "finisher hits grunt 2 in the arc (got %.1f)" % grunt2.health)
	_check(grunt3.health == 45.0, "finisher hits grunt 3 in the arc (got %.1f)" % grunt3.health)
	_check(not grunt2.is_stunned(), "finisher does not stun the grunts")
	_check(brute.health == 320.0, "parked brute was not hit")


func _test_basic_attack_movement() -> void:
	await _reset_all()
	_park_all_except([])
	var start_pos: Vector3 = player.global_position
	Input.action_press("move_forward")
	player._start_attack(2)
	await _wait(0.25)
	var horizontal := Vector2(player.velocity.x, player.velocity.z).length()
	_check(
		horizontal >= 2.8 and horizontal <= 3.6,
		"greatsword finisher moves near 60%% walk speed (got %.2f m/s)" % horizontal
	)
	var moved := Vector2(
		player.global_position.x - start_pos.x,
		player.global_position.z - start_pos.z
	).length()
	_check(moved > 0.1, "greatsword finisher keeps the player moving (moved %.2f m)" % moved)
	_check(player.is_attacking(), "greatsword finisher is still active while strafing")
	Input.action_release("move_forward")

	await _reset_all()
	await _select_bow()
	start_pos = player.global_position
	Input.action_press("move_forward")
	player._start_attack(2)
	await _wait(0.2)
	horizontal = Vector2(player.velocity.x, player.velocity.z).length()
	_check(
		horizontal >= 2.8 and horizontal <= 3.6,
		"bow heavy moves near 60%% walk speed (got %.2f m/s)" % horizontal
	)
	moved = Vector2(
		player.global_position.x - start_pos.x,
		player.global_position.z - start_pos.z
	).length()
	_check(moved > 0.1, "bow heavy keeps the player moving (moved %.2f m)" % moved)
	_check(player.is_attacking(), "bow heavy is still active while strafing")
	Input.action_release("move_forward")
	await _reset_all()


func _test_light_hit_zones() -> void:
	await _reset_all()
	_park_all_except([])
	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.camera_yaw.rotation.y = 0.0
	player.visual.rotation.y = 0.0
	await _wait(0.1)
	var zone: Node = player.get_node("HitZone")
	_check(not zone.visible, "hit zone stays hidden while idle")

	Input.action_press("attack")
	await get_tree().physics_frame
	Input.action_release("attack")
	_check(not zone.visible, "light 1 hides the zone during windup")
	var seen := await _await_hit_zone(player, true, 0.4)
	_check(seen, "light 1 shows the zone during active frames")
	if seen:
		var weapon: WeaponDef = player.get_active_weapon()
		var shape: Dictionary = zone.get_shape_description()
		_check(
			int(shape.get("kind", -1)) == HitZone.ShapeKind.SPHERE_SECTOR,
			"light zone reports its sphere sector"
		)
		_check(
			is_equal_approx(float(shape.get("radius", 0.0)), weapon.light_range),
			"light zone reaches 2.4 m forward"
		)
		_check(
			absf(float(shape.get("arc_degrees", 0.0)) - 168.5) < 0.05,
			"light zone uses the written sector angle"
		)
		_check(
			is_equal_approx(float(shape.get("band", 0.0)), player.vertical_hit_band),
			"light zone reports its vertical band"
		)
	var hidden := await _await_hit_zone(player, false, 0.4)
	_check(hidden, "light 1 hides the zone after active frames")
	await _wait_until_attack_idle()

	Input.action_press("attack")
	await get_tree().physics_frame
	Input.action_release("attack")
	_check(not zone.visible, "light 2 hides the zone during windup")
	seen = await _await_hit_zone(player, true, 0.4)
	_check(seen, "light 2 shows the zone during active frames")
	hidden = await _await_hit_zone(player, false, 0.4)
	_check(hidden, "light 2 hides the zone after active frames")
	await _wait_until_attack_idle()

	Input.action_press("attack")
	await get_tree().physics_frame
	Input.action_release("attack")
	_check(not zone.visible, "finisher hides the zone during windup")
	seen = await _await_hit_zone(player, true, 0.7)
	_check(seen, "finisher shows the zone during active frames")
	if seen:
		var weapon: WeaponDef = player.get_active_weapon()
		var shape: Dictionary = zone.get_shape_description()
		_check(
			is_equal_approx(float(shape.get("radius", 0.0)), weapon.finisher_range),
			"finisher zone reaches 3.2 m forward"
		)
		_check(
			absf(float(shape.get("arc_degrees", 0.0)) - 191.5) < 0.05,
			"finisher zone uses the written sector angle"
		)
	hidden = await _await_hit_zone(player, false, 0.4)
	_check(hidden, "finisher hides the zone after active frames")
	await _wait_until_attack_idle()
	await _wait(0.1)
	_check(not zone.visible, "hit zone returns to hidden after the combo")


func _test_camera_framing() -> void:
	_park_all_except([])
	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.camera_pitch.rotation.x = 0.0
	player._pitch = 0.0
	player._cancel_attack()
	await _wait(0.1)

	var center: Vector2 = get_viewport().get_visible_rect().size * 0.5
	var reference := Vector2.ZERO
	for yaw in [0.0, 1.2, 2.4, -1.7]:
		player.camera_yaw.rotation.y = yaw
		await _wait(0.05)
		var screen: Vector2 = player.camera.unproject_position(player.global_position + Vector3.UP * 1.0)
		_check(screen.x < center.x - 60.0, "character stays left of the reticle at yaw %.1f (x=%.0f)" % [yaw, screen.x])
		_check(screen.y > center.y + 40.0, "character stays below the reticle at yaw %.1f (y=%.0f)" % [yaw, screen.y])
		if yaw == 0.0:
			reference = screen
		else:
			_check(screen.distance_to(reference) < 2.0, "character screen anchor is stable at yaw %.1f" % yaw)
	player.camera_yaw.rotation.y = 0.0
	await _wait(0.05)

	# Strafing must not turn the body away from the aim.
	player.camera_yaw.rotation.y = 1.0
	Input.action_press("move_right")
	await _wait(0.3)
	Input.action_release("move_right")
	await _wait(0.05)
	var yaw_error := absf(angle_difference(player.visual.rotation.y, player.camera_yaw.rotation.y))
	_check(yaw_error < 0.05, "character faces the camera aim while strafing (error %.3f rad)" % yaw_error)
	player.camera_yaw.rotation.y = 0.0
	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.velocity = Vector3.ZERO
	await _wait(0.05)


func _test_camera_zoom() -> void:
	await _reset_all()
	_check(InputMap.has_action("zoom"), "right-mouse zoom action is registered")
	player.camera.fov = player._base_fov
	Input.action_press("zoom")
	await _wait(0.45)
	_check(
		absf(player.camera.fov - player.zoom_fov) < 1.0,
		"holding right mouse zooms to the zoom FOV (%.1f)" % player.camera.fov
	)
	_check(
		player.camera.fov < player._base_fov - 10.0,
		"zoom visibly narrows the camera"
	)

	# The same zoom runs with the bow equipped: it never reads the weapon.
	await _select_bow()
	await _wait(0.1)
	_check(
		absf(player.camera.fov - player.zoom_fov) < 1.0,
		"zoom is weapon-agnostic with the bow equipped (%.1f)" % player.camera.fov
	)

	Input.action_release("zoom")
	await _wait(0.45)
	_check(
		absf(player.camera.fov - player._base_fov) < 1.0,
		"releasing zoom restores the base FOV (%.1f)" % player.camera.fov
	)
	await _select_weapon(&"greatsword")
	await _reset_all()


func _test_reticle_targeting() -> void:
	_park_all_except([])
	player._cancel_attack()
	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.camera_yaw.rotation.y = 0.0
	player.visual.rotation.y = 0.0
	player._pitch = 0.0
	player.camera_pitch.rotation.x = 0.0
	await _wait(0.1)

	var far: Node = _enemy("Grunt2")
	var near: Node = _enemy("Grunt3")
	far.global_position = Vector3(0.75, 0.05, -2.2)
	near.global_position = Vector3(0.0, 0.05, -1.2)
	far.health = 80.0
	near.health = 80.0
	far.state = 0
	near.state = 0

	# Aim at the far grunt's chest, as a player would.
	var chest: Vector3 = far.global_position + Vector3.UP * 0.75
	var to_chest: Vector3 = chest - player.camera.global_position
	var pitch := atan2(to_chest.y, Vector2(to_chest.x, to_chest.z).length())
	player._pitch = pitch
	player.camera_pitch.rotation.x = pitch
	await _wait(0.05)

	var screen: Vector2 = player.camera.unproject_position(chest)
	var center: Vector2 = get_viewport().get_visible_rect().size * 0.5
	_check(screen.distance_to(center) < 80.0, "aimed grunt sits under the reticle")
	_check(player.global_position.distance_to(far.global_position) > 2.0, "target is beyond the old 1.6 m light range")

	await _press("attack")
	await _wait(0.35)
	_check(far.health == 68.0, "light hits the reticle target at range (got %.1f)" % far.health)
	_check(near.health == 80.0, "light ignores the closer enemy that is off the reticle")

	player._cancel_attack()
	player._combo_grace = 0.0
	player._pitch = 0.0
	player.camera_pitch.rotation.x = 0.0
	await _wait(0.1)


func _test_brute_stun_rules() -> void:
	var brute: Node = _enemy("Brute")
	_park_all_except([brute])
	brute.global_position = Vector3(0.0, 0.05, -2.0)
	brute.health = 320.0

	brute.apply_hit(12.0, 0.5, Vector3.ZERO, "light")
	_check(brute.health == 308.0, "light damages the brute")
	_check(not brute.is_stunned(), "brute ignores light-hit stun")

	brute.apply_hit(35.0, 1.0, Vector3.ZERO, "charged")
	_check(brute.is_stunned(), "weapon skills stun the brute")
	_check(brute.knockback.length() < 0.01, "brute skills have no knockback")

	brute.apply_hit(25.0, 0.5, Vector3.RIGHT, "dash")
	_check(brute.is_stunned(), "dash briefly stuns the brute")


func _test_dash_carry() -> void:
	await _wait_until_attack_idle()
	var grunt: Node = _enemy("Grunt2")
	var brute: Node = _enemy("Brute")
	_park_all_except([grunt])
	grunt.health = 80.0
	grunt.global_position = Vector3(0.0, 0.05, -3.0)
	brute.global_position = Vector3(12.0, 0.05, 12.0)

	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.camera_yaw.rotation.y = 0.0
	player.camera_pitch.rotation.x = 0.0
	player._skill_cooldowns[0] = 0.0
	await _wait(0.1)
	await _press("skill_1")
	await _wait(0.7)

	_check(grunt.health == 55.0, "dash damages the carried grunt (got %.1f)" % grunt.health)
	_check(grunt.is_stunned(), "grunt is released stunned")
	_check(not player.is_carrying_enemies(), "carried list clears at the endpoint")
	_check(
		player.global_position.z < -7.0 and player.global_position.z > -9.0,
		"dash travels its normal 8 m toward the aim (z=%.2f)" % player.global_position.z
	)
	_check(grunt.global_position.distance_to(player.global_position) < 3.0, "grunt ended near the dash endpoint")
	_check(player._skill_cooldowns[0] > 1.0, "dash cooldown is running")

	var before: Vector3 = player.global_position
	await _press("skill_1")
	await _wait(0.15)
	_check(player.global_position.distance_to(before) < 0.5, "dash cannot fire during cooldown")


## The intentional behavior change: the dash telegraphs and damages only its
## forward half. An enemy inside the contact sphere but behind the player must
## survive.
func _test_dash_forward_only() -> void:
	await _reset_all()
	var front: Node = _enemy("Grunt2")
	var behind: Node = _enemy("Grunt3")
	_park_all_except([front, behind])
	_stage_enemy(front, Vector3(0.0, 0.05, -1.0))
	_stage_enemy(behind, Vector3(0.0, 0.05, 1.0))
	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.velocity = Vector3.ZERO
	player.camera_yaw.rotation.y = 0.0
	player.camera_pitch.rotation.x = 0.0
	player._skill_cooldowns[0] = 0.0
	await _wait(0.1)

	await _press("skill_1")
	await _wait(0.7)

	_check(front.health == 55.0, "dash hits the enemy in its forward half")
	_check(behind.health == 80.0, "dash no longer hits the enemy behind it")


func _test_dash_down_aim() -> void:
	await _wait_until_attack_idle()
	var grunt: Node = _enemy("Grunt3")
	_park_all_except([grunt])
	grunt.health = 80.0
	grunt.state = 0
	grunt.global_position = Vector3(0.0, 0.05, -3.0)

	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.velocity = Vector3.ZERO
	player.camera_yaw.rotation.y = 0.0
	player._pitch = deg_to_rad(-25.0)
	player.camera_pitch.rotation.x = player._pitch
	player._skill_cooldowns[0] = 0.0
	await _wait(0.1)

	await _press("skill_1")
	await _wait(0.7)

	_check(player.global_position.z < -5.0, "dash still travels while aiming down (z=%.2f)" % player.global_position.z)
	_check(grunt.health == 55.0, "downward-aimed dash damages the enemy in its path (got %.1f)" % grunt.health)
	_check(not player.is_carrying_enemies(), "downward-aimed dash releases its carry at the endpoint")

	player._pitch = 0.0
	player.camera_pitch.rotation.x = 0.0
	await _wait(0.1)


func _test_dash_brute_exclusion() -> void:
	var brute: Node = _enemy("Brute")
	var grunt: Node = _enemy("Grunt2")
	_park_all_except([brute])
	grunt.global_position = Vector3(12.0, 0.05, -12.0)
	brute.global_position = Vector3(0.0, 0.05, -3.0)
	brute.health = 320.0

	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.camera_yaw.rotation.y = 0.0
	player.camera_pitch.rotation.x = 0.0
	player._skill_cooldowns[0] = 0.0
	await _wait(0.1)
	await _press("skill_1")
	await _wait(0.7)

	_check(brute.health == 295.0, "dash damages the brute (got %.1f)" % brute.health)
	_check(brute.state != 5, "brute is never carried")


func _test_dodge_iframes() -> void:
	await _reset_all()
	player.global_position = Vector3(0.0, 0.05, 2.0)
	player.health = 100.0
	player._invuln_timer = 0.0
	player._dodge_cooldown = 0.0
	await _wait(0.1)

	await _press("dodge")
	await _wait(0.05)
	player.take_damage(10.0, Vector3.ZERO)
	_check(player.health == 100.0, "dodge i-frames block damage")

	await _wait(0.4)
	player.take_damage(10.0, Vector3.ZERO)
	_check(player.health == 90.0, "damage lands after i-frames expire")


func _test_dodge_charges() -> void:
	await _reset_all()
	_check(
		is_equal_approx(player.dodge_charge_time, 4.0),
		"dodge charge time defaults to 4 s"
	)
	_check(player.dodge_max_charges == 2, "dodge exports two maximum charges")
	_check(player.get_dodge_charges() == 2, "dodge starts with both charges")
	_check(hud.dodge_pips.charges == 2, "HUD shows two full dodge pips")

	var default_charge_time: float = player.dodge_charge_time
	player.dodge_charge_time = 2.0
	player._dodge_charges = player.dodge_max_charges
	player._dodge_recharge_timer = 0.0
	player._dodge_cooldown = 0.0
	await _wait(0.1)

	await _press("dodge")
	_check(player.get_dodge_charges() == 1, "first dodge spends one charge")
	_check(hud.dodge_pips.charges == 1, "HUD drops one dodge pip after the first dodge")

	# The next press lands well inside the 0.5 s gate.
	await _press("dodge")
	_check(player.get_dodge_charges() == 1, "immediate second dodge is blocked by the 0.5 s gate")
	_check(player._dodge_cooldown > 0.0, "the 0.5 s gate is still running after the blocked dodge")

	await _wait(0.35)
	await _press("dodge")
	_check(player.get_dodge_charges() == 0, "second dodge after the gate spends the last charge")
	_check(
		player._dodge_recharge_timer > 0.5,
		"spending the second charge keeps the shared recharge progress"
	)
	_check(hud.dodge_pips.charges == 0, "HUD shows both dodge pips spent")
	_check(
		hud.dodge_pips.recharge_ratio > 0.0 and hud.dodge_pips.recharge_ratio < 1.0,
		"the recharging dodge pip shows partial fill"
	)

	# Let the dodge and its gate end before testing the zero-charge block.
	await _wait(0.4)
	await _press("dodge")
	_check(player.get_dodge_charges() == 0, "third dodge is blocked at zero charges")
	_check(player._dodge_timer <= 0.0, "third dodge did not start while out of charges")

	var waited := 0.0
	while player.get_dodge_charges() < 1 and waited < 3.0:
		await _wait(0.05)
		waited += 0.05
	_check(player.get_dodge_charges() == 1, "first charge returns after one interval")
	_check(hud.dodge_pips.charges == 1, "HUD shows the first returned charge")
	_check(
		hud.dodge_pips.recharge_ratio < 0.35,
		"HUD starts a fresh fill for the second charge"
	)

	await _wait(0.8)
	_check(
		player.get_dodge_charges() == 1,
		"second charge waits for another full interval"
	)

	waited = 0.0
	while player.get_dodge_charges() < 2 and waited < 3.0:
		await _wait(0.05)
		waited += 0.05
	_check(player.get_dodge_charges() == 2, "second charge returns after the next interval")
	_check(hud.dodge_pips.charges == 2, "HUD shows both charges when full")

	player.dodge_charge_time = default_charge_time


func _test_air_dodge_charge_and_vertical() -> void:
	await _reset_all()
	await _place_airborne(Vector3(0.0, 4.0, 0.0))
	player.velocity = Vector3(0.0, 4.0, 0.0)
	await _press_action_frames("dodge")
	_check(player.state == PlayerScript.State.DODGE, "air dodge starts midair")
	_check(player.get_dodge_charges() == 1, "air dodge spends one shared charge")
	_check(hud.dodge_pips.charges == 1, "HUD pips drop after an air dodge")
	player.take_damage(10.0, Vector3.ZERO)
	_check(player.health == 100.0, "air dodge grants the same i-frames as the ground dodge")
	_check(
		player.velocity.y > 1.0 and player.velocity.y < 4.0,
		"air dodge keeps the launch's upward velocity (vy=%.2f)" % player.velocity.y
	)
	var before: float = player.velocity.y
	await _wait(0.1)
	_check(
		player.velocity.y < before - 1.0,
		"gravity keeps acting during the air dodge (vy=%.2f)" % player.velocity.y
	)
	_check(not player.is_on_floor(), "player is still airborne during the air dodge")
	_check(
		Vector2(player.velocity.x, player.velocity.z).length() > 10.0,
		"air dodge uses the shared dodge speed"
	)
	await _wait(0.4)


func _test_air_dodge_directions() -> void:
	await _reset_all()
	await _place_airborne(Vector3(0.0, 4.0, 0.0))
	Input.action_press("move_right")
	await _press_action_frames("dodge")
	Input.action_release("move_right")
	_check(player.state == PlayerScript.State.DODGE, "air dodge starts from stick input")
	_check(player.velocity.x > 10.0, "stick input sets the air-dodge direction (vx=%.1f)" % player.velocity.x)
	_check(
		absf(player.velocity.z) < 4.0,
		"stick input keeps the air dodge horizontal (vz=%.1f)" % player.velocity.z
	)
	await _wait(0.4)

	await _reset_all()
	await _place_airborne(Vector3(0.0, 5.0, 0.0))
	player.velocity = Vector3(-6.0, 0.0, 0.0)
	await _press_action_frames("dodge")
	_check(player.state == PlayerScript.State.DODGE, "no-input air dodge starts")
	_check(player.velocity.x < -10.0, "no-input air dodge follows horizontal momentum (vx=%.1f)" % player.velocity.x)
	_check(
		absf(player.velocity.z) < 4.0,
		"momentum air dodge stays on its horizontal heading (vz=%.1f)" % player.velocity.z
	)
	await _wait(0.4)

	await _reset_all()
	await _place_airborne(Vector3(0.0, 5.0, 0.0))
	await _press_action_frames("dodge")
	_check(player.state == PlayerScript.State.DODGE, "no-input backstep air dodge starts")
	_check(
		player.velocity.z > 10.0,
		"no-input, no-momentum air dodge backsteps from the camera (vz=%.1f)" % player.velocity.z
	)
	_check(
		absf(player.velocity.x) < 4.0,
		"backstep air dodge stays flat (vx=%.1f)" % player.velocity.x
	)
	await _wait(0.4)

	# The ground dodge keeps its original input-then-backstep rule; momentum
	# only steers an airborne dodge.
	await _reset_all()
	player.velocity = Vector3(6.0, 0.0, 0.0)
	await _press_action_frames("dodge")
	_check(player.state == PlayerScript.State.DODGE, "ground dodge starts with no stick input")
	_check(
		player.velocity.z > 10.0 and absf(player.velocity.x) < 4.0,
		"ground dodge backsteps instead of following momentum"
	)
	await _wait(0.4)


func _test_air_dodge_air_slash_frames() -> void:
	await _reset_all()
	await _place_airborne(Vector3(0.0, 4.0, 0.0))
	await _tap("attack")
	await _wait(0.08)
	_check(
		player._air_slash_active and player._air_slash_phase == PlayerScript.AttackPhase.ACTIVE,
		"air slash reaches its active frames before the dodge test"
	)
	await _press_action_frames("dodge")
	_check(player.state != PlayerScript.State.DODGE, "dodge is refused during air-slash active frames")
	_check(player.get_dodge_charges() == 2, "a refused air-slash dodge spends no charge")
	await _wait(0.5)

	await _reset_all()
	await _place_airborne(Vector3(0.0, 4.0, 0.0))
	await _tap("attack")
	_check(player._air_slash_active, "air slash starts before the windup dodge")
	await _press_action_frames("dodge")
	_check(player.state == PlayerScript.State.DODGE, "dodge is allowed during air-slash windup")
	_check(not player._air_slash_active, "air dodge cancels the air slash during windup")
	_check(player.get_dodge_charges() == 1, "windup-cancel dodge spends one charge")
	await _wait(0.4)


func _test_air_dodge_touchdown() -> void:
	await _reset_all()
	await _place_airborne(Vector3(0.0, 0.25, 0.0))
	_check(not player.is_on_floor(), "touchdown test starts just above the floor")
	await _press_action_frames("dodge")
	_check(player.state == PlayerScript.State.DODGE, "touchdown dodge starts in the air")
	var landed := false
	for _i in range(30):
		await get_tree().physics_frame
		if player.is_on_floor():
			landed = true
			break
	_check(landed, "player touches down during the air dodge")
	_check(player.state == PlayerScript.State.DODGE, "dodge continues after touching down early")
	_check(
		Vector2(player.velocity.x, player.velocity.z).length() > 10.0,
		"touchdown keeps the dodge's horizontal slide"
	)
	var ended := false
	for _i in range(30):
		await get_tree().physics_frame
		if player.state == PlayerScript.State.NORMAL:
			ended = true
			break
	_check(ended, "touchdown dodge ends on its normal timer")
	await _wait(0.2)


func _test_air_dodge_exit() -> void:
	await _reset_all()
	await _place_airborne(Vector3(0.0, 8.0, 0.0))
	player.velocity = Vector3(6.0, 0.0, 0.0)
	await _press_action_frames("dodge")
	_check(player.state == PlayerScript.State.DODGE, "air-dodge exit test starts a dodge")
	var deadline := Time.get_ticks_msec() + 1000
	while player.state == PlayerScript.State.DODGE and Time.get_ticks_msec() < deadline:
		await get_tree().physics_frame
	_check(player.state == PlayerScript.State.NORMAL, "air dodge returns to normal movement")
	_check(not player.is_on_floor(), "air-dodge exit happens in the air")
	var exit_speed := Vector2(player.velocity.x, player.velocity.z).length()
	_check(exit_speed > 10.0, "air-dodge exit keeps its horizontal speed (%.1f m/s)" % exit_speed)
	await _wait(0.2)
	var later_speed := Vector2(player.velocity.x, player.velocity.z).length()
	_check(later_speed < exit_speed, "air drag reduces the carried speed after the dodge")
	await _wait(0.4)


func _test_air_dodge_gate_and_charges() -> void:
	await _reset_all()
	await _place_airborne(Vector3(0.0, 8.0, 0.0))
	player._dodge_cooldown = 0.0
	await _press_action_frames("dodge")
	_check(player.get_dodge_charges() == 1, "first air dodge spends one charge")
	await _press_action_frames("dodge")
	_check(player.get_dodge_charges() == 1, "the 0.5 s gate blocks an immediate air dodge")
	_check(player._dodge_cooldown > 0.0, "the shared gate runs after an air dodge")
	await _wait(0.5)
	await _press_action_frames("dodge")
	_check(player.get_dodge_charges() == 0, "both charges can be spent in one airtime")
	_check(hud.dodge_pips.charges == 0, "HUD shows both air-dodge charges spent")
	await _wait(0.3)

	await _place_airborne(Vector3(0.0, 6.0, 0.0))
	player._dodge_cooldown = 0.0
	await _press_action_frames("dodge")
	_check(player.state != PlayerScript.State.DODGE, "air dodge is blocked at zero charges")
	_check(player.get_dodge_charges() == 0, "zero-charge air dodge spends nothing")
	await _wait(0.3)


func _test_air_dodge_jump_interaction() -> void:
	await _reset_all()
	await _tap("jump")
	await _wait(0.2)
	_check(player.get_air_jumps_left() == 1, "jump leaves the air jump available")
	await _press_action_frames("dodge")
	_check(player.state == PlayerScript.State.DODGE, "air dodge starts after a jump")
	_check(player.get_air_jumps_left() == 1, "air dodge does not refresh or consume the air jump")
	await _press_action_frames("jump")
	_check(player.state == PlayerScript.State.DODGE, "jump is unavailable during an air dodge")
	await _wait(0.3)
	_check(player.get_air_jumps_left() == 1 or player.is_on_floor(), "air jump survives the air dodge")
	await _wait(0.6)

	await _reset_all()
	await _tap("jump")
	await _wait(0.2)
	await _tap("jump")
	_check(player.get_air_jumps_left() == 0, "double jump consumes the air jump")
	await _press_action_frames("dodge")
	_check(player.state == PlayerScript.State.DODGE, "air dodge starts after the air jump is spent")
	_check(player.get_air_jumps_left() == 0, "air dodge does not refresh a spent air jump")
	await _wait(0.8)


func _test_air_dodge_skill_rules() -> void:
	# The dash skill refuses the dodge.
	await _reset_all()
	player._skill_cooldowns[0] = 0.0
	await _press("skill_1")
	await _press_action_frames("dodge")
	_check(player.state == PlayerScript.State.SKILL, "dash skill refuses an air dodge input")
	_check(player.get_dodge_charges() == 2, "a refused dash-skill dodge spends no charge")
	await _wait(0.4)

	# The jump-slam dive refuses the dodge.
	await _reset_all()
	await _place_airborne(Vector3(0.0, 5.0, 0.0))
	player._skill_cooldowns[3] = 0.0
	await _tap("skill_4")
	_check(player.state == PlayerScript.State.SKILL, "airborne jump slam starts its dive")
	await _press_action_frames("dodge")
	_check(player.state == PlayerScript.State.SKILL, "jump-slam dive refuses the air dodge")
	_check(player.get_dodge_charges() == 2, "a refused jump-slam dodge spends no charge")
	await _wait(1.0)

	# A cancelable skill is cancelled by the air dodge.
	await _reset_all()
	await _place_airborne(Vector3(0.0, 5.0, 0.0))
	player._skill_cooldowns[4] = 0.0
	await _tap("skill_5")
	_check(player.state == PlayerScript.State.SKILL, "charged sweep starts midair")
	await _press_action_frames("dodge")
	_check(player.state == PlayerScript.State.DODGE, "air dodge cancels a cancelable skill midair")
	_check(player.get_active_skill_slot() == -1, "cancelled skill slot is cleared")
	_check(player.get_dodge_charges() == 1, "skill-cancel dodge spends one charge")
	await _wait(0.4)

	# Storm aiming is cancelled by the air dodge.
	await _reset_all()
	await _select_bow()
	await _place_airborne(Vector3(0.0, 5.0, 0.0))
	player._skill_cooldowns[2] = 0.0
	await _tap("skill_3")
	_check(player.is_storm_aiming(), "storm aiming starts midair")
	await _press_action_frames("dodge")
	_check(not player.is_storm_aiming(), "air dodge cancels storm aiming")
	_check(player.state == PlayerScript.State.DODGE, "air dodge starts from storm aiming")
	await _wait(0.4)

	await _reset_all()


func _test_dodge_into_sprint() -> void:
	await _reset_all()
	Input.action_release("move_forward")
	Input.action_release("dodge")
	player._dodge_cooldown = 0.0
	player._dodge_charges = player.dodge_max_charges

	Input.action_press("move_forward")
	Input.action_press("dodge")
	var waited := 0
	while player.state != PlayerScript.State.DODGE and waited < 20:
		await get_tree().physics_frame
		waited += 1
	_check(
		player.state == PlayerScript.State.DODGE,
		"holding Shift and movement starts a dodge"
	)

	var speeds: Array[float] = []
	for _i in range(42):
		await get_tree().physics_frame
		speeds.append(Vector2(player.velocity.x, player.velocity.z).length())
	Input.action_release("move_forward")
	Input.action_release("dodge")

	var peak := 0.0
	var lowest := INF
	for speed in speeds:
		peak = maxf(peak, speed)
		lowest = minf(lowest, speed)
	_check(peak > 15.0, "the dodge keeps its 16 m/s peak (%.2f)" % peak)
	_check(
		lowest >= player.sprint_speed - 0.1,
		"the body never stops between dodge and sprint (min %.2f)" % lowest
	)
	_check(
		absf(speeds[speeds.size() - 1] - player.sprint_speed) < 0.5,
		"the dodge exits at sprint speed (%.2f)" % speeds[speeds.size() - 1]
	)

	var monotonic := true
	for i in range(1, speeds.size()):
		if speeds[i] > speeds[i - 1] + 0.05:
			monotonic = false
	_check(monotonic, "dodge exit speed only eases down into sprint")
	_check(player.state == PlayerScript.State.NORMAL, "the dodge returns to the normal state")

	# A tap-dodge with no held sprint still stops at its endpoint.
	await _reset_all()
	player._dodge_cooldown = 0.0
	await _tap("dodge")
	await _wait(0.35)
	_check(
		Vector2(player.velocity.x, player.velocity.z).length() < 0.5,
		"a tap-dodge without held sprint still stops"
	)
	await _reset_all()


func _test_health_regen() -> void:
	await _reset_all()
	player.health = 50.0
	player._combat_timer = 0.0
	await _wait(1.0)
	_check(player.health == 50.0, "no regen during the out-of-combat delay")

	player._combat_timer = 10.0
	await _wait(0.5)
	_check(
		player.health > 54.0 and player.health < 57.0,
		"health regenerates at 10 HP/s after the delay (%.1f)" % player.health
	)

	await _wait(5.0)
	_check(player.health == 100.0, "regen stops at max health (%.1f)" % player.health)

	# Damage taken resets the out-of-combat timer.
	player.health = 80.0
	player._combat_timer = 10.0
	player.take_damage(10.0, Vector3.ZERO)
	_check(player.health == 70.0, "damage still applies during the regen window")
	await _wait(1.0)
	_check(player.health == 70.0, "taking damage restarts the out-of-combat delay")

	# Damage dealt resets the timer too. Only the brief window between the
	# timer expiring and the hit landing regenerates.
	var grunt: Node = _enemy("Grunt2")
	_arm_enemy(grunt, Vector3(0.0, 0.05, -1.1), 80.0, false)
	var before: float = player.health
	player._combat_timer = 10.0
	await _press("attack")
	await _wait(0.35)
	var after_hit: float = player.health
	_check(player._combat_timer < 1.0, "landing a hit restarts the out-of-combat delay (%.2f)" % player._combat_timer)
	_check(
		after_hit > before and after_hit < before + 3.0,
		"regen ran only before the hit landed (%.1f -> %.1f)" % [before, after_hit]
	)
	await _wait(0.6)
	_check(player.health == after_hit, "regen stays paused after dealing damage")
	player._cancel_attack()


func _test_enemy_attack() -> void:
	var grunt: Node = _enemy("Grunt2")
	_park_all_except([grunt])
	player.global_position = Vector3(0.0, 0.05, 2.0)
	player.velocity = Vector3.ZERO
	player.health = 100.0
	player._invuln_timer = 0.0
	grunt.global_position = Vector3(0.0, 0.05, 0.9)
	grunt.health = 80.0
	grunt.state = 0
	grunt.attack_cd = 0.0
	grunt.set_physics_process(true)
	await _wait(0.2)
	_check(grunt.state == 1, "grunt telegraphs before attacking")

	var before: float = player.health
	await _wait(0.6)
	_check(player.health < before, "grunt attack damages the player (%.1f -> %.1f)" % [before, player.health])
	_check(player.health == 84.0, "grunt attack deals 16 (got %.1f)" % player.health)
	grunt.set_physics_process(false)
	player.health = 100.0


## The enemy swing asks HitZone for its player target only. A bystander enemy
## inside the same volume must never take damage.
func _test_enemy_friendly_fire() -> void:
	await _reset_all()
	var attacker: Node = _enemy("Grunt1")
	var bystander: Node = _enemy("Grunt2")
	_park_all_except([attacker, bystander])
	_stage_enemy(attacker, Vector3(0.0, 0.05, -1.4), EnemyScript.State.WINDUP, true)
	attacker.state_timer = 0.05
	attacker.attack_cd = 0.0
	_stage_enemy(bystander, Vector3(0.0, 0.05, -2.2))
	player.global_position = Vector3(0.0, 0.05, -3.0)
	player.velocity = Vector3.ZERO
	player.health = 100.0
	player._invuln_timer = 0.0
	await _wait(0.35)

	_check(player.health == 84.0, "the enemy swing damages the player")
	_check(bystander.health == 80.0, "the enemy swing cannot hit another enemy")
	attacker.set_physics_process(false)
	player.health = 100.0
	await _reset_all()


## Cover still blocks the enemy swing even when the player is inside its reach.
func _test_enemy_attack_cover() -> void:
	await _reset_all()
	var grunt: Node = _enemy("Grunt1")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(12.0, 0.05, 21.1), EnemyScript.State.WINDUP, true)
	grunt.state_timer = 0.05
	grunt.attack_cd = 0.0
	player.global_position = Vector3(12.0, 0.05, 18.9)
	player.velocity = Vector3.ZERO
	player.health = 100.0
	player._invuln_timer = 0.0
	await _wait(0.35)

	_check(player.health == 100.0, "a pillar blocks the enemy swing")
	grunt.set_physics_process(false)
	await _reset_all()


func _test_enemy_hit_zones() -> void:
	await _reset_all()
	var grunt: Node = _enemy("Grunt1")
	_stage_enemy(grunt, Vector3(0.0, 0.05, -1.5), EnemyScript.State.WINDUP, true)
	grunt.state_timer = 0.4
	grunt.attack_cd = 0.0
	player.health = 100.0
	player._invuln_timer = 0.0
	await _wait(0.05)
	var zone: Node = grunt.get_node("HitZone")
	_check(not zone.visible, "enemy hides its zone during windup")
	var seen := await _await_hit_zone(grunt, true, 1.0)
	_check(seen, "grunt shows its half-cylinder during ACTIVE")
	var grunt_width := 0.0
	if seen:
		var shape: Dictionary = zone.get_shape_description()
		grunt_width = float(shape.get("radius", 0.0)) * 2.0
		var expected: float = 2.0 * (grunt.attack_range + 0.45)
		_check(
			int(shape.get("kind", -1)) == HitZone.ShapeKind.HALF_CYLINDER,
			"grunt zone reports its half-cylinder"
		)
		_check(absf(grunt_width - expected) < 0.05, "grunt zone matches its reach (%.2f)" % grunt_width)
		_check(
			is_equal_approx(float(shape.get("band", 0.0)), grunt.vertical_hit_band),
			"grunt zone reports its vertical band"
		)
	var hidden := await _await_hit_zone(grunt, false, 1.0)
	_check(hidden, "grunt hides its zone after ACTIVE")
	grunt.set_physics_process(false)

	await _reset_all()
	var brute: Node = _enemy("Brute")
	_stage_enemy(brute, Vector3(0.0, 0.05, -2.0), EnemyScript.State.WINDUP, true)
	brute.state_timer = 0.2
	brute.attack_cd = 0.0
	player.health = 100.0
	player._invuln_timer = 0.0
	await _wait(0.05)
	zone = brute.get_node("HitZone")
	_check(not zone.visible, "brute hides its zone during windup")
	seen = await _await_hit_zone(brute, true, 1.0)
	_check(seen, "brute shows its half-cylinder during ACTIVE")
	if seen:
		var shape: Dictionary = zone.get_shape_description()
		var brute_width: float = float(shape.get("radius", 0.0)) * 2.0
		var expected: float = 2.0 * (brute.attack_range + 0.45)
		_check(absf(brute_width - expected) < 0.05, "brute zone matches its reach (%.2f)" % brute_width)
		_check(brute_width > grunt_width, "brute zone is wider than the grunt zone")
	hidden = await _await_hit_zone(brute, false, 1.5)
	_check(hidden, "brute hides its zone after ACTIVE")
	brute.set_physics_process(false)


func _test_repulse() -> void:
	await _reset_all()
	var near: Node = _enemy("Grunt2")
	var far: Node = _enemy("Grunt3")
	var out_of_range: Node = _enemy("Brute")
	_arm_enemy(near, Vector3(0.0, 0.05, -1.5), 80.0, true)
	_arm_enemy(far, Vector3(0.0, 0.05, 3.0), 80.0, true)
	_arm_enemy(out_of_range, Vector3(3.5, 0.05, 0.0), 320.0, false)
	await _wait(0.1)

	await _press("skill_2")
	await _wait(0.5)

	_check(near.health == 56.0, "repulse hits the enemy at 1.5 m for 24 (got %.1f)" % near.health)
	_check(far.health == 56.0, "repulse hits the enemy at 3.0 m for 24 (got %.1f)" % far.health)
	_check(out_of_range.health == 320.0, "repulse misses the enemy at 3.5 m")
	_check(near.is_stunned(), "repulse stuns the nearby enemy")
	_check(far.is_stunned(), "repulse stuns the enemy behind")
	_check(near.global_position.z < -1.6, "repulse pushes the nearby enemy away (z=%.2f)" % near.global_position.z)
	_check(far.global_position.z > 3.0, "repulse pushes the enemy behind away (z=%.2f)" % far.global_position.z)
	_check(player._skill_cooldowns[1] > 4.0, "repulse cooldown starts on press")

	var before: float = near.health
	await _press("skill_2")
	await _wait(0.25)
	_check(near.health == before, "repulse cannot fire during cooldown")

	await _reset_all()
	var target: Node = _enemy("Grunt2")
	var brute: Node = _enemy("Brute")
	_arm_enemy(target, Vector3(0.0, 0.05, -2.0), 80.0, false)
	_arm_enemy(brute, Vector3(0.0, 0.05, 3.0), 320.0, false)
	var brute_before: Vector3 = brute.global_position
	await _wait(0.1)

	await _press("skill_2")
	await _wait(0.45)

	_check(target.health == 56.0, "repulse damages the grounded target (got %.1f)" % target.health)
	_check(brute.health == 296.0, "repulse damages the brute for 24 (got %.1f)" % brute.health)
	_check(brute.is_stunned(), "repulse stuns the brute")
	_check(brute.global_position.distance_to(brute_before) < 0.05, "repulse does not move the brute")


func _test_overhead_weakness() -> void:
	await _reset_all()
	var target: Node = _enemy("Grunt2")
	var decoy: Node = _enemy("Grunt3")
	_arm_enemy(target, Vector3(0.0, 0.05, -2.2), 80.0, false)
	_arm_enemy(decoy, Vector3(1.8, 0.05, -2.0), 80.0, false)
	_aim_at(target)
	await _wait(0.1)

	await _press("skill_3")
	await _wait(0.55)

	_check(target.health == 60.0, "overhead deals 20 to the reticle target (got %.1f)" % target.health)
	_check(decoy.health == 80.0, "overhead ignores the off-reticle enemy")
	_check(target.weakness_time > 5.4, "overhead applies 6 s of weakness (got %.2f)" % target.weakness_time)
	_check(target._weak_label.visible, "WEAK label is visible")
	_check(target._weak_label.text.begins_with("WEAK "), "WEAK label shows a timer")

	target.health = 80.0
	await _wait(0.2)
	await _press("attack")
	await _wait(0.35)
	_check(target.health == 56.0, "weakness doubles a follow-up light (got %.1f)" % target.health)

	await _reset_all()
	var brute: Node = _enemy("Brute")
	_arm_enemy(brute, Vector3(0.0, 0.05, -2.2), 320.0, false)
	_aim_at(brute)
	brute.apply_weakness(4.0)
	await _wait(0.1)

	await _press("skill_3")
	await _wait(0.55)
	_check(brute.weakness_time > 9.5 and brute.weakness_time < 10.5, "overhead adds 6 s to existing weakness (got %.2f)" % brute.weakness_time)
	_check(brute.health == 280.0, "weakness doubles the overhead against the brute (got %.1f)" % brute.health)

	await _reset_all()
	var far: Node = _enemy("Grunt2")
	_arm_enemy(far, Vector3(0.0, 0.05, -4.0), 80.0, false)
	_aim_at(far)
	await _wait(0.1)

	await _press("skill_3")
	await _wait(0.55)
	_check(far.health == 80.0, "out-of-range overhead whiffs")
	_check(player._skill_cooldowns[2] > 4.0, "whiffed overhead consumes its cooldown")
	_check(far.weakness_time == 0.0, "whiffed overhead applies no weakness")

	await _reset_all()
	var stunned: Node = _enemy("Grunt2")
	_arm_enemy(stunned, Vector3(0.0, 0.05, -3.0), 80.0, true)
	stunned.apply_weakness(6.0)
	stunned.state = 4
	stunned.state_timer = 10.0
	await _wait(1.0)
	_check(stunned.weakness_time < 5.2 and stunned.weakness_time > 4.5, "weakness decays during stun (got %.2f)" % stunned.weakness_time)

	stunned.begin_carry(player)
	var carried_before: float = stunned.weakness_time
	await _wait(0.5)
	_check(stunned.weakness_time < carried_before - 0.3, "weakness decays while carried (got %.2f)" % stunned.weakness_time)
	stunned.release_from_carry(Vector3.FORWARD)
	stunned.set_physics_process(false)


func _test_jump_slam() -> void:
	await _reset_all()
	var in_line: Node = _enemy("Grunt2")
	var off_line: Node = _enemy("Grunt3")
	var beyond: Node = _enemy("Grunt4")
	_arm_enemy(in_line, Vector3(0.0, 0.05, -2.5), 80.0, false)
	_arm_enemy(off_line, Vector3(2.5, 0.05, -2.5), 80.0, false)
	_arm_enemy(beyond, Vector3(0.0, 0.05, -6.2), 80.0, false)
	await _wait(0.1)

	var start: Vector3 = player.global_position
	await _press("skill_4")
	await _wait(1.2)

	var drift := Vector2(player.global_position.x - start.x, player.global_position.z - start.z).length()
	_check(drift < 0.2, "ground slam keeps x/z planted (drift %.2f)" % drift)
	_check(in_line.health == 50.0, "ground slam hits the line for 30 (got %.1f)" % in_line.health)
	_check(off_line.health == 80.0, "ground slam misses the off-line enemy")
	_check(beyond.health == 80.0, "ground slam misses beyond its corridor")
	_check(player.is_on_floor(), "ground slam returns to the floor")
	_check(player._skill_cooldowns[3] > 3.0, "slam cooldown starts on press")
	var rest_height: float = player.global_position.y
	await _press("skill_4")
	await _wait(0.15)
	_check(player.global_position.y < rest_height + 0.2, "slam cannot recast during cooldown")

	await _reset_all()
	in_line = _enemy("Grunt2")
	off_line = _enemy("Grunt3")
	_arm_enemy(in_line, Vector3(0.0, 0.05, -2.5), 80.0, false)
	_arm_enemy(off_line, Vector3(2.5, 0.05, -2.5), 80.0, false)
	player.global_position = Vector3(0.0, 3.0, 0.0)
	player.velocity = Vector3.ZERO
	await _wait(0.05)

	var start_height: float = player.global_position.y
	Input.action_press("skill_4")
	await _wait(0.08)
	Input.action_release("skill_4")
	_check(player.velocity.y <= 0.0, "air slam never gains upward velocity")
	_check(player.global_position.y < start_height, "air slam dives immediately")
	await _wait(0.4)
	_check(player.is_on_floor(), "air slam lands")
	await _wait(0.3)
	_check(in_line.health == 50.0, "air slam hits the line on landing (got %.1f)" % in_line.health)
	_check(off_line.health == 80.0, "air slam misses the off-line enemy")

	await _reset_all()
	var brute: Node = _enemy("Brute")
	_arm_enemy(brute, Vector3(0.0, 0.05, -2.5), 320.0, false)
	var brute_before: Vector3 = brute.global_position
	await _wait(0.1)
	await _press("skill_4")
	await _wait(1.2)
	_check(brute.health == 290.0, "ground slam damages the brute for 30 (got %.1f)" % brute.health)
	_check(brute.is_stunned(), "ground slam stuns the brute")
	_check(brute.global_position.distance_to(brute_before) < 0.05, "ground slam does not knock the brute back")


func _test_charged_sweep() -> void:
	await _reset_all()
	var brute: Node = _enemy("Brute")
	var behind: Node = _enemy("Grunt2")
	_arm_enemy(brute, Vector3(0.0, 0.05, -2.5), 320.0, false)
	_arm_enemy(behind, Vector3(0.0, 0.05, 2.5), 80.0, false)
	var brute_before: Vector3 = brute.global_position
	await _wait(0.1)

	await _press("skill_5")
	await _wait(0.5)
	_check(brute.health == 320.0, "charged sweep deals no damage during the charge")
	_check(player._skill_cooldowns[4] > 4.0, "charged sweep cooldown runs during the charge")

	await _wait(0.55)
	_check(brute.health == 275.0, "charged sweep hits the front target for 45 (got %.1f)" % brute.health)
	_check(behind.health == 80.0, "charged sweep misses the target behind")
	_check(brute.is_stunned(), "charged sweep stuns the brute")
	_check(brute.global_position.distance_to(brute_before) < 0.05, "charged sweep does not knock the brute back")

	await _reset_all()
	var left: Node = _enemy("Grunt2")
	var right: Node = _enemy("Grunt3")
	_arm_enemy(left, Vector3(-3.0, 0.05, 0.0), 100.0, false)
	_arm_enemy(right, Vector3(3.0, 0.05, 0.0), 100.0, false)
	await _wait(0.1)

	await _press("skill_5")
	await _wait(0.2)
	player.camera_yaw.rotation.y = PI * 0.5
	await _wait(0.7)

	_check(left.health == 55.0, "sweep locks to the live aim at the active frame (got %.1f)" % left.health)
	_check(right.health == 100.0, "sweep misses what is behind the locked aim")


func _test_skill_hit_zones() -> void:
	var zone: Node = player.get_node("HitZone")

	await _reset_all()
	player._skill_cooldowns[0] = 0.0
	Input.action_press("skill_1")
	await get_tree().physics_frame
	Input.action_release("skill_1")
	var seen := await _await_hit_zone(player, true, 0.1)
	_check(seen, "dash shows its zone while travelling")
	if seen:
		var skill: SkillDef = player.skill_set.skills[0]
		var shape: Dictionary = zone.get_shape_description()
		_check(
			is_equal_approx(float(shape.get("radius", 0.0)), skill.dash_hit_radius),
			"dash zone is 2.4 m wide"
		)
		_check(
			is_equal_approx(float(shape.get("arc_degrees", 0.0)), 180.0),
			"dash zone covers only the forward half"
		)
		_check(
			is_equal_approx(float(shape.get("band", 0.0)), player.vertical_hit_band),
			"dash zone reports its vertical band"
		)
	var hidden := await _await_hit_zone(player, false, 0.6)
	_check(hidden, "dash hides its zone at the endpoint")
	await _wait(0.2)

	await _reset_all()
	Input.action_press("skill_2")
	await get_tree().physics_frame
	Input.action_release("skill_2")
	_check(not zone.visible, "repulse hides the zone during windup")
	seen = await _await_hit_zone(player, true, 0.6)
	_check(seen, "repulse shows its zone during active frames")
	if seen:
		var skill: SkillDef = player.skill_set.skills[1]
		var shape: Dictionary = zone.get_shape_description()
		_check(
			is_equal_approx(float(shape.get("radius", 0.0)), skill.radius),
			"repulse zone reaches 3.2 m"
		)
		_check(
			is_equal_approx(float(shape.get("arc_degrees", 0.0)), 360.0),
			"repulse zone is the full circle"
		)
		_check(
			is_equal_approx(float(shape.get("band", 0.0)), player.vertical_hit_band),
			"repulse zone is clipped to the vertical band"
		)
	hidden = await _await_hit_zone(player, false, 0.5)
	_check(hidden, "repulse hides the zone after active frames")

	await _reset_all()
	Input.action_press("skill_3")
	await get_tree().physics_frame
	Input.action_release("skill_3")
	_check(not zone.visible, "overhead hides the zone during windup")
	seen = await _await_hit_zone(player, true, 0.7)
	_check(seen, "overhead shows its zone during active frames")
	if seen:
		var skill: SkillDef = player.skill_set.skills[2]
		var shape: Dictionary = zone.get_shape_description()
		_check(
			is_equal_approx(float(shape.get("radius", 0.0)), skill.range),
			"overhead zone is the full 2.8 m candidate sphere"
		)
		_check(
			is_equal_approx(float(shape.get("arc_degrees", 0.0)), 360.0),
			"overhead zone is the full circle"
		)
	hidden = await _await_hit_zone(player, false, 0.5)
	_check(hidden, "overhead hides the zone after active frames")

	await _reset_all()
	Input.action_press("skill_4")
	await get_tree().physics_frame
	Input.action_release("skill_4")
	await _wait(0.2)
	_check(not zone.visible, "jump slam hides the zone during the hop and dive")
	seen = await _await_hit_zone(player, true, 0.9)
	_check(seen, "jump slam shows its zone on impact")
	if seen:
		var skill: SkillDef = player.skill_set.skills[3]
		var shape: Dictionary = zone.get_shape_description()
		_check(
			int(shape.get("kind", -1)) == HitZone.ShapeKind.BOX,
			"slam zone reports its box"
		)
		_check(
			is_equal_approx(float(shape.get("width", 0.0)), skill.line_width),
			"slam zone is 2.4 m wide"
		)
		_check(
			is_equal_approx(float(shape.get("length", 0.0)), skill.line_length),
			"slam zone is 5.0 m long"
		)
		_check(
			is_equal_approx(
				float(shape.get("height", 0.0)), 3.0
			),
			"slam zone reports its full box height"
		)
		_check(
			is_equal_approx(float(shape.get("band", 0.0)), player.vertical_hit_band),
			"slam zone reports its vertical band"
		)
	hidden = await _await_hit_zone(player, false, 0.5)
	_check(hidden, "jump slam hides the zone after impact")
	await _wait(0.4)

	await _reset_all()
	Input.action_press("skill_5")
	await get_tree().physics_frame
	Input.action_release("skill_5")
	await _wait(0.3)
	_check(not zone.visible, "charged sweep hides the zone during the charge")
	seen = await _await_hit_zone(player, true, 0.9)
	_check(seen, "charged sweep shows its zone after the charge")
	if seen:
		var skill: SkillDef = player.skill_set.skills[4]
		var shape: Dictionary = zone.get_shape_description()
		_check(
			is_equal_approx(float(shape.get("radius", 0.0)), skill.range),
			"charged sweep zone reaches 4 m"
		)
		_check(
			is_equal_approx(float(shape.get("arc_degrees", 0.0)), skill.arc_degrees),
			"charged sweep zone uses its written arc"
		)
	hidden = await _await_hit_zone(player, false, 0.5)
	_check(hidden, "charged sweep hides the zone after active frames")


func _test_priority_rules() -> void:
	await _reset_all()
	var target: Node = _enemy("Grunt2")
	_arm_enemy(target, Vector3(0.0, 0.05, -2.0), 100.0, false)
	await _wait(0.1)

	await _tap("attack")
	_check(player.is_attacking(), "combo is active")
	await _tap("skill_2")
	_check(player.get_active_skill_slot() == 1, "skill 2 interrupts combo windup")

	await _reset_all()
	await _tap("attack")
	await _wait(0.25)
	await _tap("skill_2")
	_check(player.get_active_skill_slot() == 1, "skill 2 interrupts combo recovery")
	await _wait(0.8)

	await _reset_all()
	await _tap("attack")
	await _wait(0.15)
	await _tap("skill_2")
	_check(player.get_active_skill_slot() == -1, "skill 2 cannot interrupt combo active frames")
	await _wait_until_attack_idle()

	await _reset_all()
	await _tap("skill_5")
	await _wait(0.2)
	await _tap("skill_2")
	_check(player.get_active_skill_slot() == 1, "skill 2 interrupts the charged sweep")
	_check(player._skill_cooldowns[4] > 4.0, "interrupted charged sweep keeps its cooldown")
	await _wait(1.0)

	await _reset_all()
	await _tap("skill_2")
	await _wait(0.2)
	await _tap("skill_3")
	_check(player.get_active_skill_slot() == 1, "another skill cannot interrupt repulse active frames")
	_check(player._skill_cooldowns[2] == 0.0, "blocked skill 3 was not consumed")
	await _wait(0.8)

	await _reset_all()
	await _tap("skill_5")
	await _wait(0.2)
	await _tap("dodge")
	_check(player._invuln_timer > 0.25, "dodge starts during the charge")
	_check(player.get_active_skill_slot() == -1, "dodge cancels the charge")
	_check(player._skill_cooldowns[4] > 4.0, "dodge-cancelled charge keeps its cooldown")
	await _wait(0.5)

	await _reset_all()
	await _tap("skill_5")
	await _wait(0.2)
	await _tap("attack")
	_check(player.get_active_skill_slot() == 4, "LMB cannot interrupt a skill")
	_check(not player.is_attacking(), "LMB did not start a combo during the skill")
	await _wait(1.2)

	await _reset_all()
	await _tap("dodge")
	await _tap("skill_2")
	_check(player._dodge_timer > 0.0, "dodge is still running")
	_check(player.get_active_skill_slot() == -1, "skill input during a dodge is ignored")
	await _wait(0.5)


func _test_hit_zone_cancels() -> void:
	var zone: Node = player.get_node("HitZone")

	await _reset_all()
	Input.action_press("attack")
	await get_tree().physics_frame
	Input.action_release("attack")
	await _wait(0.03)
	await _tap("dodge")
	_check(not player.is_attacking(), "dodge cancelled the attack windup")
	_check(not zone.visible, "dodge cancel leaves no hit zone")
	await _wait(0.4)

	await _reset_all()
	Input.action_press("skill_5")
	await get_tree().physics_frame
	Input.action_release("skill_5")
	await _wait(0.2)
	_check(not zone.visible, "charged sweep shows no zone during the charge")
	await _tap("jump")
	_check(player.get_active_skill_slot() == -1, "jump cancelled the charged sweep")
	_check(not zone.visible, "jump cancel leaves no hit zone")
	await _wait(0.8)

	await _reset_all()
	Input.action_press("attack")
	await get_tree().physics_frame
	Input.action_release("attack")
	await _tap("skill_2")
	_check(player.get_active_skill_slot() == 1, "skill 2 interrupted the attack windup")
	_check(not zone.visible, "skill interrupt leaves no hit zone")
	await _wait(0.8)


func _test_hotbar() -> void:
	await _reset_all()
	_check(hud.skill_slots.size() == 5, "hotbar keeps five slots")
	for i in range(5):
		_check(hud.skill_slots[i].key_label.text == str(i + 1), "hotbar key %d is shown" % (i + 1))
	_check(hud.skill_slots[0].name_label.text == "Dash", "slot 1 is named Dash")
	_check(hud.skill_slots[4].name_label.text == "Charge", "slot 5 is named Charge")

	await _tap("skill_2")
	await _wait(0.1)
	var slot = hud.skill_slots[1]
	_check(slot.cooldown_label.visible, "cooling slot shows a countdown")
	_check(float(slot.cooldown_label.text) > 4.0, "countdown shows remaining seconds (%.1f)" % float(slot.cooldown_label.text))

	player._skill_cooldowns[1] = 0.0
	await _wait(0.1)
	_check(not slot.cooldown_label.visible, "slot returns to ready when the cooldown clears")

	var original_set: WeaponSkillSet = player.skill_set
	var single := WeaponSkillSet.new()
	single.display_name = "Test"
	var first: SkillDef = player.skill_set.skills[0]
	single.skills = [first] as Array[SkillDef]
	player.skill_set = single
	await _wait(0.1)
	_check(player._skill_cooldowns.size() == 1, "assigning a set resizes cooldowns")
	_check(hud.skill_slots.size() == 5, "a short skill set still draws five slots")
	_check(hud.skill_slots[0].skill == first, "assigned set fills the first slot")
	_check(hud.skill_slots[1].skill == null, "missing definitions draw empty slots")
	_check(hud.skill_slots[1].name_label.text == "", "empty slots have no name")
	_check(hud.hotbar.get_index() < hud.overlay.get_index(), "end overlay draws above the hotbar")

	player.skill_set = original_set
	await _wait(0.1)
	_check(player._skill_cooldowns.size() == 5, "restoring the set restores five cooldowns")

	var states: Array = []
	var capture := func(ratios: Array[float], remaining: Array[float]) -> void:
		states.append([ratios.duplicate(), remaining.duplicate()])
	player.skill_state_changed.connect(capture)
	await _tap("skill_2")
	await _wait(0.1)
	player.skill_state_changed.disconnect(capture)
	_check(not states.is_empty(), "skill state signal fires every tick")
	if not states.is_empty():
		var last: Array = states[states.size() - 1]
		var ratios: Array = last[0]
		var remaining: Array = last[1]
		_check(ratios.size() == 5 and remaining.size() == 5, "signal reports all five slots")
		if ratios.size() == 5 and remaining.size() == 5:
			var expected: float = 1.0 - float(remaining[1]) / player.skill_set.skills[1].cooldown
			_check(ratios[1] < 1.0, "used slot reports a partial ratio")
			_check(absf(float(ratios[1]) - expected) < 0.01, "ratio matches remaining time")
			_check(float(remaining[1]) > 4.0, "signal reports remaining cooldown")


func _test_jump() -> void:
	await _reset_all()
	var ground_y: float = player.global_position.y
	await _tap("jump")
	var apex := await _track_apex(0.9)
	_check(apex - ground_y > 1.2 and apex - ground_y < 1.8, "ground jump apex is about 1.5 m (%.2f)" % (apex - ground_y))
	_check(player.get_air_jumps_left() == 1, "landing restores the air jump")
	_check(player.is_on_floor(), "player returns to the floor after a jump")


func _test_double_jump_reset() -> void:
	await _reset_all()
	var ground_y: float = player.global_position.y
	await _tap("jump")
	await _wait(0.25)
	_check(player.get_air_jumps_left() == 1, "first jump leaves the air jump available")
	await _tap("jump")
	_check(player.get_air_jumps_left() == 0, "second jump consumes the air jump")
	var apex := await _track_apex(1.1)
	_check(apex - ground_y > 2.2 and apex - ground_y < 3.1, "double jump apex is about 2.7 m (%.2f)" % (apex - ground_y))
	_check(player.get_air_jumps_left() == 0 or player.is_on_floor(), "air jump does not refresh in midair")
	await _wait(0.4)
	_check(player.get_air_jumps_left() == 1, "landing resets the air jump")

	# A dash must not refresh the air jump.
	await _reset_all()
	await _tap("jump")
	await _wait(0.2)
	await _tap("jump")
	player._skill_cooldowns[0] = 0.0
	await _press("skill_1")
	await _wait(0.1)
	_check(player.get_air_jumps_left() == 0, "dashing does not refresh the air jump")
	await _wait(0.4)


func _test_wall_jump() -> void:
	await _reset_all()
	var wall := StaticBody3D.new()
	wall.collision_layer = 1
	wall.collision_mask = 0
	var shape := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(0.4, 8.0, 8.0)
	shape.shape = box
	wall.add_child(shape)
	arena.add_child(wall)
	wall.global_position = Vector3(30.0, 4.0, 0.0)

	player.camera_yaw.rotation.y = 0.0
	player.global_position = Vector3(29.3, 2.0, 0.0)
	player.velocity = Vector3.ZERO
	player._coyote_timer = 0.0
	player._wall_jump_cooldown = 0.0
	player._air_jumps_left = 1
	player._jump_buffer = 0.0
	Input.action_press("move_right")
	var wall_contact := false
	for _i in range(40):
		await get_tree().physics_frame
		if player.is_on_wall() and player.velocity.y < -2.0:
			wall_contact = true
			break
	_check(wall_contact, "the test body reaches a falling wall slide")

	Input.action_press("jump")
	await get_tree().physics_frame
	await get_tree().physics_frame
	var first_vy: float = player.velocity.y
	var first_vx: float = player.velocity.x
	Input.action_release("jump")
	_check(first_vy > 6.0, "wall jump launches upward (vy=%.2f)" % first_vy)
	_check(first_vx < -2.0, "wall jump pushes away from the wall (vx=%.2f)" % first_vx)
	_check(player.get_air_jumps_left() == 1, "wall jump leaves an unused double jump intact")

	# Spend the double jump first: a wall jump must still launch and must not
	# give the spent jump back.
	player.global_position = Vector3(29.3, 2.5, 0.0)
	player.velocity = Vector3.ZERO
	player._coyote_timer = 0.0
	player._wall_jump_cooldown = 0.0
	player._air_jumps_left = 0
	player._jump_buffer = 0.0
	wall_contact = false
	for _i in range(40):
		await get_tree().physics_frame
		if player.is_on_wall() and player.velocity.y < -2.0:
			wall_contact = true
			break
	_check(wall_contact, "the test body recontacts the wall for the chained jump")
	Input.action_press("jump")
	await get_tree().physics_frame
	await get_tree().physics_frame
	var second_vy: float = player.velocity.y
	var second_vx: float = player.velocity.x
	Input.action_release("jump")
	_check(second_vy > 6.0, "wall jump works after the double jump is spent (vy=%.2f)" % second_vy)
	_check(second_vx < -2.0, "the chained wall jump pushes away again (vx=%.2f)" % second_vx)
	_check(player.get_air_jumps_left() == 0, "a wall jump never refreshes the spent double jump")

	Input.action_release("move_right")
	wall.queue_free()
	await _wait(0.05)
	await _reset_all()


func _test_jump_cancels_attacks() -> void:
	await _reset_all()
	await _tap("attack")
	await _tap("jump")
	_check(not player.is_attacking(), "jump cancels attack windup")
	await _wait(0.12)
	_check(player.global_position.y > 0.15, "jump out of windup leaves the ground")
	await _wait(0.8)

	await _reset_all()
	await _tap("attack")
	await _wait(0.24)
	await _tap("jump")
	_check(not player.is_attacking(), "jump cancels attack recovery")
	await _wait(0.12)
	_check(player.global_position.y > 0.15, "jump out of recovery leaves the ground")
	await _wait(0.8)

	await _reset_all()
	await _tap("attack")
	await _wait(0.14)
	await _tap("jump")
	await _wait(0.04)
	_check(player.global_position.y < 0.15, "jump is blocked during active attack frames")
	await _wait(0.45)
	_check(player.global_position.y < 0.2, "a jump pressed in active frames is not buffered through them")
	await _wait(0.2)


func _test_jump_cancels_cancelable_skill() -> void:
	await _reset_all()
	await _tap("skill_5")
	await _wait(0.15)
	await _tap("jump")
	_check(player.get_active_skill_slot() == -1, "jump cancels a cancelable skill windup")
	await _wait(0.12)
	_check(player.global_position.y > 0.15, "jump launches out of the skill")
	await _wait(0.8)


func _test_coyote_and_buffer() -> void:
	await _reset_all()
	await _teleport_player(Vector3(10.5, 1.05, 10.0), 0.0)
	_check(player.is_on_floor(), "player stands on the test ledge")
	Input.action_press("move_right")
	var left_ledge := false
	for _i in range(40):
		await get_tree().physics_frame
		if not player.is_on_floor():
			left_ledge = true
			break
	Input.action_release("move_right")
	_check(left_ledge, "walking off the ledge leaves the floor")
	await _tap("jump")
	_check(player.get_air_jumps_left() == 1, "coyote jump keeps the air jump available")
	_check(player.global_position.y > 0.9, "coyote jump launches from the ledge (y=%.2f)" % player.global_position.y)
	await _wait(0.35)
	await _tap("jump")
	_check(player.get_air_jumps_left() == 0, "the air jump after coyote is still available once")
	await _wait(0.7)

	# Jump buffered just before landing.
	await _reset_all()
	await _tap("jump")
	await _wait(0.25)
	await _tap("jump")
	var ready_for_buffer := false
	for _i in range(150):
		await get_tree().physics_frame
		if player.velocity.y < -1.0 and player.global_position.y < 0.55 and not player.is_on_floor():
			ready_for_buffer = true
			break
	_check(ready_for_buffer, "player descends toward the floor with no air jumps")
	await _tap("jump")
	await _wait(0.12)
	_check(player.global_position.y > 0.2 or player.velocity.y > 0.0, "buffered jump fires on landing")
	await _wait(1.0)


func _test_sprint_jump() -> void:
	await _reset_all()
	Input.action_press("dodge")
	Input.action_press("move_forward")
	await _wait(0.6)
	await _tap("jump")
	await _wait(0.15)
	var horizontal := Vector2(player.velocity.x, player.velocity.z).length()
	_check(horizontal > 11.0, "sprint momentum carries into a jump at the new sprint speed (%.1f m/s)" % horizontal)
	Input.action_release("move_forward")
	Input.action_release("dodge")
	await _wait(1.0)


func _test_dash_directions() -> void:
	await _reset_all()
	player.camera_pitch.rotation.x = deg_to_rad(50.0)
	player._pitch = player.camera_pitch.rotation.x
	player._skill_cooldowns[0] = 0.0
	var start: Vector3 = player.global_position
	await _press("skill_1")
	await _wait(0.45)
	_check(player.global_position.y - start.y > 2.5, "grounded upward dash launches (dy=%.2f)" % (player.global_position.y - start.y))
	_check(player.global_position.z < start.z - 1.0, "upward dash keeps forward travel")
	await _reset_all()

	player.global_position = Vector3(0.0, 6.0, 0.0)
	player.velocity = Vector3.ZERO
	await _wait(0.1)
	player.camera_pitch.rotation.x = deg_to_rad(-55.0)
	player._pitch = player.camera_pitch.rotation.x
	player._skill_cooldowns[0] = 0.0
	start = player.global_position
	await _press("skill_1")
	await _wait(0.45)
	_check(player.global_position.y < start.y - 2.5, "airborne dash dives with the camera (dy=%.2f)" % (player.global_position.y - start.y))
	await _reset_all()

	# Upward dashes carry too: the carry is independent of pitch.
	var grunt: Node = _enemy("Grunt2")
	_stage_enemy(grunt, Vector3(0.0, 2.6, -1.0))
	player.camera_pitch.rotation.x = deg_to_rad(60.0)
	player._pitch = player.camera_pitch.rotation.x
	player._skill_cooldowns[0] = 0.0
	Input.action_press("skill_1")
	await _wait(0.02)
	Input.action_release("skill_1")
	var carried := false
	var closest := INF
	for _i in range(20):
		await get_tree().physics_frame
		if grunt.state == EnemyScript.State.CARRIED:
			carried = true
			closest = minf(closest, grunt.global_position.distance_to(player.global_position))
	_check(grunt.health == 55.0, "upward dash damages the enemy (hp=%.1f)" % grunt.health)
	_check(carried, "upward dash carries the enemy")
	_check(closest < 2.0, "upward-carried enemy rides with the dash (d=%.2f)" % closest)
	await _wait(0.4)
	_check(not player.is_carrying_enemies(), "upward dash releases its carry at the endpoint")
	await _reset_all()

	# Jump is unavailable during a dash.
	player._skill_cooldowns[0] = 0.0
	await _press("skill_1")
	await _wait(0.05)
	await _tap("jump")
	await _wait(0.05)
	_check(player.global_position.y < 0.25, "jump is unavailable during a dash")
	await _wait(0.4)
	await _reset_all()


func _test_dash_slide() -> void:
	await _reset_all()
	await _teleport_player(Vector3(0.0, 0.05, -13.0), 0.0)
	player._skill_cooldowns[0] = 0.0
	await _press("skill_1")
	await _wait(0.45)
	_check(player.global_position.z > -15.1, "a head-on dash is stopped by the wall (z=%.2f)" % player.global_position.z)

	await _reset_all()
	await _teleport_player(Vector3(0.0, 0.05, -13.0), deg_to_rad(45.0))
	player._skill_cooldowns[0] = 0.0
	await _press("skill_1")
	await _wait(0.45)
	_check(player.global_position.x < -2.0, "a glancing dash slides along the wall (x=%.2f)" % player.global_position.x)
	_check(player.global_position.z > -15.1, "the slide does not pass through the wall")
	await _reset_all()


func _test_dash_carry_slight_up() -> void:
	await _reset_all()
	var grunt: Node = _enemy("Grunt2")
	_park_all_except([grunt])
	grunt.global_position = Vector3(0.0, 0.05, -4.0)
	grunt.health = 80.0
	grunt.state = EnemyScript.State.IDLE
	grunt.velocity = Vector3.ZERO
	grunt.knockback = Vector3.ZERO
	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.camera_yaw.rotation.y = 0.0
	player._pitch = deg_to_rad(5.0)
	player.camera_pitch.rotation.x = player._pitch
	player._skill_cooldowns[0] = 0.0
	await _wait(0.1)

	Input.action_press("skill_1")
	await _wait(0.02)
	Input.action_release("skill_1")

	# The carried grunt must ride the launch at the player's height, not be
	# pinned to the floor below the carry spot.
	var max_grunt_y := -INF
	for _i in range(20):
		await get_tree().physics_frame
		max_grunt_y = maxf(max_grunt_y, grunt.global_position.y)

	_check(max_grunt_y > 0.3, "carried grunt rides the slight-up dash (max y=%.2f)" % max_grunt_y)
	player._pitch = 0.0
	player.camera_pitch.rotation.x = 0.0
	await _wait(0.4)
	await _reset_all()


func _test_dash_carry_dive() -> void:
	await _reset_all()
	var grunt: Node = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.0, 2.5, -1.27))
	player.global_position = Vector3(0.0, 6.0, 0.0)
	player.velocity = Vector3.ZERO
	player.camera_yaw.rotation.y = 0.0
	player._pitch = deg_to_rad(-70.0)
	player.camera_pitch.rotation.x = player._pitch
	player._skill_cooldowns[0] = 0.0
	await _wait(0.1)

	Input.action_press("skill_1")
	await _wait(0.02)
	Input.action_release("skill_1")

	# A downward dive must carry the enemy along the dash direction too.
	var carried := false
	var closest := INF
	for _i in range(24):
		await get_tree().physics_frame
		if grunt.state == EnemyScript.State.CARRIED:
			carried = true
			closest = minf(closest, grunt.global_position.distance_to(player.global_position))

	_check(carried, "dive dash carries the enemy")
	_check(closest < 2.0, "dive-carried enemy rides with the dash (d=%.2f)" % closest)
	await _wait(0.4)
	_check(not player.is_carrying_enemies(), "dive dash releases its carry at the endpoint")
	player._pitch = 0.0
	player.camera_pitch.rotation.x = 0.0
	await _reset_all()


func _test_vertical_hit_bands() -> void:
	await _reset_all()
	var high: Node = _enemy("Grunt2")
	_stage_enemy(high, Vector3(0.0, 2.05, -1.0))
	_aim_at(high)
	await _wait(0.05)
	await _press("attack")
	await _wait(0.35)
	_check(high.health == 68.0, "grounded light aimed up hits an enemy above (hp=%.1f)" % high.health)
	_check(not player.is_on_floor() or player.global_position.y < 0.2, "grounded attack stays on the floor")

	await _reset_all()
	high = _enemy("Grunt2")
	_stage_enemy(high, Vector3(0.0, 2.05, -1.4))
	await _tap("jump")
	await _wait(0.16)
	_aim_at(high)
	await _tap("attack")
	await _wait(0.4)
	_check(high.health == 68.0, "air slash reaches the enemy above (hp=%.1f)" % high.health)
	await _wait(0.8)


func _test_aim_below_from_ledge() -> void:
	await _reset_all()
	var platform := StaticBody3D.new()
	platform.collision_layer = 1
	platform.collision_mask = 0
	var shape := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(2.0, 0.3, 2.0)
	shape.shape = box
	platform.add_child(shape)
	arena.add_child(platform)
	platform.global_position = Vector3(0.0, 1.0, 0.5)

	var grunt: Node = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.0, 0.05, -1.2))
	player.global_position = Vector3(0.0, 1.15, 0.0)
	player.velocity = Vector3.ZERO
	await _wait(0.2)
	_check(player.is_on_floor(), "the test player stands on the ledge")
	_aim_at(grunt)
	await _wait(0.05)

	Input.action_press("attack")
	await get_tree().physics_frame
	Input.action_release("attack")
	var zone: Node = player.get_node("HitZone")
	var seen := await _await_hit_zone(player, true, 0.5)
	_check(seen, "a downward attack shows its volume")
	if seen:
		var pitched: Dictionary = zone.get_shape_description()
		_check(
			int(pitched.get("kind", -1)) == HitZone.ShapeKind.CONE,
			"pitched light uses the true 3D sector"
		)
		var direction: Vector3 = pitched.get("direction", Vector3.FORWARD)
		_check(
			direction.y < -0.1,
			"the attack volume points down at the enemy below"
		)
	await _wait(0.35)
	_check(
		grunt.health == 68.0,
		"a light aimed down hits an enemy below the ledge (hp=%.1f)" % grunt.health
	)
	await _wait_until_attack_idle()

	# A greatsword skill uses the same pitched aim.
	_stage_enemy(grunt, Vector3(0.0, 0.05, -1.2))
	player._skill_cooldowns[4] = 0.0
	_aim_at(grunt)
	await _wait(0.05)
	await _press("skill_5")
	await _wait(0.95)
	_check(
		grunt.health == 35.0,
		"the charged sweep aimed down hits the enemy below (hp=%.1f)" % grunt.health
	)

	platform.queue_free()
	await _wait(0.1)
	await _reset_all()


func _test_air_slash() -> void:
	await _reset_all()
	var grunt: Node = _enemy("Grunt2")
	_stage_enemy(grunt, Vector3(0.0, 4.2, -1.5))
	player.global_position = Vector3(0.0, 3.0, 0.0)
	player.velocity = Vector3.ZERO
	await _wait(0.05)
	_aim_at(grunt)
	await _tap("attack")
	await _wait(0.35)
	_check(grunt.health == 68.0, "air slash deals 12 damage (hp=%.1f)" % grunt.health)
	_check(not player.is_air_slash_available(), "air slash is spent for this airtime")
	_check(not player.is_on_floor(), "player is still airborne after the first air slash")

	var before: float = grunt.health
	await _tap("attack")
	await _wait(0.35)
	_check(grunt.health == before, "a second air slash is gated in the same airtime")
	await _wait(0.8)
	_check(player.is_on_floor(), "player lands after the air slash")
	_check(player.is_air_slash_available(), "air slash resets on landing")

	# A new jump restores the air slash.
	_stage_enemy(grunt, Vector3(0.0, 1.4, -1.5))
	await _tap("jump")
	await _wait(0.18)
	_aim_at(grunt)
	await _tap("attack")
	await _wait(0.4)
	_check(grunt.health == 68.0, "air slash is available again after landing (hp=%.1f)" % grunt.health)
	_check(not grunt.is_stunned(), "air slash does not stun the target")
	await _wait(0.8)

	# The same slash aims down at a target below the airborne player.
	grunt = _enemy("Grunt3")
	_stage_enemy(grunt, Vector3(0.0, 0.8, -1.0))
	player.global_position = Vector3(0.0, 3.0, 0.0)
	player.velocity = Vector3.ZERO
	player._cancel_attack()
	await _wait(0.05)
	_aim_at(grunt)
	await _tap("attack")
	await _wait(0.4)
	_check(grunt.health == 68.0, "air slash aims down at an enemy below (hp=%.1f)" % grunt.health)
	await _wait(0.8)


func _test_air_slash_hit_zone() -> void:
	await _reset_all()
	var grunt: Node = _enemy("Grunt2")
	_stage_enemy(grunt, Vector3(0.0, 0.8, -1.0))
	player.global_position = Vector3(0.0, 3.0, 0.0)
	player.velocity = Vector3.ZERO
	await _wait(0.05)
	_aim_at(grunt)
	var aim: Vector3 = -player.camera_pitch.global_transform.basis.z
	aim = aim.normalized()
	var zone: Node = player.get_node("HitZone")

	Input.action_press("attack")
	await get_tree().physics_frame
	Input.action_release("attack")
	_check(not zone.visible, "air slash hides the zone during windup")
	var seen := await _await_hit_zone(player, true, 0.5)
	_check(seen, "air slash shows the zone during active frames")
	if seen:
		var forward: Vector3 = -zone.global_transform.basis.z
		_check(forward.dot(aim) > 0.99, "air slash zone follows the 3D aim")
		var weapon: WeaponDef = player.get_active_weapon()
		var shape: Dictionary = zone.get_shape_description()
		_check(
			int(shape.get("kind", -1)) == HitZone.ShapeKind.CONE,
			"air slash zone reports its 3D cone"
		)
		_check(
			is_equal_approx(float(shape.get("radius", 0.0)), weapon.air_slash_range),
			"air slash zone reports its radius"
		)
		_check(
			is_equal_approx(
				float(shape.get("arc_degrees", 0.0)),
				weapon.air_slash_arc_degrees
			),
			"air slash zone reports its arc"
		)
		_check(
			not shape.has("band"),
			"air slash zone is not clipped to the ground band"
		)
	var hidden := await _await_hit_zone(player, false, 0.4)
	_check(hidden, "air slash hides the zone after active frames")
	await _wait(1.0)


func _test_overlapping_hit_zone_owner() -> void:
	await _reset_all()
	_park_all_except([])
	var weapon: WeaponDef = player.get_active_weapon()
	var windup: float = weapon.air_slash_windup
	var air_active: float = weapon.air_slash_active
	var light_active: float = weapon.light_active
	weapon.air_slash_windup = 0.6
	weapon.air_slash_active = 0.3
	weapon.light_active = 0.6
	player.global_position = Vector3(0.0, 3.0, 0.0)
	player.velocity = Vector3.ZERO
	player.camera_yaw.rotation.y = 0.0
	player._pitch = 0.0
	player.camera_pitch.rotation.x = 0.0
	await _wait(0.05)

	Input.action_press("attack")
	await get_tree().physics_frame
	Input.action_release("attack")
	await _wait(0.1)
	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.velocity = Vector3.ZERO
	await _wait(0.1)
	Input.action_press("attack")
	await get_tree().physics_frame
	Input.action_release("attack")

	var overlapped := false
	for _i in range(120):
		await get_tree().physics_frame
		if player._attack_phase == PlayerScript.AttackPhase.ACTIVE \
			and player._air_slash_phase == PlayerScript.AttackPhase.ACTIVE:
			overlapped = true
			break
	_check(overlapped, "air slash and ground attack overlap for this regression")
	var zone: Node = player.get_node("HitZone")
	_check(zone.visible, "overlapping attacks keep a hit zone visible")
	if zone.visible:
		var shape: Dictionary = zone.get_shape_description()
		_check(
			int(shape.get("kind", -1)) == HitZone.ShapeKind.SPHERE_SECTOR
				and is_equal_approx(float(shape.get("radius", 0.0)), weapon.light_range),
			"overlap shows the ground light sphere instead of the air slash cone"
		)

	weapon.air_slash_windup = windup
	weapon.air_slash_active = air_active
	weapon.light_active = light_active
	player._cancel_attack()
	player._cancel_air_slash()
	await _wait(0.2)


func _test_enemy_jump_over_swing() -> void:
	await _reset_all()
	var grunt: Node = _enemy("Grunt2")
	_stage_enemy(grunt, Vector3(0.0, 0.05, -1.5), EnemyScript.State.WINDUP, true)
	grunt.state_timer = 0.45
	grunt.attack_cd = 0.0
	player.health = 100.0
	player._invuln_timer = 0.0
	await _wait(0.12)
	await _tap("jump")
	await _wait(0.4)
	_check(player.health == 100.0, "jumping over an enemy swing makes it miss")
	grunt.set_physics_process(false)
	await _reset_all()


func _test_weapon_data_and_swap() -> void:
	await _reset_all()
	_check(player.weapons.size() == 2, "player carries the greatsword and bow")
	for weapon in player.weapons:
		_check(weapon != null, "weapon definition loads")
		if weapon != null:
			_check(weapon.skills != null and weapon.skills.skills.size() == 5, "%s owns five skills" % weapon.display_name)
			for i in range(weapon.skills.skills.size()):
				_check(weapon.skills.skills[i] != null, "%s slot %d is defined" % [weapon.display_name, i + 1])
	_check(InputMap.has_action("swap_weapon"), "swap weapon action is registered")
	var bound_to_backtick := false
	var bound_to_x := false
	for event in InputMap.action_get_events("swap_weapon"):
		if event is InputEventKey:
			if event.physical_keycode == KEY_QUOTELEFT:
				bound_to_backtick = true
			if event.physical_keycode == KEY_X:
				bound_to_x = true
	_check(bound_to_backtick, "swap weapon is bound to the backtick key")
	_check(not bound_to_x, "swap weapon is not bound to X")
	_check(player.get_active_weapon().id == &"greatsword", "player starts on the greatsword")
	_check(player.appearance.sword_pivot.visible and not player.appearance.bow_pivot.visible, "sword visual starts visible")
	var greatsword_skills: WeaponSkillSet = player.weapons[0].skills
	player.skill_set = player.weapons[1].skills
	_check(player.weapons[0].skills == greatsword_skills, "skill-set assignment does not mutate the weapon resource")
	player.skill_set = greatsword_skills

	var target: Node = _enemy("Grunt2")
	_park_all_except([target])
	_stage_enemy(target, Vector3(0.75, 0.05, -10.0))
	player.camera_yaw.rotation.y = 0.0
	await _aim_at_point(target.get_aim_point())
	await _wait(0.1)

	await _tap("attack")
	_check(player.is_attacking(), "greatsword combo starts before the swap")
	await _tap("swap_weapon")
	_check(player.get_active_weapon().id == &"bow", "swap changes the active weapon to the bow")
	_check(not player.is_attacking(), "swap cancels a greatsword windup")
	_check(player.appearance.bow_pivot.visible and not player.appearance.sword_pivot.visible, "bow visual replaces the sword")
	_check(hud.skill_slots[0].name_label.text == "Evasive", "hotbar rebuilds with Evasive")
	_check(hud.skill_slots[1].name_label.text == "Triple", "hotbar rebuilds with Triple")
	_check(hud.skill_slots[2].name_label.text == "Storm", "hotbar rebuilds with Storm")
	_check(hud.skill_slots[3].name_label.text == "Concussive", "hotbar rebuilds with Concussive")
	_check(hud.skill_slots[4].name_label.text == "Charged", "hotbar rebuilds with Charged")

	await _tap("swap_weapon")
	_check(player.get_active_weapon().id == &"greatsword", "swapping back restores the greatsword")
	_check(player.appearance.sword_pivot.visible and not player.appearance.bow_pivot.visible, "sword visual returns")
	_check(hud.skill_slots[0].name_label.text == "Dash", "hotbar restores the greatsword names")
	_check(hud.skill_slots[4].name_label.text == "Charge", "hotbar restores the charged slot")

	# Swap is blocked during active damage frames.
	await _reset_all()
	await _tap("attack")
	await _wait(0.10)
	await _tap("swap_weapon")
	_check(player.get_active_weapon().id == &"greatsword", "swap is blocked during active attack frames")
	await _wait_until_attack_idle()

	# Cooldowns keep running on the unequipped weapon.
	await _reset_all()
	await _select_bow()
	player._skill_cooldowns[0] = 4.0
	await _tap("swap_weapon")
	await _wait(0.25)
	await _tap("swap_weapon")
	_check(player.get_active_weapon().id == &"bow", "cooldown check returns to the bow")
	_check(player._skill_cooldowns[0] < 3.8, "bow cooldown ticks while the sword is equipped")

	# Swapping clears a live bow combo chain.
	await _reset_all()
	await _select_bow()
	target = _enemy("Grunt2")
	_park_all_except([target])
	_stage_enemy(target, Vector3(0.75, 0.05, -10.0))
	await _aim_at_point(target.get_aim_point())
	await _press("attack")
	await _wait(0.25)
	_check(target.health == 70.0, "the combo-reset check lands the first bow light (hp=%.1f)" % target.health)
	await _wait_until_attack_idle()
	await _tap("swap_weapon")
	await _tap("swap_weapon")
	await _aim_at_point(target.get_aim_point())
	await _press("attack")
	await _wait(0.4)
	_check(target.health == 60.0, "swapping resets the bow combo to light 1 (hp=%.1f)" % target.health)
	await _reset_all()


func _test_player_appearance() -> void:
	await _reset_all()
	var appearance_scene: PackedScene = load("res://scenes/player_appearance.tscn")
	_check(appearance_scene != null, "player appearance is a reusable scene")
	var world_appearance = player.get_node_or_null("Visual")
	_check(world_appearance is PlayerAppearance, "world player uses the shared appearance stack")
	if world_appearance == null:
		return
	_check(world_appearance.body_mesh != null, "appearance exposes the body mesh")
	_check(world_appearance.facing_mesh != null, "appearance exposes the facing marker")
	_check(world_appearance.sword_pivot != null, "appearance exposes the sword pivot")
	_check(world_appearance.bow_pivot != null, "appearance exposes the bow pivot")
	_check(
		world_appearance.sword_pivot.get_node_or_null("Sword") != null,
		"appearance owns the sword mesh"
	)

	if appearance_scene == null:
		return
	var standalone = appearance_scene.instantiate()
	add_child(standalone)
	standalone.transform = Transform3D(Basis.IDENTITY, Vector3(3.0, 0.05, 4.0))
	await _wait(0.05)
	_check(standalone is PlayerAppearance, "a second appearance instance is standalone")
	_check(
		standalone.body_mesh != null and standalone.body_mesh.is_visible_in_tree(),
		"standalone appearance renders its body"
	)
	_check(
		standalone.facing_mesh != null and standalone.facing_mesh.is_visible_in_tree(),
		"standalone appearance renders its facing marker"
	)
	_check(standalone.sword_pivot.visible, "standalone appearance starts with the sword")
	_check(
		standalone.body_mesh != world_appearance.body_mesh,
		"standalone appearance does not share nodes with the world player"
	)
	standalone.set_body_color(Color(0.2, 0.8, 0.4))
	_check(
		standalone.get_body_color() == Color(0.2, 0.8, 0.4),
		"appearance applies a body colour"
	)
	var bow_weapon = player.weapons[1]
	standalone.show_weapon(bow_weapon)
	_check(
		standalone.bow_pivot.visible and not standalone.sword_pivot.visible,
		"appearance swaps to the bow visual"
	)
	standalone.show_weapon(player.weapons[0])
	_check(
		standalone.sword_pivot.visible and not standalone.bow_pivot.visible,
		"appearance swaps back to the sword"
	)
	standalone.queue_free()


func _test_arrow_projectile() -> void:
	await _reset_all()
	await _select_bow()
	var grunt: Node = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.75, 0.05, -10.0))
	player.camera_yaw.rotation.y = 0.0
	await _aim_at_point(grunt.get_aim_point())
	await _wait(0.1)

	await _press("attack")
	_check(grunt.health == 80.0, "an arrow at 10 m has not landed immediately (hp=%.1f)" % grunt.health)
	_check(get_tree().get_nodes_in_group("arrows").size() > 0, "the arrow travels as a visible projectile")
	var flying_arrow = get_tree().get_first_node_in_group("arrows")
	var arrow_zone: Node = flying_arrow.get_node_or_null("HitZone")
	_check(arrow_zone != null, "a flying arrow owns a query-only HitZone")
	if arrow_zone != null:
		_check(not arrow_zone.visible, "the arrow's HitZone never draws")
		var shape: Dictionary = arrow_zone.get_shape_description()
		_check(
			int(shape.get("kind", -1)) == HitZone.ShapeKind.PATH,
			"the arrow's HitZone reports its swept path"
		)
	await _wait(0.25)
	_check(grunt.health == 70.0, "a bow light deals 10 after travel time (hp=%.1f)" % grunt.health)

	# Cover stops the arrow even when the target is in the reticle line.
	await _reset_all()
	await _select_bow()
	grunt = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.75, 0.05, -17.0))
	player.global_position = Vector3(0.0, 0.05, -13.0)
	player.camera_yaw.rotation.y = 0.0
	player.velocity = Vector3.ZERO
	await _aim_at_point(grunt.get_aim_point())
	await _wait(0.1)
	await _press("attack")
	await _wait(0.5)
	_check(grunt.health == 80.0, "the arena wall blocks a shot at a target behind it (hp=%.1f)" % grunt.health)

	# A straight shot does not bend toward an off-reticle enemy.
	await _reset_all()
	await _select_bow()
	grunt = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(4.0, 0.05, -10.0))
	player.camera_yaw.rotation.y = 0.0
	player._pitch = 0.0
	player.camera_pitch.rotation.x = 0.0
	await _wait(0.1)
	await _press("attack")
	await _wait(0.5)
	_check(grunt.health == 80.0, "an enemy off the reticle is not hit (hp=%.1f)" % grunt.health)
	await _reset_all()


func _test_bow_combo() -> void:
	await _reset_all()
	await _select_bow()
	var grunt: Node = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.75, 0.05, -10.0))
	player.camera_yaw.rotation.y = 0.0
	await _aim_at_point(grunt.get_aim_point())
	await _wait(0.1)

	await _press("attack")
	await _wait(0.25)
	_check(grunt.health == 70.0, "bow light 1 deals 10 (hp=%.1f)" % grunt.health)
	_check(not grunt.is_stunned(), "bow light 1 does not stun")
	await _press("attack")
	await _wait(0.25)
	_check(grunt.health == 59.0, "bow light 2 deals 11 (hp=%.1f)" % grunt.health)
	_check(not grunt.is_stunned(), "bow light 2 does not stun")
	await _press("attack")
	await _wait(0.9)
	_check(grunt.health == 29.0, "the bow finisher deals 30 and leaves 29 (hp=%.1f)" % grunt.health)
	_check(not grunt.is_stunned(), "the bow finisher does not stun")

	# The heavy arrow stops at the first enemy.
	await _reset_all()
	await _select_bow()
	var front: Node = _enemy("Grunt2")
	var behind: Node = _enemy("Grunt3")
	_park_all_except([front, behind])
	_stage_enemy(front, Vector3(0.75, 0.05, -10.0))
	_stage_enemy(behind, Vector3(0.75, 0.05, -12.0))
	player.camera_yaw.rotation.y = 0.0
	await _aim_at_point(front.get_aim_point())
	await _wait(0.1)
	await _press("attack")
	await _wait(0.25)
	await _press("attack")
	await _wait(0.25)
	await _press("attack")
	await _wait(0.9)
	_check(front.health == 29.0, "the heavy arrow damages the front grunt (hp=%.1f)" % front.health)
	_check(behind.health == 80.0, "the heavy arrow stops before the second enemy (hp=%.1f)" % behind.health)

	# The combo continues in the air, then the landing resets the chain.
	await _reset_all()
	await _select_bow()
	grunt = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.75, 0.05, -10.0))
	var normal_gravity: float = player.gravity
	player.gravity = 0.0
	player.global_position = Vector3(0.0, 12.0, 0.0)
	player.velocity = Vector3.ZERO
	player.camera_yaw.rotation.y = 0.0
	await _wait(0.1)
	await _aim_at_point(grunt.get_aim_point())
	await _press("attack")
	await _wait(0.35)
	_check(grunt.health == 70.0, "the first airborne bow light deals 10 (hp=%.1f)" % grunt.health)
	await _aim_at_point(grunt.get_aim_point())
	await _press("attack")
	await _wait(0.35)
	_check(grunt.health == 59.0, "the second airborne bow light deals 11 (hp=%.1f)" % grunt.health)
	_check(not player.is_on_floor(), "the player is still airborne through two combo shots")

	player.gravity = normal_gravity
	player.velocity.y = -1.0
	for _i in range(180):
		if player.is_on_floor():
			break
		await get_tree().physics_frame
	await _wait_until_attack_idle()
	await _wait(0.3)
	player.camera_yaw.rotation.y = 0.0
	await _aim_at_point(grunt.get_aim_point())
	await _wait(0.05)
	await _press("attack")
	await _wait(0.4)
	_check(grunt.health == 49.0, "landing resets the bow chain to light 1 (hp=%.1f)" % grunt.health)

	# Jumping out of a combo windup preserves the next step.
	await _reset_all()
	await _select_bow()
	grunt = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.75, 0.05, -10.0))
	player.camera_yaw.rotation.y = 0.0
	await _aim_at_point(grunt.get_aim_point())
	await _wait(0.1)
	await _tap("attack")
	await _tap("jump")
	normal_gravity = player.gravity
	player.gravity = 0.0
	player.velocity = Vector3.ZERO
	await _wait(0.75)
	_check(not player.is_on_floor(), "a jump cancels the bow windup and leaves the ground")
	await _aim_at_point(grunt.get_aim_point())
	await _press("attack")
	await _wait(0.4)
	_check(grunt.health == 69.0, "jumping mid-chain preserves the next bow step (hp=%.1f)" % grunt.health)
	player.gravity = normal_gravity
	await _reset_all()


func _test_evasive_shot() -> void:
	await _reset_all()
	await _select_bow()
	var grunt: Node = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.75, 0.05, -10.0))
	player.camera_yaw.rotation.y = 0.0
	await _aim_at_point(grunt.get_aim_point())
	var start: Vector3 = player.global_position

	await _press("skill_1")
	await _wait(0.15)
	_check(grunt.health == 52.0, "evasive shot deals 28 (hp=%.1f)" % grunt.health)
	_check(grunt.is_stunned(), "evasive shot stuns for 0.4 s")
	_check(player.global_position.z > start.z + 4.0, "evasive shot hops backwards about 4.5 m (z=%.2f)" % player.global_position.z)
	_check(player._skill_cooldowns[0] > 3.5, "evasive shot starts its 4 s cooldown on press")
	_check(hud.skill_slots[0].cooldown_label.visible, "evasive shot cooldown is shown in slot 1")
	await _wait(0.2)
	var hop_distance := Vector2(player.global_position.x - start.x, player.global_position.z - start.z).length()
	_check(hop_distance > 4.2 and hop_distance < 4.8, "evasive hop ends about 4.5 m away (%.2f)" % hop_distance)

	var health_before: float = grunt.health
	await _press("skill_1")
	await _wait(0.2)
	_check(grunt.health == health_before, "evasive shot is blocked by its cooldown")

	# No invulnerability frames during the committed hop.
	await _reset_all()
	await _select_bow()
	player.health = 100.0
	player._invuln_timer = 0.0
	await _press("skill_1")
	player.take_damage(10.0, Vector3.ZERO)
	_check(player.health == 90.0, "damage lands during the evasive hop (hp=%.1f)" % player.health)

	# The hop is horizontal in midair as well.
	await _reset_all()
	await _select_bow()
	var normal_gravity: float = player.gravity
	player.gravity = 0.0
	player.global_position = Vector3(0.0, 8.0, 0.0)
	player.velocity = Vector3.ZERO
	await _wait(0.1)
	start = player.global_position
	await _press("skill_1")
	await _wait(0.3)
	_check(
		Vector2(player.global_position.x - start.x, player.global_position.z - start.z).length() > 4.2,
		"evasive shot displaces horizontally in midair (z=%.2f)" % player.global_position.z
	)
	_check(
		absf(player.global_position.y - start.y) < 0.5,
		"the midair hop does not add vertical movement (dy=%.2f)" % (player.global_position.y - start.y)
	)
	player.gravity = normal_gravity
	await _reset_all()


func _test_triple_volley() -> void:
	await _reset_all()
	await _select_bow()
	var grunt: Node = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.75, 0.05, -10.0))
	player.camera_yaw.rotation.y = 0.0
	await _aim_at_point(grunt.get_aim_point())

	await _press("skill_2")
	_check(grunt.health == 80.0, "triple volley does not deal damage before travel time (hp=%.1f)" % grunt.health)
	await _wait(0.1)
	_check(grunt.health == 64.0, "the first volley arrow deals 16 (hp=%.1f)" % grunt.health)
	await _wait(0.5)
	_check(grunt.health == 32.0, "three volley arrows deal 48 total (hp=%.1f)" % grunt.health)
	_check(not grunt.is_stunned(), "triple volley arrows do not stun")
	_check(player._skill_cooldowns[1] > 4.0, "triple volley starts its 5 s cooldown on press")
	_check(hud.skill_slots[1].cooldown_label.visible, "triple volley cooldown is shown in slot 2")

	var health_before: float = grunt.health
	await _press("skill_2")
	await _wait(0.3)
	_check(grunt.health == health_before, "triple volley is blocked by its cooldown")

	# Each burst arrow re-aims at the live reticle when it fires.
	await _reset_all()
	await _select_bow()
	var live_target: Node = _enemy("Grunt2")
	_park_all_except([live_target])
	_stage_enemy(live_target, Vector3(0.75, 0.05, -10.0))
	await _aim_at_point(live_target.get_aim_point())
	Input.action_press("skill_2")
	await _wait(0.02)
	Input.action_release("skill_2")
	player.camera_yaw.rotation.y = 0.8
	player._pitch = 0.25
	player.camera_pitch.rotation.x = 0.25
	await _wait(0.8)
	_check(live_target.health == 64.0, "later burst arrows follow the live reticle instead of locking the first aim (hp=%.1f)" % live_target.health)
	await _reset_all()


func _test_arrow_storm() -> void:
	await _reset_all()
	await _select_bow()
	var ground := Vector3(0.75, 0.05, -8.0)
	await _aim_at_point(ground)
	await _tap("skill_3")
	_check(player.is_storm_aiming(), "pressing 3 enters arrow-storm aiming")
	_check(hud.aim_prompt.visible, "the HUD shows the storm aiming prompt")
	_check(player._storm_marker != null and player._storm_marker.visible, "the storm marker is visible")
	_check(player._storm_target_valid, "the marker found a floor point")

	var before_move: Vector3 = player.global_position
	Input.action_press("move_forward")
	await _wait(0.25)
	Input.action_release("move_forward")
	_check(player.global_position.distance_to(before_move) > 0.5, "the player can walk while aiming the storm")

	await _tap("ui_cancel")
	_check(not player.is_storm_aiming(), "Esc cancels storm aiming")
	_check(player._skill_cooldowns[2] == 0.0, "canceling storm aiming spends no cooldown")
	_check(get_tree().get_nodes_in_group("arrow_storms").is_empty(), "canceling storm aiming creates no zone")

	await _tap("skill_3")
	_check(player.is_storm_aiming(), "storm aiming can re-enter")
	await _tap("skill_3")
	_check(not player.is_storm_aiming(), "pressing 3 again cancels storm aiming")
	_check(player._skill_cooldowns[2] == 0.0, "the second cancel also spends no cooldown")

	# Storm aiming can interrupt a cancelable skill and return to normal.
	await _reset_all()
	await _select_bow()
	await _aim_at_point(Vector3(0.75, 0.05, -8.0))
	await _tap("skill_5")
	await _wait(0.1)
	await _tap("skill_3")
	_check(player.get_active_skill_slot() == -1, "storm aiming cancels a cancelable skill")
	_check(player.is_storm_aiming(), "storm aiming starts from the canceled skill")
	await _tap("ui_cancel")
	await _reset_all()

	# Placement, first tick, and full ten-tick duration.
	await _reset_all()
	await _select_bow()
	# The brute survives all ten doubled ticks so the full storm can be measured.
	var near: Node = _enemy("Brute")
	var far: Node = _enemy("Grunt3")
	_park_all_except([near, far])
	_stage_enemy(near, ground)
	_stage_enemy(far, Vector3(0.75, 0.05, -14.0))
	await _aim_at_point(ground)
	await _tap("skill_3")
	_check(player.is_storm_aiming(), "storm aiming is active before placement")
	await _tap("attack")
	_check(not player.is_storm_aiming(), "LMB confirms the storm placement")
	_check(not hud.aim_prompt.visible, "the aiming prompt hides after placement")
	_check(get_tree().get_nodes_in_group("arrow_storms").size() == 1, "placement creates one world-owned zone")
	_check(player._skill_cooldowns[2] > 13.0, "storm cooldown starts on placement (%.1f)" % player._skill_cooldowns[2])
	var storm = get_tree().get_first_node_in_group("arrow_storms")
	var storm_zone: Node = storm.get_node_or_null("HitZone")
	_check(storm_zone != null, "the storm owns a HitZone child")
	if storm_zone != null:
		_check(storm_zone.visible, "the storm draws its own volume")
		var shape: Dictionary = storm_zone.get_shape_description()
		_check(
			int(shape.get("kind", -1)) == HitZone.ShapeKind.CYLINDER,
			"the storm reports a cylinder shape"
		)
		_check(
			is_equal_approx(float(shape.get("radius", 0.0)), 5.0),
			"the storm cylinder keeps its 5 m radius"
		)
		_check(
			is_equal_approx(float(shape.get("height_band", 0.0)), 1.5),
			"the storm cylinder keeps its 1.5 m height band"
		)
	await _wait(0.15)
	_check(near.health == 306.0, "the first storm tick deals 14 (hp=%.1f)" % near.health)
	_check(get_tree().get_nodes_in_group("storm_arrows").size() > 0, "cosmetic falling arrows appear")

	var storm_move_start: Vector3 = player.global_position
	Input.action_press("move_forward")
	await _wait(0.2)
	Input.action_release("move_forward")
	_check(player.global_position.distance_to(storm_move_start) > 0.4, "the player can move during the storm")
	var arrows_before: int = get_tree().get_nodes_in_group("arrows").size()
	player._pitch = 0.4
	player.camera_pitch.rotation.x = 0.4
	await _press("attack")
	_check(get_tree().get_nodes_in_group("arrows").size() > arrows_before, "the player can fire during the storm")
	await _wait_until_attack_idle()

	# The zone keeps working through a weapon swap.
	await _tap("swap_weapon")
	_check(player.get_active_weapon().id == &"greatsword", "weapon swap succeeds during the storm")
	_check(get_tree().get_nodes_in_group("arrow_storms").size() == 1, "the storm persists after a weapon swap")
	await _wait(0.4)
	_check(near.health < 306.0, "the storm keeps ticking after the swap (hp=%.1f)" % near.health)
	await _tap("swap_weapon")

	await _wait(4.9)
	_check(near.health == 180.0, "all ten storm ticks deal 140 (hp=%.1f)" % near.health)
	_check(far.health == 80.0, "an enemy six metres away is outside the storm (hp=%.1f)" % far.health)
	_check(get_tree().get_nodes_in_group("arrow_storms").is_empty(), "the storm frees itself after five seconds")

	# Out-of-range placement is rejected without a cooldown.
	await _reset_all()
	await _select_bow()
	player.global_position = Vector3(-14.0, 0.05, -14.0)
	player.velocity = Vector3.ZERO
	await _wait(0.1)
	await _aim_at_point(Vector3(14.0, 0.05, 14.0))
	await _tap("skill_3")
	_check(player.is_storm_aiming(), "aiming can start with no in-range floor")
	_check(not player._storm_target_valid, "a target beyond 30 m is rejected")
	_check(not hud.aim_prompt.visible, "the aiming prompt hides when the marker has no floor")
	await _tap("attack")
	_check(player.is_storm_aiming(), "LMB does nothing when the storm target is invalid")
	_check(get_tree().get_nodes_in_group("arrow_storms").is_empty(), "the rejected placement creates no zone")
	_check(player._skill_cooldowns[2] == 0.0, "the rejected placement spends no cooldown")
	await _tap("skill_3")
	await _reset_all()


func _test_concussive_shot() -> void:
	await _reset_all()
	await _select_bow()
	var grunt: Node = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.75, 0.05, -10.0), EnemyScript.State.IDLE, true)
	grunt.aggro_radius = 0.0
	await _aim_at_point(grunt.get_aim_point())

	await _press("skill_4")
	await _wait(0.2)
	_check(grunt.health == 40.0, "concussive shot deals 40 (hp=%.1f)" % grunt.health)
	_check(grunt.is_stunned(), "concussive shot stuns the grunt")
	_check(grunt.global_position.z < -10.5, "concussive shot displaces the grunt along the shot (z=%.2f)" % grunt.global_position.z)
	_check(player._skill_cooldowns[3] > 5.0, "concussive shot starts its 6 s cooldown on press")
	_check(hud.skill_slots[3].cooldown_label.visible, "concussive cooldown is shown in slot 4")
	var concussive_before: float = grunt.health
	await _press("skill_4")
	await _wait(0.3)
	_check(grunt.health == concussive_before, "concussive shot is blocked by its cooldown")
	grunt.set_physics_process(false)
	grunt.aggro_radius = 10.0

	# The brute takes the damage and stun but is never displaced.
	await _reset_all()
	await _select_bow()
	var brute: Node = _enemy("Brute")
	_park_all_except([brute])
	_stage_enemy(brute, Vector3(0.75, 0.05, -10.0), EnemyScript.State.IDLE, true)
	brute.aggro_radius = 0.0
	var brute_start: Vector3 = brute.global_position
	await _aim_at_point(brute.get_aim_point())
	await _press("skill_4")
	await _wait(0.4)
	_check(brute.health == 280.0, "concussive shot damages the brute for 40 (hp=%.1f)" % brute.health)
	_check(brute.is_stunned(), "concussive shot stuns the brute")
	_check(brute.global_position.distance_to(brute_start) < 0.05, "the brute is never displaced")
	brute.set_physics_process(false)
	brute.aggro_radius = 10.0

	# The arrow stops at the first enemy.
	await _reset_all()
	await _select_bow()
	var front: Node = _enemy("Grunt2")
	var behind: Node = _enemy("Grunt3")
	_park_all_except([front, behind])
	_stage_enemy(front, Vector3(0.75, 0.05, -10.0))
	_stage_enemy(behind, Vector3(0.75, 0.05, -12.0))
	await _aim_at_point(front.get_aim_point())
	await _press("skill_4")
	await _wait(0.4)
	_check(front.health == 40.0, "concussive shot hits the first grunt (hp=%.1f)" % front.health)
	_check(behind.health == 80.0, "concussive shot stops before the second grunt (hp=%.1f)" % behind.health)
	await _reset_all()


func _test_charged_shot() -> void:
	await _reset_all()
	await _select_bow()
	# The brute survives the doubled 120 hit and shows the stun; the grunt behind
	# it proves the arrow still pierces.
	var front: Node = _enemy("Brute")
	var behind: Node = _enemy("Grunt3")
	_park_all_except([front, behind])
	_stage_enemy(front, Vector3(0.75, 0.05, -10.0))
	_stage_enemy(behind, Vector3(0.75, 0.05, -12.0))
	await _aim_at_point(front.get_aim_point())

	await _press("skill_5")
	await _wait(0.35)
	_check(front.health == 320.0, "charged shot deals no damage during the charge (hp=%.1f)" % front.health)
	_check(player._skill_cooldowns[4] > 4.0, "charged shot cooldown runs during the charge")
	await _wait(0.9)
	_check(front.health == 200.0, "the charged arrow hits the first brute for 120 (hp=%.1f)" % front.health)
	_check(
		not is_instance_valid(behind) or behind.health == 0.0,
		"the charged arrow pierces through and kills the second target"
	)
	_check(front.is_stunned(), "the charged arrow stuns the surviving target")
	_check(hud.skill_slots[4].cooldown_label.visible, "charged cooldown is shown in slot 5")
	await _press("skill_5")
	await _wait(0.3)
	_check(front.health == 200.0, "charged shot is blocked by its cooldown")

	# A covered target in the line takes nothing.
	await _reset_all()
	await _select_bow()
	var covered: Node = _enemy("Grunt2")
	_park_all_except([covered])
	_stage_enemy(covered, Vector3(0.75, 0.05, -17.0))
	player.global_position = Vector3(0.0, 0.05, -13.0)
	player.velocity = Vector3.ZERO
	await _wait(0.1)
	await _aim_at_point(covered.get_aim_point())
	await _press("skill_5")
	await _wait(1.2)
	_check(covered.health == 80.0, "world geometry stops the charged arrow (hp=%.1f)" % covered.health)

	# Aim can move during the charge and the final direction follows it.
	await _reset_all()
	await _select_bow()
	var left: Node = _enemy("Brute")
	var right: Node = _enemy("Grunt1")
	_park_all_except([left, right])
	_stage_enemy(left, Vector3(-2.25, 0.05, -10.0))
	_stage_enemy(right, Vector3(3.75, 0.05, -10.0))
	await _aim_at_point(right.get_aim_point())
	await _tap("skill_5")
	await _wait(0.15)
	await _aim_at_point(left.get_aim_point())
	await _wait(1.0)
	_check(left.health == 200.0, "the charged arrow follows the aim at fire time (hp=%.1f)" % left.health)
	_check(right.health == 80.0, "the charged arrow misses what the final aim left behind (hp=%.1f)" % right.health)
	await _reset_all()


func _test_bow_feedback() -> void:
	await _reset_all()
	await _select_bow()
	var kinds: Array[String] = []
	var capture := func(kind: String) -> void:
		kinds.append(kind)
	player.hit_landed.connect(capture)

	var grunt: Node = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.75, 0.05, -10.0))
	await _aim_at_point(grunt.get_aim_point())
	await _press("attack")
	await _wait(0.3)
	_check(kinds.has("arrow"), "combo arrows emit the arrow hit kind")

	kinds.clear()
	await _reset_all()
	await _select_bow()
	grunt = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.75, 0.05, -10.0))
	await _aim_at_point(grunt.get_aim_point())
	await _press("skill_2")
	await _wait(0.7)
	_check(kinds.has("burst"), "triple volley emits the burst hit kind")

	kinds.clear()
	await _reset_all()
	await _select_bow()
	grunt = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.75, 0.05, -10.0))
	await _aim_at_point(grunt.get_aim_point())
	await _press("skill_4")
	await _wait(0.4)
	_check(kinds.has("knockback"), "concussive shot emits the knockback hit kind")

	kinds.clear()
	await _reset_all()
	await _select_bow()
	# Use the brute so the doubled charged hit does not remove the grunt that
	# the following weakness and storm checks reuse.
	var charged_target: Node = _enemy("Brute")
	_park_all_except([charged_target])
	_stage_enemy(charged_target, Vector3(0.75, 0.05, -10.0))
	await _aim_at_point(charged_target.get_aim_point())
	await _press("skill_5")
	await _wait(1.3)
	_check(kinds.has("charged"), "charged shot emits the charged hit kind")

	# Weakness doubles arrow damage like every other source.
	await _reset_all()
	await _select_bow()
	grunt = _enemy("Grunt2")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.75, 0.05, -10.0))
	grunt.apply_weakness(5.0)
	await _aim_at_point(grunt.get_aim_point())
	await _press("attack")
	await _wait(0.4)
	_check(grunt.health == 60.0, "weakness doubles a bow light to 20 (hp=%.1f)" % grunt.health)

	# Storm ticks do not emit camera-rattling player hitstop.
	kinds.clear()
	await _reset_all()
	await _select_bow()
	grunt = _enemy("Grunt2")
	_park_all_except([grunt])
	var ground := Vector3(0.75, 0.05, -8.0)
	_stage_enemy(grunt, ground)
	await _aim_at_point(ground)
	await _tap("skill_3")
	await _tap("attack")
	await _wait(0.6)
	_check(kinds.has("storm"), "storm ticks emit the storm hit kind")
	_check(is_equal_approx(Engine.time_scale, 1.0), "storm ticks do not slow the game")

	player.hit_landed.disconnect(capture)
	await _reset_all()


func _test_vertical_arena_spawns() -> void:
	_check(player.global_position.y < 0.3, "player starts at outer-ring height")
	_check(player.global_position.z > 17.0, "player starts on the south outer ring")
	_check(get_tree().get_nodes_in_group("enemies").size() == 7, "vertical arena holds seven enemies")
	_check(arena.enemies_alive == 7, "arena tracks all seven enemies")
	_check_hit_zone_nodes()

	var grunt1: Node = _enemy("Grunt1")
	var grunt2: Node = _enemy("Grunt2")
	_check(grunt1.global_position.y < 0.3 and grunt2.global_position.y < 0.3, "two grunts hold the outer ring")
	var middle := [_enemy("Grunt3"), _enemy("Grunt4"), _enemy("Grunt5")]
	for grunt in middle:
		_check(absf(grunt.global_position.y - 2.2) < 0.3, "%s holds the middle ring" % grunt.name)
	_check(absf(_enemy("Grunt6").global_position.y - 4.5) < 0.3, "one grunt holds the inner ring")
	_check(absf(_enemy("Brute").global_position.y - 7.0) < 0.3, "the brute holds the central tower")


func _test_camera_tiers() -> void:
	await _teleport_player(Vector3(0.0, 7.05, 3.0), 0.0)
	await _wait(0.15)
	_check(player.camera.global_position.y > 6.5, "camera stays above the tower")
	_check(player.spring_arm.get_hit_length() > 2.0, "camera spring arm stays clear on the tower")
	await _teleport_player(Vector3(0.0, 0.05, 22.5), 0.0)
	await _wait(0.15)
	_check(player.camera.global_position.y > 1.0, "camera stays above the outer ring")


func _test_navmesh() -> void:
	var region: NavigationRegion3D = arena.get_node("Navigation")
	var navmesh: NavigationMesh = region.navigation_mesh
	_check(navmesh != null and navmesh.get_polygon_count() > 0, "runtime navmesh baked from the arena")

	var map: RID = arena.get_world_3d().navigation_map
	for _i in range(30):
		if NavigationServer3D.map_get_iteration_id(map) > 0:
			break
		await get_tree().physics_frame
	var path := NavigationServer3D.map_get_path(map, Vector3(0.0, 0.1, -22.0), Vector3(0.0, 7.1, -2.0), true)
	_check(path.size() > 3, "navmesh path crosses the tiers (points=%d)" % path.size())
	if not path.is_empty():
		var end: Vector3 = path[path.size() - 1]
		_check(end.y > 6.5, "navmesh path ends on the tower (y=%.2f)" % end.y)
		_check(Vector2(end.x, end.z + 2.0).length() < 1.5, "navmesh path reaches the tower target")

	var middle_path := NavigationServer3D.map_get_path(
		map, Vector3(0.0, 2.3, -14.0), Vector3(0.0, 2.3, 14.0), true
	)
	var middle_ring_ok := not middle_path.is_empty()
	for p in middle_path:
		if p.y < 2.0:
			middle_ring_ok = false
	_check(middle_ring_ok, "navmesh keeps the middle ring walkable end to end")

	var inner_path := NavigationServer3D.map_get_path(
		map, Vector3(0.0, 4.6, -9.0), Vector3(0.0, 4.6, 9.0), true
	)
	var inner_ring_ok := not inner_path.is_empty()
	for p in inner_path:
		if p.y < 4.0:
			inner_ring_ok = false
	_check(inner_ring_ok, "navmesh keeps the inner ring walkable end to end")


func _test_stairs() -> void:
	var routes: Array = []
	for i in range(4):
		routes.append([float(i) * 90.0, 0.0, 22.0, 1.2])
		routes.append([float(i) * 90.0 + 45.0, 2.2, 15.5, 3.2])
		routes.append([float(i) * 90.0, 4.5, 10.5, 5.5])

	for route in routes:
		var yaw: float = deg_to_rad(route[0])
		var outward := Vector3(sin(yaw), 0.0, -cos(yaw))
		var start: Vector3 = outward * float(route[2]) + Vector3(0.0, float(route[1]) + 0.05, 0.0)
		var face := atan2(sin(yaw), -cos(yaw))
		await _teleport_player(start, face)
		Input.action_press("move_forward")
		await _wait(1.3)
		Input.action_release("move_forward")
		await _wait(0.1)
		_check(
			player.global_position.y > float(route[3]),
			"stair at %.0f degrees climbs to y=%.2f" % [route[0], player.global_position.y]
		)


func _test_double_jump_tier_climb() -> void:
	await _teleport_player(Vector3(0.0, 2.25, -13.0), PI)
	Input.action_press("move_forward")
	await _wait(0.1)
	await _tap("jump")
	await _wait(0.38)
	await _tap("jump")
	await _wait(0.9)
	Input.action_release("move_forward")
	_check(player.global_position.y > 4.4, "double jump climbs from the middle ring to the inner ring")
	_check(player.global_position.z > -11.0, "double jump lands past the inner tier edge")
	await _wait(0.2)


func _test_enemy_chase_across_tiers() -> void:
	var grunt: Node = _enemy("Grunt1")
	_stage_enemy(grunt, Vector3(0.0, 0.05, -22.0), EnemyScript.State.CHASE, true)
	player.global_position = Vector3(0.0, 2.25, -13.0)
	player.velocity = Vector3.ZERO
	await _wait(0.1)
	grunt.set_physics_process(true)
	await _wait(2.6)
	_check(grunt.global_position.y > 2.0, "enemy climbs the stair chasing across tiers (y=%.2f)" % grunt.global_position.y)
	_check(grunt.global_position.z > -17.0, "enemy reaches the middle ring (z=%.2f)" % grunt.global_position.z)
	grunt.set_physics_process(false)


func _test_awareness_aggro() -> void:
	var grunt: Node = _enemy("Grunt1")
	_stage_enemy(grunt, Vector3(21.5, 0.05, 0.0), EnemyScript.State.IDLE, true)
	player.global_position = Vector3(21.5, 0.05, 11.0)
	player.velocity = Vector3.ZERO
	await _wait(0.35)
	_check(not grunt.is_aggroed(), "enemy stays idle at 11 m")

	player.global_position = Vector3(21.5, 0.05, 9.0)
	await _wait(0.35)
	_check(grunt.is_aggroed(), "enemy aggros within 10 m with line of sight")
	grunt.set_physics_process(false)


func _test_damage_provokes() -> void:
	var grunt: Node = _enemy("Grunt1")
	var witness: Node = _enemy("Grunt2")
	_park_all_except([grunt, witness])
	grunt.set_physics_process(false)
	witness.set_physics_process(false)
	grunt.give_up_time = 3.0

	# 1. A hit from beyond the 10 m aggro radius and without line of sight
	# provokes the idle enemy immediately.
	_stage_enemy(grunt, Vector3(12.0, 0.05, 13.0), EnemyScript.State.IDLE, true)
	grunt._provoked = false
	grunt._lost_sight_time = 0.0
	_stage_enemy(witness, Vector3(12.0, 0.05, 14.5), EnemyScript.State.IDLE, true)
	witness._provoked = false
	witness._lost_sight_time = 0.0
	player.global_position = Vector3(12.0, 0.05, 23.5)
	player.velocity = Vector3.ZERO
	await _wait(0.25)
	_check(
		grunt.global_position.distance_to(player.global_position) > grunt.aggro_radius,
		"provocation setup keeps the enemy beyond its 10 m aggro radius"
	)
	_check(not grunt._has_line_of_sight(), "provocation setup breaks line of sight")
	_check(not grunt.is_aggroed() and grunt.is_idle(), "the unhit enemy stays idle")
	_check(not witness.is_aggroed() and not witness._provoked, "the witness enemy starts unprovoked")
	grunt.apply_hit(1.0, 0.0, Vector3.ZERO, "light")
	_check(grunt._provoked, "a hit provokes the damaged enemy")
	_check(grunt.state == EnemyScript.State.CHASE, "a hit from beyond aggro range enters CHASE immediately")
	_check(grunt.target == player, "the provoked enemy targets the player")
	_check(not witness.is_aggroed() and not witness._provoked, "only the hit enemy is provoked")
	grunt.set_physics_process(false)
	witness.set_physics_process(false)
	_park_all_except([grunt])

	# 2. A provoked enemy keeps chasing while it can see the player, no matter
	# how far the chase has been pulled from its post. It is hit without sight,
	# then sight is restored outside the old 15 m post radius.
	# A zero move speed keeps the enemy at its post so the sight line is stable.
	_stage_enemy(grunt, Vector3(12.0, 0.05, 17.5), EnemyScript.State.IDLE, true, 0.0)
	grunt._provoked = false
	grunt._lost_sight_time = 0.0
	player.global_position = Vector3(12.0, 0.05, 22.5)
	player.velocity = Vector3.ZERO
	await _wait(0.15)
	_check(not grunt._has_line_of_sight(), "long-chase setup starts without line of sight")
	grunt.apply_hit(1.0, 0.0, Vector3.ZERO, "light")
	player.global_position = Vector3(-11.0, 0.05, 22.5)
	await _wait(0.6)
	_check(grunt._has_line_of_sight(), "line of sight is restored")
	_check(
		grunt.get_post_position().distance_to(player.global_position) > 15.0,
		"the player is beyond the old 15 m post radius"
	)
	_check(grunt.is_aggroed(), "an engaged enemy keeps chasing beyond the old post radius")
	grunt.set_physics_process(false)

	# 3. Hits refresh the give-up clock while line of sight is broken. The
	# shortened timer keeps the suite fast; the refresh itself is the unit
	# under test. The enemy starts away from its post, and a zero move speed
	# keeps it behind the pillar instead of walking back into sight.
	_stage_enemy(grunt, Vector3(12.0, 0.05, 18.8), EnemyScript.State.IDLE, true, 0.0)
	grunt.set_post(Vector3(12.0, 0.05, 13.0))
	grunt._provoked = false
	grunt._lost_sight_time = 0.0
	grunt.give_up_time = 1.0
	player.global_position = Vector3(12.0, 0.05, 22.5)
	player.velocity = Vector3.ZERO
	await _wait(0.15)
	_check(not grunt._has_line_of_sight(), "give-up setup breaks line of sight")
	grunt.apply_hit(1.0, 0.0, Vector3.ZERO, "light")
	_check(grunt.is_aggroed() and grunt._provoked, "the chase starts before the give-up test")
	await _wait(0.6)
	grunt.apply_hit(1.0, 0.0, Vector3.ZERO, "light")
	_check(grunt._lost_sight_time < 0.1, "a later hit resets the give-up clock")
	await _wait(0.6)
	_check(
		grunt.is_aggroed() and grunt._provoked,
		"the enemy stays aggroed past give_up_time because the later hit refreshed it"
	)

	# 4. Without another hit it gives up, returns to its original post, and
	# resumes normal awareness.
	await _wait(0.65)
	_check(not grunt.is_aggroed(), "the provoked enemy gives up after give_up_time without sight")
	_check(not grunt._provoked, "giving up clears the provocation")
	grunt.move_speed = 3.6
	await _wait(2.5)
	_check(grunt.is_idle(), "the provoked enemy idles after returning")
	_check(
		grunt.global_position.distance_to(grunt.get_post_position()) < 1.2,
		"the provoked enemy returns to its original post"
	)
	_check(not grunt._provoked, "provocation stays cleared at the post")

	player.global_position = Vector3(14.0, 0.05, 12.5)
	await _wait(0.4)
	_check(grunt.is_aggroed(), "normal line-of-sight aggro works after returning")
	_check(not grunt._provoked, "normal aggro does not set provocation")
	grunt.set_physics_process(false)

	# 5. A hit while RETURNing re-enters the chase.
	_stage_enemy(grunt, Vector3(21.5, 0.05, 5.0), EnemyScript.State.RETURN, true)
	grunt.set_post(Vector3(21.5, 0.05, 0.0))
	grunt._provoked = false
	grunt._lost_sight_time = 0.0
	grunt.give_up_time = 3.0
	player.global_position = Vector3(21.5, 0.05, 16.5)
	player.velocity = Vector3.ZERO
	_check(grunt.is_returning(), "the enemy starts in RETURN")
	grunt.apply_hit(1.0, 0.0, Vector3.ZERO, "light")
	_check(grunt.state == EnemyScript.State.CHASE, "a hit while RETURNing re-enters CHASE")
	_check(grunt._provoked, "a hit while RETURNing sets provocation")
	grunt.set_physics_process(false)

	# 6. Provoking must not reset an in-progress attack or stun.
	_stage_enemy(grunt, Vector3(21.5, 0.05, 0.0), EnemyScript.State.WINDUP, false)
	grunt.state_timer = 0.4
	grunt._provoked = false
	grunt._lost_sight_time = 0.0
	grunt.apply_hit(1.0, 0.0, Vector3.ZERO, "light")
	_check(grunt.state == EnemyScript.State.WINDUP, "provoking does not cancel WINDUP")
	_check(grunt.state_timer > 0.3, "provoking leaves the WINDUP timer alone")
	_check(grunt._provoked, "a hit during WINDUP still provokes")

	_stage_enemy(grunt, Vector3(21.5, 0.05, 0.0), EnemyScript.State.STUN, false)
	grunt.state_timer = 0.8
	grunt._provoked = false
	grunt._lost_sight_time = 0.0
	grunt.apply_hit(1.0, 0.0, Vector3.ZERO, "light")
	_check(grunt.state == EnemyScript.State.STUN, "provoking does not cancel STUN")
	_check(grunt._provoked, "a hit during STUN still provokes")

	grunt.give_up_time = 3.0
	grunt._provoked = false
	grunt._lost_sight_time = 0.0


func _test_awareness_los_give_up() -> void:
	var grunt: Node = _enemy("Grunt1")
	_stage_enemy(grunt, Vector3(12.0, 0.05, 17.5), EnemyScript.State.IDLE, true, 0.0)
	player.global_position = Vector3(9.0, 0.05, 17.5)
	player.velocity = Vector3.ZERO
	await _wait(0.35)
	_check(grunt.is_aggroed(), "enemy aggros with clear line of sight")

	player.global_position = Vector3(12.0, 0.05, 22.5)
	await _wait(3.4)
	_check(not grunt.is_aggroed(), "enemy gives up after three seconds without line of sight")
	_check(grunt.is_idle(), "enemy returns to idle after giving up")

	grunt.move_speed = 3.6
	grunt.set_physics_process(false)


func _test_awareness_no_leash() -> void:
	var grunt: Node = _enemy("Grunt1")
	_stage_enemy(grunt, Vector3(21.5, 0.05, 0.0), EnemyScript.State.IDLE, true)
	player.global_position = Vector3(21.5, 0.05, 9.0)
	player.velocity = Vector3.ZERO
	await _wait(0.3)
	_check(grunt.is_aggroed(), "enemy aggros before the no-leash test")

	# Keep line of sight while moving the player far past the old post radius.
	player.global_position = Vector3(21.5, 0.05, 16.5)
	await _wait(0.6)
	_check(grunt._has_line_of_sight(), "line of sight holds beyond the old post radius")
	_check(grunt.is_aggroed(), "enemy keeps chasing past the old 15 m post radius")
	_check(
		grunt.get_post_position().distance_to(player.global_position) > 15.0,
		"the chase has left the old post radius"
	)

	# With sight broken, it holds aggro until give_up_time then disengages.
	_stage_enemy(grunt, Vector3(12.0, 0.05, 17.5), EnemyScript.State.CHASE, true, 0.0)
	grunt.set_post(grunt.global_position)
	grunt._lost_sight_time = 0.0
	player.global_position = Vector3(12.0, 0.05, 22.5)
	await _wait(0.15)
	_check(not grunt._has_line_of_sight(), "cover breaks line of sight")
	await _wait(2.5)
	_check(
		grunt.is_aggroed(),
		"enemy is still chasing before three seconds without line of sight"
	)
	await _wait(0.7)
	_check(
		not grunt.is_aggroed(),
		"enemy disengages only after three seconds without line of sight"
	)
	_check(grunt.is_idle(), "enemy returns to idle after losing sight")

	grunt.move_speed = 3.6
	grunt.set_physics_process(false)


func _test_vertical_return_to_post() -> void:
	var grunt: Node = _enemy("Grunt1")
	_stage_enemy(grunt, Vector3(0.0, 2.25, -14.0), EnemyScript.State.RETURN, true)
	grunt.set_post(Vector3(0.0, 0.05, -22.0))
	player.global_position = Vector3(21.5, 0.05, 22.0)
	player.velocity = Vector3.ZERO
	await _wait(4.0)
	_check(grunt.global_position.y < 0.5, "returning enemy descends to the outer-ring post")
	_check(
		grunt.global_position.distance_to(grunt.get_post_position()) < 1.2,
		"returning enemy reaches its post across tiers"
	)
	_check(grunt.is_idle(), "returning enemy idles at the vertical post")
	grunt.set_physics_process(false)


func _test_attack_cover() -> void:
	var grunt: Node = _enemy("Grunt2")
	_stage_enemy(grunt, Vector3(12.0, 0.05, 21.1))
	await _teleport_player(Vector3(12.0, 0.05, 18.9), PI)
	_aim_at(grunt)
	await _wait(0.05)
	await _press("attack")
	await _wait(0.4)
	_check(grunt.health == 80.0, "a pillar blocks the ground light")

	player._cancel_attack()
	player._combo_grace = 0.0
	player._attack_index = 0
	await _teleport_player(Vector3(10.5, 0.05, 21.1), -PI * 0.5)
	_aim_at(grunt)
	await _wait(0.05)
	await _press("attack")
	await _wait(0.4)
	_check(grunt.health == 68.0, "the same light hits with clear line of sight (hp=%.1f)" % grunt.health)


func _test_dash_carry_wall_block() -> void:
	var grunt: Node = _enemy("Grunt1")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(9.5, 0.05, 20.0), EnemyScript.State.CHASE, true)
	await _teleport_player(Vector3(8.5, 0.05, 20.0), -PI * 0.5)
	player._skill_cooldowns[0] = 0.0
	await _wait(0.1)

	await _press("skill_1")
	await _wait(0.7)

	_check(player.global_position.x < 12.0, "the pillar blocks the dash (x=%.2f)" % player.global_position.x)
	_check(grunt.is_stunned(), "the blocked dash releases the grunt stunned")
	_check(not player.is_carrying_enemies(), "the blocked dash clears the carried list")
	_check(grunt.global_position.x < 12.0, "carried grunt is not ejected through the pillar (x=%.2f)" % grunt.global_position.x)


func _test_dash_carry_tier_edge() -> void:
	var grunt: Node = _enemy("Grunt1")
	_park_all_except([grunt])
	_stage_enemy(grunt, Vector3(0.0, 2.25, -15.5), EnemyScript.State.IDLE, false)
	await _teleport_player(Vector3(0.0, 2.25, -14.0), 0.0)
	player._skill_cooldowns[0] = 0.0
	await _wait(0.1)

	Input.action_press("skill_1")
	await _wait(0.02)
	Input.action_release("skill_1")
	await _wait(0.25)

	_check(player.get_active_skill_slot() == 0, "dash is still running over the tier edge")
	_check(player.global_position.y > 1.9, "player flies over the drop at tier height (y=%.2f)" % player.global_position.y)
	_check(grunt.state == EnemyScript.State.CARRIED, "grunt is still carried mid-dash")
	_check(
		grunt.global_position.distance_to(player.global_position) < 2.0,
		"carried grunt stays with the player over the drop (d=%.2f)" % grunt.global_position.distance_to(player.global_position)
	)
	_check(
		absf(grunt.global_position.y - player.global_position.y) < 0.5,
		"carried grunt keeps the player's height over the drop (dy=%.2f)" % (grunt.global_position.y - player.global_position.y)
	)
	await _wait(0.4)


func _test_enemy_vertical_band() -> void:
	var grunt: Node = _enemy("Grunt1")
	_stage_enemy(grunt, Vector3(5.0, 0.05, -18.0), EnemyScript.State.WINDUP, true)
	grunt.state_timer = 0.05
	grunt.attack_cd = 0.0
	player.global_position = Vector3(5.0, 2.25, -16.5)
	player.velocity = Vector3.ZERO
	player.health = 100.0
	player._invuln_timer = 0.0
	await _wait(0.35)
	_check(player.health == 100.0, "enemy cannot strike a player a tier above")
	grunt.set_physics_process(false)
	player.health = 100.0


func _test_arrow_storm_vertical() -> void:
	_park_all_except([])
	# The brute survives all ten doubled ticks; the grunt above stays protected.
	var on_tier: Node = _enemy("Brute")
	var above: Node = _enemy("Grunt2")
	_stage_enemy(on_tier, Vector3(0.0, 0.05, -17.0))
	_stage_enemy(above, Vector3(0.0, 2.25, -16.0))
	player.global_position = Vector3(0.0, 0.05, -22.0)
	player.velocity = Vector3.ZERO
	await _wait(0.1)
	await _select_bow()
	var ground := Vector3(0.0, 0.05, -19.0)
	await _aim_at_point(ground)
	await _tap("skill_3")
	_check(player.is_storm_aiming(), "the vertical arena enters storm aiming")
	await _tap("attack")
	_check(get_tree().get_nodes_in_group("arrow_storms").size() == 1, "the vertical arena places a storm zone")
	await _wait(0.6)
	_check(on_tier.health < 320.0, "the storm damages an enemy on the placement tier (hp=%.1f)" % on_tier.health)
	_check(above.health == 80.0, "the storm height band protects the tier above (hp=%.1f)" % above.health)
	await _wait(4.7)
	_check(on_tier.health == 180.0, "the storm finishes all ten doubled ticks on the placement tier (hp=%.1f)" % on_tier.health)
	_check(above.health == 80.0, "the other tier remains untouched after the full storm (hp=%.1f)" % above.health)
	_check(get_tree().get_nodes_in_group("arrow_storms").is_empty(), "the vertical storm expires")
	await _select_weapon(&"greatsword")
	await _wait(0.1)


func _test_storm_persists_through_death() -> void:
	await _spawn_vertical_arena()
	_park_all_except([])
	player.global_position = Vector3(0.0, 0.05, -22.0)
	player.velocity = Vector3.ZERO
	await _wait(0.1)
	await _select_bow()
	var ground := Vector3(0.0, 0.05, -19.0)
	await _aim_at_point(ground)
	await _tap("skill_3")
	await _tap("attack")
	_check(get_tree().get_nodes_in_group("arrow_storms").size() == 1, "a storm is active before player death")

	player.health = 100.0
	player._invuln_timer = 0.0
	player.take_damage(999.0, Vector3.ZERO)
	await _wait(0.1)
	_check(arena.ended, "player death ends the local run")
	_check(not get_tree().paused, "player death keeps the shared simulation running")
	_check(get_tree().get_nodes_in_group("arrow_storms").size() == 1, "the storm survives player death")
	var storm_zone = get_tree().get_first_node_in_group("arrow_storms").get_node_or_null("HitZone")
	_check(
		storm_zone != null and storm_zone.visible,
		"the storm cylinder stays visible after player death"
	)
	Engine.time_scale = 1.0
	await _wait(0.2)
	_check(get_tree().get_nodes_in_group("arrow_storms").size() == 1, "the storm keeps existing while the world runs")
	for zone in get_tree().get_nodes_in_group("arrow_storms"):
		zone.queue_free()
	await _wait(0.1)


func _test_vertical_death_flow() -> void:
	await _spawn_vertical_arena()
	await _tap("skill_5")
	var saw_zone := await _await_hit_zone(player, true, 1.2)
	_check(saw_zone, "charged sweep shows its zone before death")
	player.health = 100.0
	player._invuln_timer = 0.0
	player.take_damage(999.0, Vector3.ZERO)
	await _wait(0.1)
	_check(not player.get_node("HitZone").visible, "death hides the active hit zone")
	_check(player.get_active_skill_slot() == -1, "death cancels the active skill")
	_check(not player.is_carrying_enemies(), "death releases carried enemies")
	_check(arena.ended, "death ends the run")
	_check(not get_tree().paused, "death does not pause the shared simulation")
	_check(hud.overlay.visible, "death overlay is visible")
	_check(hud.title_label.text == "YOU DIED", "death title is YOU DIED")
	Engine.time_scale = 1.0


func _test_vertical_clear_flow() -> void:
	await _spawn_vertical_arena()
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)
		enemy.apply_hit(999.0, 1.0, Vector3.ZERO, "finisher")
	await _wait(0.2)
	_check(arena.enemies_alive == 0, "all seven enemies are dead")
	_check(arena.ended, "clearing all enemies ends the run")
	_check(not get_tree().paused, "clear does not pause the shared simulation")
	_check(hud.overlay.visible, "clear overlay is visible")
	_check(hud.title_label.text == "AREA CLEARED", "clear title is AREA CLEARED")
	Engine.time_scale = 1.0


func _reset_all() -> void:
	Engine.time_scale = 1.0
	_park_all_except([])
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)
		enemy.health = enemy.max_health
		enemy.state = EnemyScript.State.IDLE
		enemy.state_timer = 0.0
		enemy.attack_cd = 999.0
		enemy.knockback = Vector3.ZERO
		enemy.velocity = Vector3.ZERO
		enemy.weakness_time = 0.0
		if enemy._weak_label != null:
			enemy._weak_label.visible = false

	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.velocity = Vector3.ZERO
	player.state = 0
	player.health = 100.0
	player._invuln_timer = 0.0
	player._dodge_cooldown = 0.0
	player._dodge_timer = 0.0
	player._dodge_charges = player.dodge_max_charges
	player._dodge_recharge_timer = 0.0
	player._cancel_storm_aim()
	player._cancel_attack()
	player._cancel_air_slash()
	player._cancel_skill()
	player._jump_buffer = 0.0
	player._jump_launch_pending = false
	for zone in get_tree().get_nodes_in_group("arrow_storms"):
		zone.queue_free()
	for arrow in get_tree().get_nodes_in_group("arrows"):
		arrow.queue_free()
	if player.get_active_weapon() != null and player.get_active_weapon().id != &"greatsword":
		await _tap("swap_weapon")
	for i in range(player._skill_cooldowns.size()):
		player._skill_cooldowns[i] = 0.0
	for cooldowns in player._weapon_cooldowns:
		for i in range(cooldowns.size()):
			cooldowns[i] = 0.0
	player.camera_yaw.rotation.y = 0.0
	player._pitch = 0.0
	player.camera_pitch.rotation.x = 0.0
	player.visual.rotation.y = 0.0
	player.visual.rotation.z = 0.0
	await _wait(0.15)


func _stage_enemy(
	enemy: Node,
	pos: Vector3,
	state: int = EnemyScript.State.IDLE,
	simulate: bool = false,
	move_speed: float = 3.6
) -> void:
	enemy.set_physics_process(false)
	enemy.global_position = pos
	enemy.set_post(pos)
	enemy.health = enemy.max_health
	enemy.state = state
	enemy.state_timer = 0.0
	enemy.attack_cd = 999.0
	enemy.knockback = Vector3.ZERO
	enemy.velocity = Vector3.ZERO
	enemy.move_speed = move_speed
	enemy.set_physics_process(simulate)


func _arm_enemy(enemy: Node, pos: Vector3, health: float = -1.0, simulate: bool = false) -> void:
	enemy.global_position = pos
	enemy.set_post(pos)
	enemy.health = enemy.max_health if health < 0.0 else health
	enemy.state = EnemyScript.State.CHASE
	enemy.state_timer = 0.0
	enemy.attack_cd = 999.0
	enemy.knockback = Vector3.ZERO
	enemy.velocity = Vector3.ZERO
	enemy.weakness_time = 0.0
	if enemy._weak_label != null:
		enemy._weak_label.visible = false
	enemy.set_physics_process(simulate)


func _teleport_player(pos: Vector3, yaw: float = 0.0) -> void:
	player.global_position = pos
	player.velocity = Vector3.ZERO
	player.state = 0
	player._jump_buffer = 0.0
	player._jump_launch_pending = false
	player._cancel_attack()
	player._cancel_air_slash()
	player._cancel_skill()
	player.camera_yaw.rotation.y = yaw
	player._pitch = 0.0
	player.camera_pitch.rotation.x = 0.0
	player.visual.rotation.y = yaw
	await _wait(0.15)


func _track_apex(seconds: float) -> float:
	var max_y: float = player.global_position.y
	for _i in range(int(seconds * 60.0)):
		await get_tree().physics_frame
		max_y = maxf(max_y, player.global_position.y)
	return max_y


func _aim_at(enemy: Node) -> void:
	var chest: Vector3 = enemy.get_aim_point()
	var to_chest: Vector3 = chest - player.camera.global_position
	var pitch := atan2(to_chest.y, Vector2(to_chest.x, to_chest.z).length())
	player._pitch = pitch
	player.camera_pitch.rotation.x = pitch


func _aim_at_point(point: Vector3) -> void:
	for _i in range(3):
		var camera_pos: Vector3 = player.camera.global_position
		var flat := Vector3(point.x - camera_pos.x, 0.0, point.z - camera_pos.z)
		player.camera_yaw.rotation.y = atan2(-flat.x, -flat.z)
		await _wait(0.03)
		camera_pos = player.camera.global_position
		var to_point := point - camera_pos
		var pitch := atan2(to_point.y, Vector2(to_point.x, to_point.z).length())
		player._pitch = pitch
		player.camera_pitch.rotation.x = pitch
		await _wait(0.03)


func _select_bow() -> void:
	await _select_weapon(&"bow")


func _select_weapon(weapon_id: StringName) -> void:
	if player.get_active_weapon() != null and player.get_active_weapon().id == weapon_id:
		await _wait(0.08)
		return
	await _tap("swap_weapon")
	await _wait(0.08)


func _tap(action: StringName) -> void:
	Input.action_press(action)
	await _wait(0.04)
	Input.action_release(action)
	await _wait(0.02)


func _enemy(node_name: String) -> Node:
	return arena.get_node(node_name)


func _park_all_except(keep: Array) -> void:
	var index := 0
	for enemy in get_tree().get_nodes_in_group("enemies"):
		if keep.has(enemy):
			continue
		enemy.global_position = Vector3(-12.0 + float(index) * 0.5, 0.05, 12.0)
		index += 1


func _press(action: StringName) -> void:
	Input.action_press(action)
	await _wait(0.1)
	Input.action_release(action)
	await _wait(0.05)


func _press_action_frames(action: StringName) -> void:
	Input.action_press(action)
	await get_tree().physics_frame
	await get_tree().physics_frame
	Input.action_release(action)
	await _wait(0.02)


func _place_airborne(pos: Vector3) -> void:
	player.global_position = pos
	player.velocity = Vector3.ZERO
	player.state = PlayerScript.State.NORMAL
	await _wait(0.05)


func _await_hit_zone(actor: Node, should_be_visible: bool, timeout: float) -> bool:
	var zone: Node = actor.get_node("HitZone")
	var deadline := Time.get_ticks_msec() + int(timeout * 1000.0)
	while Time.get_ticks_msec() <= deadline:
		if zone.visible == should_be_visible:
			return true
		await get_tree().physics_frame
	return zone.visible == should_be_visible


func _node_has_collision(node: Node) -> bool:
	if node is CollisionObject3D or node is CollisionShape3D:
		return true
	for child in node.get_children():
		if _node_has_collision(child):
			return true
	return false


func _wait_until_attack_idle() -> void:
	for _i in range(120):
		if not player.is_attacking():
			await _wait(0.05)
			return
		await _wait(0.02)


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds, true, false, true).timeout


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
