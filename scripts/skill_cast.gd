class_name SkillCast
extends RefCounted

## Shared skill phase machine for the player move set. Behavior-specific work is
## dispatched through a handler table keyed by `SkillDef.Behavior`, so a new
## behavior is one handler plus one registration. Unknown behaviors fail loudly
## instead of silently becoming a no-op.

const CARRY_RAISE_LIMIT := 1.25

## Weak back-reference: the move set owns this module, so a strong reference
## here would create a RefCounted cycle and leak both objects.
var _owner_ref: WeakRef
var owner: Object:
	get:
		return _owner_ref.get_ref()

var slot := -1
var skill: SkillDef
## Weapon profile snapshotted when the skill starts. Equipping something else
## mid-cast cannot change its projectile profile or visible weapon.
var weapon: WeaponDef
var phase := CombatEnums.SkillPhase.WINDUP
var timer := 0.0
var dir := Vector3.FORWARD
var target: Node3D
var hit_ids := {}
var carried: Array = []
var shots_fired := 0
var shot_timer := 0.0
var launch_dir := Vector3.ZERO
var dash_distance_left := 0.0

var _handlers := {}


func _init(move_set: Object) -> void:
	_owner_ref = weakref(move_set)
	_handlers = _build_handlers()


static func behavior_count() -> int:
	return SkillDef.Behavior.size()


func has_handler(behavior: int) -> bool:
	return _handlers.has(behavior)


func get_handler(behavior: int) -> Dictionary:
	return _handlers.get(behavior, {})


func _build_handlers() -> Dictionary:
	var table := {}
	table[SkillDef.Behavior.DASH] = _handler(
		"_dash_start", "_dash_tick", "", "_dash_cancelable"
	)
	table[SkillDef.Behavior.RADIAL] = _handler(
		"_timed_start", "_tick_timed", "_radial_hit", "_timed_cancelable"
	)
	table[SkillDef.Behavior.OVERHEAD] = _handler(
		"_timed_start", "_tick_timed", "_overhead_hit", "_timed_cancelable"
	)
	table[SkillDef.Behavior.JUMP_SLAM] = _handler(
		"_slam_start", "_slam_tick", "_slam_hit", "_slam_cancelable"
	)
	table[SkillDef.Behavior.CHARGED_ARC] = _handler(
		"_charge_start", "_tick_timed", "_charged_arc_hit", "_timed_cancelable"
	)
	table[SkillDef.Behavior.SINGLE_SHOT] = _handler(
		"_single_shot_start", "_single_shot_tick", "", "_shot_cancelable"
	)
	table[SkillDef.Behavior.BURST_SHOT] = _handler(
		"_burst_start", "_burst_tick", "", "_shot_cancelable"
	)
	table[SkillDef.Behavior.PIERCE_SHOT] = _handler(
		"_charge_start", "_tick_timed", "_pierce_hit", "_timed_cancelable"
	)
	table[SkillDef.Behavior.STORM] = _handler(
		"_storm_start", "", "", "_always_cancelable"
	)
	return table


func _handler(start_method: String, tick_method: String, hit_method: String, cancel_method: String) -> Dictionary:
	return {
		"start": Callable(self, start_method) if not start_method.is_empty() else Callable(),
		"tick": Callable(self, tick_method) if not tick_method.is_empty() else Callable(),
		"hit": Callable(self, hit_method) if not hit_method.is_empty() else Callable(),
		"cancelable": Callable(self, cancel_method),
	}


func start(new_slot: int, new_skill: SkillDef) -> void:
	if new_skill == null:
		return
	if new_skill.behavior == SkillDef.Behavior.STORM:
		# Storm aiming is its own module; the table entry delegates to it so the
		# handler table stays complete over every behavior.
		owner.start_storm_aim(new_slot, new_skill)
		return

	var handler := get_handler(new_skill.behavior)
	if handler.is_empty():
		push_error(
			"SkillCast: no handler for SkillDef.Behavior %d (%s)"
			% [new_skill.behavior, String(new_skill.id)]
		)
		return

	var vertical_velocity: float = owner.body.velocity.y
	owner.cancel_storm_aim()
	owner.cancel_attack()
	owner.cancel_air_slash()
	cancel()
	owner.state = CombatEnums.State.SKILL
	slot = new_slot
	skill = new_skill
	weapon = owner.active_weapon
	match skill.behavior:
		SkillDef.Behavior.DASH:
			dir = owner.dash_aim_direction()
		SkillDef.Behavior.JUMP_SLAM:
			# The slam corridor is a ground line; keep it horizontal.
			dir = owner.flat_aim_forward()
		_:
			dir = owner.aim_forward_3d()
	target = null
	hit_ids.clear()
	carried.clear()
	timer = 0.0
	shots_fired = 0
	shot_timer = 0.0
	owner.invuln_timer = 0.0
	owner.skill_cooldowns[slot] = skill.cooldown
	owner.set_velocity(Vector3.ZERO)
	owner.request_facing(dir, 0.0, true)

	var start_call: Callable = handler["start"]
	if start_call.is_valid():
		start_call.call(vertical_velocity)

	if skill.behavior != SkillDef.Behavior.DASH:
		owner.request_skill_swing(skill)
	owner.emit_skill_started(skill)


func process(delta: float) -> void:
	if skill == null:
		return
	if owner.intent.is_action_pressed(&"jump") \
		and cancelable() \
		and skill.behavior != SkillDef.Behavior.DASH:
		cancel()
		owner.state = CombatEnums.State.NORMAL
		owner.jump_buffer = owner.body.jump_buffer_time
		owner.try_jump()
		return

	if owner.intent.is_action_pressed(&"dodge") and owner.can_dodge():
		if cancelable():
			owner.start_dodge(owner.intent.move)
			return

	if cancelable() and owner.try_start_skill():
		return

	var handler := get_handler(skill.behavior)
	if handler.is_empty():
		push_error("SkillCast: no tick handler for behavior %d" % skill.behavior)
		return
	var tick_call: Callable = handler["tick"]
	if tick_call.is_valid():
		tick_call.call(delta)


func cancelable() -> bool:
	if skill == null:
		return true
	var handler := get_handler(skill.behavior)
	if handler.is_empty():
		return true
	var call: Callable = handler["cancelable"]
	return bool(call.call()) if call.is_valid() else true


func perform_hit() -> void:
	if skill == null:
		return
	var handler := get_handler(skill.behavior)
	if handler.is_empty():
		push_error("SkillCast: no hit handler for behavior %d" % skill.behavior)
		return
	var call: Callable = handler["hit"]
	if call.is_valid():
		call.call()


func finish() -> void:
	release_carried()
	owner.state = CombatEnums.State.NORMAL
	owner.set_velocity(Vector3.ZERO)
	clear()


func cancel() -> void:
	release_carried()
	clear()


func clear() -> void:
	slot = -1
	skill = null
	weapon = null
	target = null
	hit_ids.clear()
	phase = CombatEnums.SkillPhase.WINDUP
	timer = 0.0
	dash_distance_left = 0.0
	shots_fired = 0
	shot_timer = 0.0
	launch_dir = Vector3.ZERO


func is_carrying() -> bool:
	return not carried.is_empty()


func release_carried() -> void:
	var release_stun := -1.0
	if skill != null and skill.behavior == SkillDef.Behavior.DASH:
		release_stun = skill.dash_release_stun
	for enemy in carried:
		if is_instance_valid(enemy):
			enemy.release_from_carry(dir, release_stun)
	carried.clear()


func apply_hit(enemy: Node, hit_dir: Vector3) -> void:
	enemy.apply_hit(
		skill.damage,
		skill.stun_time,
		hit_dir * skill.knockback_speed,
		skill.hit_kind,
		owner.body
	)


# --- Shared handlers -------------------------------------------------------

func _timed_start(_vertical_velocity: float) -> void:
	phase = CombatEnums.SkillPhase.WINDUP
	timer = skill.windup_time


func _charge_start(_vertical_velocity: float) -> void:
	phase = CombatEnums.SkillPhase.CHARGE
	timer = skill.charge_time


func _tick_timed(delta: float) -> void:
	if phase == CombatEnums.SkillPhase.WINDUP or phase == CombatEnums.SkillPhase.CHARGE:
		owner.request_facing(owner.flat_aim_forward(), delta, false)

	timer -= delta
	if timer <= 0.0:
		match phase:
			CombatEnums.SkillPhase.WINDUP, CombatEnums.SkillPhase.CHARGE:
				# Lock the live 3D aim at the active frame for every aimed skill.
				dir = owner.aim_forward_3d()
				phase = CombatEnums.SkillPhase.ACTIVE
				timer = skill.active_time
				owner.request_facing(dir, 0.0, true)
				perform_hit()
			CombatEnums.SkillPhase.ACTIVE:
				phase = CombatEnums.SkillPhase.RECOVERY
				timer = skill.recovery_time
			CombatEnums.SkillPhase.RECOVERY:
				finish()
				return

	owner.plant_and_fall(delta)


func _timed_cancelable() -> bool:
	return phase == CombatEnums.SkillPhase.WINDUP \
		or phase == CombatEnums.SkillPhase.CHARGE \
		or phase == CombatEnums.SkillPhase.RECOVERY


func _always_cancelable() -> bool:
	return true


# --- Dash ------------------------------------------------------------------

func _dash_start(_vertical_velocity: float) -> void:
	phase = CombatEnums.SkillPhase.ACTIVE
	timer = skill.dash_duration
	dash_distance_left = skill.dash_distance


func _dash_cancelable() -> bool:
	return false


func _dash_tick(delta: float) -> void:
	var speed := skill.dash_distance / maxf(skill.dash_duration, 0.001)
	var step := minf(speed * delta, dash_distance_left)
	owner.dash_step(dir, step)
	dash_distance_left = maxf(dash_distance_left - step, 0.0)

	_check_dash_hits()
	_update_carried()
	timer -= delta

	if timer <= 0.0 or dash_distance_left <= 0.0001:
		finish()


func _check_dash_hits() -> void:
	var report: Array[Dictionary] = owner.query_skill(
		skill, dir, owner.enemy_targets()
	)
	var landed := false

	for enemy in owner.line_of_sight_targets(report):
		var id: int = enemy.get_instance_id()
		if hit_ids.has(id):
			continue
		hit_ids[id] = true

		apply_hit(enemy, dir)
		landed = true

		# The carry is independent of pitch: upward launches and downward
		# dives scoop light enemies just like flat dashes do. The body rejects
		# players and every non-enemy actor before any carry state changes.
		if enemy.is_alive() and not enemy.is_brute:
			if owner.body.try_carry_target(enemy):
				carried.append(enemy)

	if landed:
		owner.register_hit(skill.hit_kind)


func _update_carried() -> void:
	var count := carried.size()
	for i in range(count):
		var enemy = carried[i]
		if not is_instance_valid(enemy):
			continue
		var side: Vector3 = owner.flat_right()
		var lateral := side * ((float(i) - (float(count) - 1.0) * 0.5) * 0.55)
		var desired: Vector3 = owner.body.global_position \
			+ dir * (1.0 + float(i) * 0.25) + lateral
		if owner.carry_spot_blocked(enemy, desired):
			var raised: Vector3 = owner.raise_carry_onto_floor(enemy, desired, dir)
			if raised.y - desired.y > CARRY_RAISE_LIMIT \
				or owner.carry_spot_blocked(enemy, raised):
				continue
			desired = raised
		enemy.global_position = desired


# --- Jump slam -------------------------------------------------------------

func _slam_start(_vertical_velocity: float) -> void:
	if owner.body.is_on_floor():
		phase = CombatEnums.SkillPhase.HOP_UP
		timer = skill.hop_up_time
		owner.set_velocity(Vector3(0.0, skill.hop_height / maxf(skill.hop_up_time, 0.001), 0.0))
	else:
		phase = CombatEnums.SkillPhase.DIVE
		timer = 0.0
		owner.set_velocity(Vector3(0.0, -skill.dive_speed, 0.0))


func _slam_cancelable() -> bool:
	return phase == CombatEnums.SkillPhase.HOP_UP \
		or phase == CombatEnums.SkillPhase.RECOVERY


func _slam_tick(delta: float) -> void:
	match phase:
		CombatEnums.SkillPhase.HOP_UP:
			owner.move_vertical(
				skill.hop_height / maxf(skill.hop_up_time, 0.001), delta
			)
			timer -= delta
			if timer <= 0.0:
				phase = CombatEnums.SkillPhase.DROP
				timer = skill.hop_down_time
				owner.set_vertical_velocity(
					-skill.hop_height / maxf(skill.hop_down_time, 0.001)
				)
		CombatEnums.SkillPhase.DROP:
			owner.move_vertical(
				-skill.hop_height / maxf(skill.hop_down_time, 0.001), delta
			)
			timer -= delta
			if owner.body.is_on_floor() or timer <= 0.0:
				_enter_slam_impact()
		CombatEnums.SkillPhase.DIVE:
			owner.move_vertical(-skill.dive_speed, delta)
			if owner.body.is_on_floor():
				_enter_slam_impact()
		CombatEnums.SkillPhase.IMPACT:
			timer -= delta
			owner.plant_and_fall(delta)
			if timer <= 0.0:
				phase = CombatEnums.SkillPhase.RECOVERY
				timer = skill.recovery_time
		CombatEnums.SkillPhase.RECOVERY:
			timer -= delta
			owner.plant_and_fall(delta)
			if timer <= 0.0:
				finish()


func _enter_slam_impact() -> void:
	phase = CombatEnums.SkillPhase.IMPACT
	timer = skill.active_time
	owner.set_velocity(Vector3.ZERO)
	perform_hit()


func _slam_hit() -> void:
	var report: Array[Dictionary] = owner.query_skill(
		skill, dir, owner.enemy_targets()
	)
	var hit_any := false
	for enemy in owner.line_of_sight_targets(report):
		apply_hit(enemy, dir)
		hit_any = true
	if hit_any:
		owner.register_hit(skill.hit_kind)


# --- Shots -----------------------------------------------------------------

func _single_shot_start(vertical_velocity: float) -> void:
	dir = owner.aim_forward_3d()
	owner.fire_skill_arrow(skill, weapon)
	if skill.launch_distance > 0.0:
		phase = CombatEnums.SkillPhase.LAUNCH
		timer = skill.launch_duration
		launch_dir = -owner.flat_aim_forward()
		var speed := skill.launch_distance / maxf(skill.launch_duration, 0.001)
		owner.set_velocity(
			Vector3(launch_dir.x * speed, vertical_velocity, launch_dir.z * speed)
		)
	else:
		phase = CombatEnums.SkillPhase.ACTIVE
		timer = skill.active_time


func _shot_cancelable() -> bool:
	return phase == CombatEnums.SkillPhase.RECOVERY


func _single_shot_tick(delta: float) -> void:
	timer -= delta

	if phase == CombatEnums.SkillPhase.LAUNCH:
		if owner.body.is_on_floor():
			owner.move_preserve_planar(-0.5, delta)
		else:
			owner.move_preserve_planar_gravity(delta)
		if timer <= 0.0:
			owner.stop_planar()
			if skill.recovery_time > 0.0:
				phase = CombatEnums.SkillPhase.RECOVERY
				timer = skill.recovery_time
			else:
				finish()
		return

	owner.plant_and_fall(delta)
	if timer > 0.0:
		return
	if phase == CombatEnums.SkillPhase.ACTIVE:
		phase = CombatEnums.SkillPhase.RECOVERY
		timer = skill.recovery_time
	elif phase == CombatEnums.SkillPhase.RECOVERY:
		finish()


func _burst_start(_vertical_velocity: float) -> void:
	phase = CombatEnums.SkillPhase.BURST
	timer = 0.0
	shots_fired = 1
	shot_timer = skill.shot_interval
	owner.fire_skill_arrow(skill, weapon)


func _burst_tick(delta: float) -> void:
	if phase == CombatEnums.SkillPhase.BURST:
		shot_timer -= delta
		while shot_timer <= 0.0 and shots_fired < skill.projectile_count:
			owner.fire_skill_arrow(skill, weapon)
			shots_fired += 1
			shot_timer += skill.shot_interval
		if shots_fired >= skill.projectile_count:
			phase = CombatEnums.SkillPhase.RECOVERY
			timer = skill.recovery_time
		owner.move_skill_strafe(delta)
		return

	timer -= delta
	owner.move_skill_strafe(delta)
	if timer <= 0.0:
		finish()


# --- Hit handlers ----------------------------------------------------------

func _radial_hit() -> void:
	var hit_any := false
	var report: Array[Dictionary] = owner.query_skill(
		skill, dir, owner.enemy_targets()
	)
	for enemy in owner.line_of_sight_targets(report):
		var hit_dir: Vector3 = owner.flat_dir_to(enemy.global_position)
		apply_hit(enemy, hit_dir)
		hit_any = true
	if hit_any:
		owner.register_hit(skill.hit_kind)


func _overhead_hit() -> void:
	var report: Array[Dictionary] = owner.query_skill(
		skill, dir, owner.enemy_targets()
	)
	var candidates: Array = owner.line_of_sight_targets(report)
	target = owner.best_aim_target(candidates, skill.aim_assist_radius)
	if target != null:
		var hit_dir: Vector3 = owner.flat_dir_to(target.global_position)
		apply_hit(target, hit_dir)
		if skill.weakness_duration > 0.0 and target.has_method("apply_weakness"):
			target.apply_weakness(skill.weakness_duration)
		owner.register_hit(skill.hit_kind)


func _charged_arc_hit() -> void:
	var hit_any := false
	var report: Array[Dictionary] = owner.query_skill(
		skill, dir, owner.enemy_targets()
	)
	for enemy in owner.line_of_sight_targets(report):
		var hit_dir: Vector3 = owner.flat_dir_to(enemy.global_position)
		apply_hit(enemy, hit_dir)
		hit_any = true
	if hit_any:
		owner.register_hit(skill.hit_kind)


func _pierce_hit() -> void:
	owner.fire_skill_arrow(skill, weapon)


func _storm_start(_vertical_velocity: float) -> void:
	owner.start_storm_aim(slot, skill)
