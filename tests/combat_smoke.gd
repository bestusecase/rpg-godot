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
	await _test_combo()
	await _test_camera_framing()
	await _test_reticle_targeting()
	await _test_brute_stun_rules()
	await _test_dash_carry()
	await _test_dash_down_aim()
	await _test_dash_brute_exclusion()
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
	_check(InputMap.has_action("dash_attack"), "dash action registered")
	_check(InputMap.has_action("dodge"), "dodge action registered")
	_check(player.health == 100.0, "player starts at 100 HP")
	_check(get_tree().get_nodes_in_group("enemies").size() == 4, "four enemies spawned")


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

	grunt1.global_position = Vector3(0.0, 0.05, -1.1)
	await _press("attack")
	await _wait(0.2)
	_check(grunt1.health == 28.0, "first light deals 12 (got %.1f)" % grunt1.health)
	_check(grunt1.is_stunned(), "first light stuns the grunt")
	_check(grunt2.health == 40.0, "first light is single-target")

	await _wait_until_attack_idle()
	await _press("attack")
	await _wait(0.2)
	_check(grunt1.health == 14.0, "second light deals 14 (got %.1f)" % grunt1.health)

	await _wait_until_attack_idle()
	_park_all_except([grunt1, grunt2, grunt3])
	grunt1.global_position = Vector3(0.0, 0.05, -1.1)
	grunt2.global_position = Vector3(1.2, 0.05, -1.8)
	grunt3.global_position = Vector3(-1.2, 0.05, -1.8)
	await _press("attack")
	await _wait(0.3)
	_check(not grunt1.is_alive(), "finisher kills the damaged grunt")
	_check(grunt2.health == 5.0, "finisher hits grunt 2 in the arc (got %.1f)" % grunt2.health)
	_check(grunt3.health == 5.0, "finisher hits grunt 3 in the arc (got %.1f)" % grunt3.health)
	_check(brute.health == 160.0, "parked brute was not hit")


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
	far.health = 40.0
	near.health = 40.0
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
	_check(far.health == 28.0, "light hits the reticle target at range (got %.1f)" % far.health)
	_check(near.health == 40.0, "light ignores the closer enemy that is off the reticle")

	player._cancel_attack()
	player._combo_grace = 0.0
	player._pitch = 0.0
	player.camera_pitch.rotation.x = 0.0
	await _wait(0.1)


func _test_brute_stun_rules() -> void:
	var brute: Node = _enemy("Brute")
	_park_all_except([brute])
	brute.global_position = Vector3(0.0, 0.05, -2.0)
	brute.health = 160.0

	brute.apply_hit(12.0, 0.5, Vector3.ZERO, "light")
	_check(brute.health == 148.0, "light damages the brute")
	_check(not brute.is_stunned(), "brute ignores light-hit stun")

	brute.apply_hit(35.0, 1.0, Vector3.ZERO, "finisher")
	_check(brute.is_stunned(), "finisher stuns the brute")
	_check(brute.knockback.length() < 0.01, "brute finisher has no knockback")

	brute.apply_hit(25.0, 0.5, Vector3.RIGHT, "dash")
	_check(brute.is_stunned(), "dash briefly stuns the brute")


func _test_dash_carry() -> void:
	await _wait_until_attack_idle()
	var grunt: Node = _enemy("Grunt2")
	var brute: Node = _enemy("Brute")
	_park_all_except([grunt])
	grunt.health = 40.0
	grunt.global_position = Vector3(0.0, 0.05, -3.0)
	brute.global_position = Vector3(12.0, 0.05, 12.0)

	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.camera_yaw.rotation.y = 0.0
	player.camera_pitch.rotation.x = 0.0
	player._dash_cooldown = 0.0
	await _wait(0.1)
	await _press("dash_attack")
	await _wait(0.7)

	_check(grunt.health == 15.0, "dash damages the carried grunt (got %.1f)" % grunt.health)
	_check(grunt.is_stunned(), "grunt is released stunned")
	_check(player._dash_carried.is_empty(), "carried list clears at the endpoint")
	_check(player.global_position.z < -6.0, "dash travels toward the aim (z=%.2f)" % player.global_position.z)
	_check(grunt.global_position.distance_to(player.global_position) < 3.0, "grunt ended near the dash endpoint")
	_check(player._dash_cooldown > 1.0, "dash cooldown is running")

	var before: Vector3 = player.global_position
	await _press("dash_attack")
	await _wait(0.15)
	_check(player.global_position.distance_to(before) < 0.5, "dash cannot fire during cooldown")


func _test_dash_down_aim() -> void:
	await _wait_until_attack_idle()
	var grunt: Node = _enemy("Grunt3")
	_park_all_except([grunt])
	grunt.health = 40.0
	grunt.state = 0
	grunt.global_position = Vector3(0.0, 0.05, -3.0)

	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.velocity = Vector3.ZERO
	player.camera_yaw.rotation.y = 0.0
	player._pitch = deg_to_rad(-25.0)
	player.camera_pitch.rotation.x = player._pitch
	player._dash_cooldown = 0.0
	await _wait(0.1)

	await _press("dash_attack")
	await _wait(0.7)

	_check(player.global_position.z < -5.0, "dash still travels while aiming down (z=%.2f)" % player.global_position.z)
	_check(grunt.health == 15.0, "downward-aimed dash damages the enemy in its path (got %.1f)" % grunt.health)
	_check(player._dash_carried.is_empty(), "downward-aimed dash releases its carry at the endpoint")

	player._pitch = 0.0
	player.camera_pitch.rotation.x = 0.0
	await _wait(0.1)


func _test_dash_brute_exclusion() -> void:
	var brute: Node = _enemy("Brute")
	var grunt: Node = _enemy("Grunt2")
	_park_all_except([brute])
	grunt.global_position = Vector3(12.0, 0.05, -12.0)
	brute.global_position = Vector3(0.0, 0.05, -3.0)
	brute.health = 100.0

	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.camera_yaw.rotation.y = 0.0
	player.camera_pitch.rotation.x = 0.0
	player._dash_cooldown = 0.0
	await _wait(0.1)
	await _press("dash_attack")
	await _wait(0.7)

	_check(brute.health == 75.0, "dash damages the brute (got %.1f)" % brute.health)
	_check(brute.state != 5, "brute is never carried")


func _test_dodge_iframes() -> void:
	_park_all_except([])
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
	grunt.health = 40.0
	grunt.state = 0
	grunt.attack_cd = 0.0
	grunt.set_physics_process(true)
	await _wait(0.2)
	_check(grunt.state == 1, "grunt telegraphs before attacking")

	var before: float = player.health
	await _wait(0.6)
	_check(player.health < before, "grunt attack damages the player (%.1f -> %.1f)" % [before, player.health])
	grunt.set_physics_process(false)
	player.health = 100.0


func _test_death_flow() -> void:
	player._invuln_timer = 0.0
	player.take_damage(999.0, Vector3.ZERO)
	await _wait(0.1)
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
