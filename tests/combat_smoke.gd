extends Node

## Headless smoke test for the combat prototype.
## Run: godot --headless --path . res://tests/combat_smoke.tscn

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
	await _spawn_arena()
	await _test_skill_resources()
	await _test_combo()
	await _test_camera_framing()
	await _test_reticle_targeting()
	await _test_brute_stun_rules()
	await _test_dash_carry()
	await _test_dash_down_aim()
	await _test_dash_brute_exclusion()
	await _test_repulse()
	await _test_overhead_weakness()
	await _test_jump_slam()
	await _test_charged_sweep()
	await _test_priority_rules()
	await _test_hotbar()
	await _test_dodge_iframes()
	await _test_enemy_attack()
	await _test_death_flow()
	await _test_clear_flow()


func _spawn_arena() -> void:
	arena = load("res://scenes/arena.tscn").instantiate()
	add_child(arena)
	await _wait(0.2)
	player = arena.get_node("Player")
	hud = arena.get_node("HUD")
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)
	_check(InputMap.has_action("attack"), "attack action registered")
	_check(InputMap.has_action("skill_1"), "skill 1 action registered")
	_check(InputMap.has_action("dodge"), "dodge action registered")
	_check(player.health == 100.0, "player starts at 100 HP")
	_check(get_tree().get_nodes_in_group("enemies").size() == 4, "four enemies spawned")


func _test_skill_resources() -> void:
	_check(player.skill_set != null, "player exports a weapon skill set")
	if player.skill_set == null:
		return
	_check(player.skill_set.skills.size() == 5, "skill set has five ordered definitions")
	for i in range(player.skill_set.skills.size()):
		var skill = player.skill_set.skills[i]
		_check(skill != null, "slot %d has a definition" % (i + 1))
		if skill != null:
			_check(is_equal_approx(skill.cooldown, 5.0), "slot %d has a 5 s cooldown" % (i + 1))
	for i in range(1, 6):
		_check(InputMap.has_action("skill_%d" % i), "skill_%d action registered" % i)
	_check(not InputMap.has_action("dash_attack"), "old dash_attack action removed")
	_check(hud.skill_slots.size() == 5, "hotbar builds five slots")
	for i in range(hud.skill_slots.size()):
		_check(hud.skill_slots[i].key_label.text == str(i + 1), "hotbar slot %d shows its key" % (i + 1))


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
	_check(player._skill_carried.is_empty(), "carried list clears at the endpoint")
	_check(player.global_position.z < -6.0, "dash travels toward the aim (z=%.2f)" % player.global_position.z)
	_check(grunt.global_position.distance_to(player.global_position) < 3.0, "grunt ended near the dash endpoint")
	_check(player._skill_cooldowns[0] > 1.0, "dash cooldown is running")

	var before: Vector3 = player.global_position
	await _press("skill_1")
	await _wait(0.15)
	_check(player.global_position.distance_to(before) < 0.5, "dash cannot fire during cooldown")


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
	_check(player._skill_carried.is_empty(), "downward-aimed dash releases its carry at the endpoint")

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


func _test_death_flow() -> void:
	await _reset_all()
	await _tap("skill_5")
	await _wait(0.1)
	player._invuln_timer = 0.0
	player.take_damage(999.0, Vector3.ZERO)
	await _wait(0.1)
	_check(player._active_skill_slot == -1, "death cancels the active skill")
	_check(player._skill_carried.is_empty(), "death releases carried enemies")
	_check(arena.ended, "death ends the run")
	_check(get_tree().paused, "death pauses the game")
	_check(hud.overlay.visible, "death overlay is visible")
	_check(hud.title_label.text == "YOU DIED", "death title is YOU DIED")
	get_tree().paused = false
	Engine.time_scale = 1.0


func _test_clear_flow() -> void:
	arena.queue_free()
	await _wait(0.1)
	arena = load("res://scenes/arena.tscn").instantiate()
	add_child(arena)
	await _wait(0.2)
	player = arena.get_node("Player")
	hud = arena.get_node("HUD")

	var enemies := get_tree().get_nodes_in_group("enemies")
	for enemy in enemies:
		enemy.set_physics_process(false)
		enemy.apply_hit(999.0, 1.0, Vector3.ZERO, "finisher")
	await _wait(0.2)

	_check(arena.ended, "clearing all enemies ends the run")
	_check(get_tree().paused, "clear pauses the game")
	_check(hud.overlay.visible, "clear overlay is visible")
	_check(hud.title_label.text == "AREA CLEARED", "clear title is AREA CLEARED")
	get_tree().paused = false
	Engine.time_scale = 1.0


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
	_arm_enemy(in_line, Vector3(0.0, 0.05, -2.5), 80.0, false)
	_arm_enemy(off_line, Vector3(2.5, 0.05, -2.5), 80.0, false)
	await _wait(0.1)

	var start: Vector3 = player.global_position
	await _press("skill_4")
	await _wait(1.2)

	var drift := Vector2(player.global_position.x - start.x, player.global_position.z - start.z).length()
	_check(drift < 0.2, "ground slam keeps x/z planted (drift %.2f)" % drift)
	_check(in_line.health == 50.0, "ground slam hits the line for 30 (got %.1f)" % in_line.health)
	_check(off_line.health == 80.0, "ground slam misses the off-line enemy")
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


func _test_priority_rules() -> void:
	await _reset_all()
	var target: Node = _enemy("Grunt2")
	_arm_enemy(target, Vector3(0.0, 0.05, -2.0), 100.0, false)
	await _wait(0.1)

	await _tap("attack")
	_check(player._attack_active, "combo is active")
	await _tap("skill_2")
	_check(player._active_skill_slot == 1, "skill 2 interrupts combo windup")

	await _reset_all()
	await _tap("attack")
	await _wait(0.25)
	await _tap("skill_2")
	_check(player._active_skill_slot == 1, "skill 2 interrupts combo recovery")
	await _wait(0.8)

	await _reset_all()
	await _tap("attack")
	await _wait(0.15)
	await _tap("skill_2")
	_check(player._active_skill_slot == -1, "skill 2 cannot interrupt combo active frames")
	await _wait_until_attack_idle()

	await _reset_all()
	await _tap("skill_5")
	await _wait(0.2)
	await _tap("skill_2")
	_check(player._active_skill_slot == 1, "skill 2 interrupts the charged sweep")
	_check(player._skill_cooldowns[4] > 4.0, "interrupted charged sweep keeps its cooldown")
	await _wait(1.0)

	await _reset_all()
	await _tap("skill_2")
	await _wait(0.2)
	await _tap("skill_3")
	_check(player._active_skill_slot == 1, "another skill cannot interrupt repulse active frames")
	_check(player._skill_cooldowns[2] == 0.0, "blocked skill 3 was not consumed")
	await _wait(0.8)

	await _reset_all()
	await _tap("skill_5")
	await _wait(0.2)
	await _tap("dodge")
	_check(player._invuln_timer > 0.25, "dodge starts during the charge")
	_check(player._active_skill_slot == -1, "dodge cancels the charge")
	_check(player._skill_cooldowns[4] > 4.0, "dodge-cancelled charge keeps its cooldown")
	await _wait(0.5)

	await _reset_all()
	await _tap("skill_5")
	await _wait(0.2)
	await _tap("attack")
	_check(player._active_skill_slot == 4, "LMB cannot interrupt a skill")
	_check(not player._attack_active, "LMB did not start a combo during the skill")
	await _wait(1.2)

	await _reset_all()
	await _tap("dodge")
	await _tap("skill_2")
	_check(player._dodge_timer > 0.0, "dodge is still running")
	_check(player._active_skill_slot == -1, "skill input during a dodge is ignored")
	await _wait(0.5)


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


func _reset_all() -> void:
	_park_all_except([])
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)
		enemy.health = enemy.max_health
		enemy.state = 0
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
	player._cancel_attack()
	player._cancel_skill()
	for i in range(player._skill_cooldowns.size()):
		player._skill_cooldowns[i] = 0.0
	player.camera_yaw.rotation.y = 0.0
	player._pitch = 0.0
	player.camera_pitch.rotation.x = 0.0
	player.visual.rotation.y = 0.0
	player.visual.rotation.z = 0.0
	await _wait(0.1)


func _arm_enemy(enemy: Node, pos: Vector3, health: float = -1.0, simulate: bool = false) -> void:
	enemy.global_position = pos
	enemy.health = enemy.max_health if health < 0.0 else health
	enemy.state = 0
	enemy.state_timer = 0.0
	enemy.attack_cd = 999.0
	enemy.knockback = Vector3.ZERO
	enemy.velocity = Vector3.ZERO
	enemy.weakness_time = 0.0
	if enemy._weak_label != null:
		enemy._weak_label.visible = false
	enemy.set_physics_process(simulate)


func _aim_at(enemy: Node) -> void:
	var center_height: float = clampf(enemy.body_height * 0.5, 0.5, 1.2)
	var chest: Vector3 = enemy.global_position + Vector3.UP * center_height
	var to_chest: Vector3 = chest - player.camera.global_position
	var pitch := atan2(to_chest.y, Vector2(to_chest.x, to_chest.z).length())
	player._pitch = pitch
	player.camera_pitch.rotation.x = pitch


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


func _wait_until_attack_idle() -> void:
	for _i in range(120):
		if not player._attack_active:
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
