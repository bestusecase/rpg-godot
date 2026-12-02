extends Node3D

## Isolated runtime tests for the player move set. Boots no arena and no scene
## actor: a fake body satisfies the same body protocol `PlayerCharacter` does,
## scripted `ActorIntent`s tick the real `PlayerMoveSet`, and every assertion
## uses the snapshot or the emitted domain events.
## Run: godot --headless --path . res://tests/moveset_smoke.tscn

const Greatsword = preload("res://resources/weapons/greatsword.tres")
const Bow = preload("res://resources/weapons/bow.tres")

var failures: Array[String] = []


class FakeTarget:
	extends Node3D

	var body_radius := 0.4
	var is_brute := false
	var health := 80.0
	var weakness_time := 0.0
	var alive := true
	var hits: Array = []

	func _init(pos: Vector3) -> void:
		position = pos

	func get_aim_point() -> Vector3:
		return global_position + Vector3.UP * 0.75

	func apply_hit(amount: float, _stun: float, _knockback: Vector3, kind: String, _attacker = null) -> void:
		health -= amount
		hits.append([amount, kind])

	func is_alive() -> bool:
		return alive

	func begin_carry(_carrier) -> bool:
		return false

	func release_from_carry(_dir: Vector3, _stun := -1.0) -> void:
		pass

	func apply_weakness(duration: float) -> void:
		weakness_time += duration


class FakeBody:
	extends RefCounted

	var global_position := Vector3(0.0, 0.05, 0.0)
	var velocity := Vector3.ZERO
	var health := 100.0
	var max_health := 100.0
	var on_floor := true
	var aim_yaw := 0.0
	var aim_pitch := 0.0
	var sword_visible := true
	var bow_visible := false
	var marker_visible := false
	var marker_position := Vector3.ZERO
	var spawned_arrows := 0
	var spawned_storms: Array = []
	var applied_requests: Array = []
	var hit_report: Array[Dictionary] = []
	var blocked_targets: Array = []
	var floor_hit_enabled := false
	var enemies: Array = []

	var walk_speed := 5.5
	var sprint_speed := 12.0
	var acceleration := 35.0
	var air_control := 0.4
	var air_drag := 2.0
	var gravity := 22.0
	var turn_speed := 16.0
	var jump_height := 1.6
	var air_jump_height := 1.25
	var coyote_time := 0.1
	var jump_buffer_time := 0.1
	var wall_jump_height := 1.5
	var wall_jump_push := 5.0
	var wall_jump_cooldown_time := 0.12
	var dodge_distance := 4.0
	var dodge_duration := 0.25
	var dodge_iframes := 0.35
	var dodge_cooldown_time := 0.5
	var dodge_max_charges := 2
	var dodge_charge_time := 4.0
	var dodge_sprint_blend_time := 0.15
	var aim_assist_radius := 0.9
	var combo_window := 0.6
	var input_buffer_time := 0.3
	var vertical_hit_band := 1.2

	func is_on_floor() -> bool:
		return on_floor

	func is_on_wall() -> bool:
		return false

	func get_wall_normal() -> Vector3:
		return Vector3.ZERO

	func apply_aim(yaw: float, pitch: float) -> void:
		aim_yaw = yaw
		aim_pitch = pitch

	func get_aim_yaw() -> float:
		return aim_yaw

	func get_pitch() -> float:
		return aim_pitch

	func get_combat_timer() -> float:
		return 0.0

	func is_sword_visible() -> bool:
		return sword_visible

	func is_bow_visible() -> bool:
		return bow_visible

	func flat_aim_forward() -> Vector3:
		return Vector3(-sin(aim_yaw), 0.0, -cos(aim_yaw)).normalized()

	func aim_forward_3d() -> Vector3:
		return Vector3(
			-sin(aim_yaw) * cos(aim_pitch),
			sin(aim_pitch),
			-cos(aim_yaw) * cos(aim_pitch)
		).normalized()

	func flat_right() -> Vector3:
		return Vector3(cos(aim_yaw), 0.0, -sin(aim_yaw)).normalized()

	func aim_ray_origin() -> Vector3:
		return global_position + Vector3.UP * 1.65

	func aim_ray_dir() -> Vector3:
		return aim_forward_3d()

	func get_aim_point() -> Vector3:
		return global_position + Vector3.UP * 1.0

	func get_enemy_targets() -> Array:
		return enemies

	func try_carry_target(target) -> bool:
		if target == null or not is_instance_valid(target):
			return false
		if not target.has_method("begin_carry"):
			return false
		return target.begin_carry(self)

	func query_weapon_attack(_weapon, _attack: int, _dir: Vector3, _targets: Array) -> Array[Dictionary]:
		return hit_report

	func query_skill(_skill, _dir: Vector3, _targets: Array) -> Array[Dictionary]:
		return hit_report

	func world_ray(from: Vector3, to: Vector3, _mask: int, _exclude: Array = []) -> Dictionary:
		for target in blocked_targets:
			if to.distance_to(target.get_aim_point()) < 0.5:
				return {"position": from, "normal": Vector3.UP}
		if floor_hit_enabled:
			return {"position": Vector3(0.0, 0.05, -5.0), "normal": Vector3.UP}
		return {}

	func shape_blocked(_shape, _xform: Transform3D, _mask: int, _exclude: Array = []) -> bool:
		return false

	func get_collision_rid() -> RID:
		return RID()

	func spawn_arrow(_config: Dictionary) -> Node:
		spawned_arrows += 1
		return null

	func spawn_arrow_storm(_skill, position: Vector3) -> Node:
		spawned_storms.append(position)
		return null

	func show_storm_marker(_radius: float, visible: bool, position: Vector3) -> void:
		marker_visible = visible
		if visible:
			marker_position = position

	func free_storm_marker() -> void:
		marker_visible = false

	func apply_locomotion(request: ActorLocomotion, delta: float) -> void:
		applied_requests.append(request)
		if not request.preserve_planar:
			velocity.x = request.planar_velocity.x
			velocity.z = request.planar_velocity.z
		match request.vertical:
			ActorLocomotion.Vertical.SET:
				velocity.y = request.vertical_velocity
			ActorLocomotion.Vertical.GRAVITY:
				velocity.y = maxf(velocity.y - gravity * delta, -40.0)
		if request.mode == ActorLocomotion.Mode.SLIDE:
			global_position += velocity * delta
		if request.mode == ActorLocomotion.Mode.DASH:
			global_position += request.dash_dir * request.dash_step
		if global_position.y < 0.05:
			global_position.y = 0.05
			if velocity.y < 0.0:
				velocity.y = 0.0
		on_floor = global_position.y <= 0.051 and velocity.y <= 0.001


func _ready() -> void:
	await _run()
	print("")
	if failures.is_empty():
		print("MOVESET SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("MOVESET SMOKE FAIL: ", failure)
		print("MOVESET SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	_test_enum_parity()
	_test_handler_table()
	_test_intent_edge_and_combo()
	_test_snapshot_is_a_copy()
	_test_skill_cooldown_persists()
	_test_dodge_charge_and_iframes()
	_test_jump_and_air_jump()
	_test_storm_place_and_cancel()
	_test_target_policy()
	_test_locomotion_request()


func _new_body(equipped := 0) -> Array:
	var fake := FakeBody.new()
	var moveset := PlayerMoveSet.new(fake)
	moveset.setup([Greatsword, Bow], equipped)
	return [fake, moveset]


func _tick(moveset: PlayerMoveSet, delta: float = 1.0 / 60.0, intent: ActorIntent = null) -> void:
	moveset.tick(intent if intent != null else ActorIntent.new(), delta)


func _press(moveset: PlayerMoveSet, bit: int, move := Vector3.ZERO) -> void:
	var intent := ActorIntent.new()
	intent.move = move
	intent.press(bit)
	_tick(moveset, 1.0 / 60.0, intent)


func _test_enum_parity() -> void:
	_check(PlayerCharacter.State.NORMAL == CombatEnums.State.NORMAL, "state enum NORMAL matches")
	_check(PlayerCharacter.State.DODGE == CombatEnums.State.DODGE, "state enum DODGE matches")
	_check(PlayerCharacter.State.SKILL == CombatEnums.State.SKILL, "state enum SKILL matches")
	_check(PlayerCharacter.State.DEAD == CombatEnums.State.DEAD, "state enum DEAD matches")
	_check(PlayerCharacter.AttackPhase.ACTIVE == CombatEnums.AttackPhase.ACTIVE, "attack phase matches")
	_check(PlayerCharacter.SkillPhase.BURST == CombatEnums.SkillPhase.BURST, "skill phase matches")


func _test_handler_table() -> void:
	var pair := _new_body()
	var moveset: PlayerMoveSet = pair[1]
	var cast: SkillCast = moveset.get_cast()
	_check(not moveset.has_method("try_swap_weapon"), "the move set has no instant swap path")
	_check(
		not ActorIntent.ACTIONS.has(&"swap_weapon"),
		"the actor intent stream has no swap action"
	)
	var count := SkillCast.behavior_count()
	_check(count == 9, "nine skill behaviors exist")
	for behavior in range(count):
		_check(cast.has_handler(behavior), "behavior %d has a handler" % behavior)
	_check(not cast.has_handler(999), "an unknown behavior has no handler")


func _test_intent_edge_and_combo() -> void:
	var pair := _new_body()
	var moveset: PlayerMoveSet = pair[1]

	if not InputMap.has_action("attack"):
		InputMap.add_action("attack")

	_press(moveset, ActorIntent.ATTACK)
	var snap := moveset.get_combat_snapshot()
	_check(snap.attack_active, "a one-tick attack press starts the combo")
	_check(snap.attack_index == 0, "the first press starts light 1")

	# A one-tick press during recovery buffers exactly like a held key.
	var reached_recovery := false
	for _i in range(180):
		_tick(moveset)
		if moveset.get_combat_snapshot().attack_phase == CombatEnums.AttackPhase.RECOVERY:
			reached_recovery = true
			break
	_check(reached_recovery, "the first light reaches recovery")
	_press(moveset, ActorIntent.ATTACK)
	_check(moveset.attack_buffer > 0.0, "a one-tick press buffers during recovery")

	var advanced := false
	for _i in range(180):
		_tick(moveset)
		if moveset.attack_index == 1:
			advanced = true
			break
	_check(advanced, "the buffered press continues the combo to light 2")


func _test_snapshot_is_a_copy() -> void:
	var pair := _new_body()
	var moveset: PlayerMoveSet = pair[1]
	var snap := moveset.get_combat_snapshot()
	snap.attack_active = true
	snap.dodge_charges = 99
	snap.skill_cooldowns.push_back(12.0)
	_check(not moveset.attack_active, "mutating the snapshot does not change live attack state")
	_check(moveset.get_dodge_charges() == 2, "mutating the snapshot does not change dodge charges")
	_check(moveset.get_skill_remaining().size() == 5, "mutating the snapshot does not change live cooldowns")


func _test_skill_cooldown_persists() -> void:
	var pair := _new_body()
	var moveset: PlayerMoveSet = pair[1]
	_press(moveset, ActorIntent.SKILL_5)
	var snap := moveset.get_combat_snapshot()
	_check(snap.state == CombatEnums.State.SKILL, "charged sweep starts its skill state")
	_check(snap.skill_slot == 4, "slot 5 is the active skill")
	_check(snap.skill_behavior == SkillDef.Behavior.CHARGED_ARC, "slot 5 reports its behavior")
	_check(snap.skill_cooldowns[4] > 4.0, "the cooldown is spent on press")

	moveset.cancel_actions()
	_check(moveset.get_skill_remaining()[4] > 4.0, "an interrupted cast keeps its cooldown")
	_check(moveset.get_active_skill_slot() == -1, "cancelling clears the active slot")


func _test_dodge_charge_and_iframes() -> void:
	var pair := _new_body()
	var moveset: PlayerMoveSet = pair[1]
	_press(moveset, ActorIntent.DODGE, Vector3.FORWARD)
	var snap := moveset.get_combat_snapshot()
	_check(snap.state == CombatEnums.State.DODGE, "the dodge starts")
	_check(snap.dodge_charges == 1, "the dodge spends one charge")
	_check(snap.invuln_timer > 0.25, "the dodge grants i-frames")
	_check(Vector2(moveset.body.velocity.x, moveset.body.velocity.z).length() > 10.0, "the dodge carries its speed")


func _test_jump_and_air_jump() -> void:
	var pair := _new_body()
	var moveset: PlayerMoveSet = pair[1]
	_press(moveset, ActorIntent.JUMP)
	_check(moveset.body.velocity.y > 6.0, "the ground jump launches")
	_check(moveset.get_air_jumps_left() == 1, "the ground jump keeps the air jump")

	for _i in range(10):
		_tick(moveset)
	_check(moveset.get_air_jumps_left() == 1, "the air jump survives past coyote time")
	var before: float = moveset.body.velocity.y
	_press(moveset, ActorIntent.JUMP)
	_check(moveset.get_air_jumps_left() == 0, "the air jump is consumed once")
	_check(moveset.body.velocity.y > before, "the air jump adds upward velocity")


func _test_storm_place_and_cancel() -> void:
	var pair := _new_body(1)
	var fake: FakeBody = pair[0]
	var moveset: PlayerMoveSet = pair[1]
	fake.floor_hit_enabled = true

	_press(moveset, ActorIntent.SKILL_3)
	var snap := moveset.get_combat_snapshot()
	_check(snap.storm_aiming, "pressing the storm slot enters aiming")
	_check(snap.storm_target_valid, "the marker finds a floor point")
	_check(snap.storm_marker_visible, "the marker is visible")
	_check(snap.skill_cooldowns[2] == 0.0, "aiming spends no cooldown")

	_press(moveset, ActorIntent.ATTACK)
	_check(fake.spawned_storms.size() == 1, "confirming places one world storm")
	_check(not moveset.is_storm_aiming(), "placement leaves the aiming mode")
	_check(moveset.get_skill_remaining()[2] > 10.0, "placement spends the storm cooldown")

	moveset.set_skill_cooldown(2, 0.0)
	moveset.set_weapon_cooldown(0, 2, 0.0)
	_press(moveset, ActorIntent.SKILL_3)
	_check(moveset.is_storm_aiming(), "aiming can start again")
	moveset.select_weapon(0)
	_press(moveset, ActorIntent.ATTACK)
	var cooldowns := moveset.get_weapon_cooldowns()
	_check(
		float(cooldowns[1][2]) > 10.0,
		"a storm placed after an equipment change spends the bow cooldown"
	)
	_check(
		float(cooldowns[0][2]) == 0.0,
		"the newly equipped weapon does not pay for the old storm"
	)

	moveset.select_weapon(1)
	moveset.set_weapon_cooldown(1, 2, 0.0)
	_press(moveset, ActorIntent.SKILL_3)
	_check(moveset.is_storm_aiming(), "aiming can start a third time")
	moveset.cancel_storm_aim()
	_check(not moveset.is_storm_aiming(), "cancelling leaves the aiming mode")
	_check(moveset.get_skill_remaining()[2] == 0.0, "cancelling spends no cooldown")


func _test_target_policy() -> void:
	var pair := _new_body()
	var fake: FakeBody = pair[0]
	var moveset: PlayerMoveSet = pair[1]
	var centred := FakeTarget.new(Vector3(0.0, 0.0, -3.0))
	var off_centre := FakeTarget.new(Vector3(2.0, 0.0, -3.0))
	add_child(centred)
	add_child(off_centre)
	var best := moveset.best_aim_target([off_centre, centred], 0.9)
	_check(best == centred, "aim assist picks the reticle target")

	fake.blocked_targets = [centred]
	var report: Array[Dictionary] = [
		{"collider": centred},
		{"collider": off_centre},
	]
	var visible := moveset.line_of_sight_targets(report)
	_check(visible.size() == 1 and visible[0] == off_centre, "cover removes a target from the LOS set")

	fake.enemies = [centred, off_centre]
	_check(moveset.enemy_targets().size() == 2, "candidate targets come from the body")
	centred.queue_free()
	off_centre.queue_free()


func _test_locomotion_request() -> void:
	var pair := _new_body()
	var fake: FakeBody = pair[0]
	var moveset: PlayerMoveSet = pair[1]
	var intent := ActorIntent.new()
	intent.move = Vector3.FORWARD
	_tick(moveset, 1.0 / 60.0, intent)
	_check(fake.applied_requests.size() == 1, "one locomotion request per tick")
	var request: ActorLocomotion = fake.applied_requests[0]
	_check(request.mode == ActorLocomotion.Mode.SLIDE, "normal movement requests a slide")
	_check(fake.velocity.z < 0.0, "camera-relative forward movement drives the body")

	var before := fake.global_position
	_tick(moveset, 1.0 / 60.0, intent)
	_check(fake.global_position.distance_to(before) > 0.0, "the body applies the request")


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
