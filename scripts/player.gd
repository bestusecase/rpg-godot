extends CharacterBody3D

## Over-the-shoulder Warrior prototype.
## LMB: three-hit combo (two fast reticle-targeted hits, one planted arc finisher)
## Shift: dodge with i-frames; hold through it to sprint
## 1-5: data-driven weapon skills from the equipped WeaponSkillSet

signal health_changed(current: float, maximum: float)
signal skill_state_changed(ratios: Array[float], remaining: Array[float])
signal skill_set_changed(new_set: WeaponSkillSet)
signal hit_landed(kind: String)
signal hurt
signal died

enum State { NORMAL, DODGE, SKILL, DEAD }
enum AttackPhase { WINDUP, ACTIVE, RECOVERY }
enum SkillPhase { WINDUP, CHARGE, ACTIVE, RECOVERY, HOP_UP, DROP, DIVE, IMPACT }

const ENEMY_LAYER := 4
const WORLD_LAYER := 1
const CARRY_GEOMETRY_LIFT := 0.02
## How far a carried enemy may be lifted onto geometry under the carry spot.
## Covers every stair ramp slope; taller walls, pillars, and cliff faces hold
## the enemy back instead of popping it on top of them.
const CARRY_RAISE_LIMIT := 1.25
const SWORD_REST := Vector3(-0.1, 0.0, -0.12)
const SLAM_BOX_HEIGHT := 3.0
const CHEST_HEIGHT := 1.0
const AIR_SLASH_CHEST_HEIGHT := 1.1
const LIGHT_MIN_DOT := 0.1
const FINISHER_MIN_DOT := -0.1

@export_group("Health")
@export var max_health: float = 100.0

@export_group("Regen")
## Seconds without dealing or taking damage before health regenerates.
@export var regen_delay: float = 10.0
## Health restored per second once regeneration begins.
@export var regen_per_second: float = 10.0

@export_group("Skills")
@export var skill_set: WeaponSkillSet:
	set(value):
		skill_set = value
		if is_node_ready():
			_init_skill_cooldowns()
			_emit_skill_state()
			skill_set_changed.emit(skill_set)

@export_group("Movement")
@export var walk_speed: float = 5.5
@export var sprint_speed: float = 8.0
@export var acceleration: float = 35.0
@export var air_control: float = 0.4
@export var air_drag: float = 2.0
@export var gravity: float = 22.0
@export var mouse_sensitivity: float = 0.0028
@export var min_pitch_deg: float = -70.0
@export var max_pitch_deg: float = 75.0
@export var turn_speed: float = 16.0

@export_group("Jump")
## Apex of the first jump from the ground.
@export var jump_height: float = 1.6
## Extra apex added by the single midair jump.
@export var air_jump_height: float = 1.25
@export var coyote_time: float = 0.1
@export var jump_buffer_time: float = 0.1

@export_group("Camera")
## The yaw/pitch pivot sits on the character so it never drifts across the
## screen while turning. The shoulder offset is applied to the arm instead.
@export var camera_height: float = 1.65
@export var shoulder_offset: float = 0.75

@export_group("Dodge")
@export var dodge_distance: float = 4.0
@export var dodge_duration: float = 0.25
@export var dodge_iframes: float = 0.35
@export var dodge_cooldown_time: float = 0.5

@export_group("Combo")
@export var light1_damage: float = 12.0
@export var light2_damage: float = 14.0
@export var finisher_damage: float = 35.0
@export var light_range: float = 2.4
@export var finisher_range: float = 3.2
## How far from the centre reticle an enemy can be and still count as aimed at.
@export var aim_assist_radius: float = 0.9
@export var light_windup: float = 0.12
@export var light_active: float = 0.10
@export var light_recovery: float = 0.25
@export var finisher_windup: float = 0.35
@export var finisher_active: float = 0.12
@export var finisher_recovery: float = 0.45
@export var light_strafe_multiplier: float = 0.6
@export var combo_window: float = 0.6
@export var input_buffer_time: float = 0.3
## Basic attacks deal damage and knockback but never stun. Weapon skills are
## the only attacks that interrupt enemy actions.
@export var light_stun: float = 0.0
@export var finisher_stun: float = 0.0
@export var finisher_knockback: float = 10.0
## Player melee attacks only reach targets within this vertical gap.
@export var vertical_hit_band: float = 1.2

@export_group("Air Slash")
@export var air_slash_damage: float = 12.0
## The air slash is part of the basic LMB kit, so it never stuns.
@export var air_slash_stun: float = 0.0
@export var air_slash_knockback: float = 2.5
@export var air_slash_range: float = 2.8
@export var air_slash_arc_degrees: float = 130.0
@export var air_slash_windup: float = 0.12
@export var air_slash_active: float = 0.10
@export var air_slash_recovery: float = 0.25

@onready var hit_zone: HitZone = $HitZone
@onready var visual: Node3D = $Visual
@onready var body_mesh: MeshInstance3D = $Visual/Body
@onready var facing_mesh: MeshInstance3D = $Visual/Facing
@onready var sword_pivot: Node3D = $Visual/SwordPivot
@onready var sword_mesh: MeshInstance3D = $Visual/SwordPivot/Sword
@onready var camera_yaw: Node3D = $CameraYaw
@onready var camera_pitch: Node3D = $CameraYaw/CameraPitch
@onready var spring_arm: SpringArm3D = $CameraYaw/CameraPitch/SpringArm3D
@onready var camera: Camera3D = $CameraYaw/CameraPitch/SpringArm3D/Camera3D

var health: float
var state := State.NORMAL
## Time since the last hit dealt or received. Health regenerates once this
## exceeds regen_delay.
var _combat_timer := 0.0

var _pitch := 0.0
var _dodge_dir := Vector3.ZERO
var _dodge_timer := 0.0
var _dodge_cooldown := 0.0
var _invuln_timer := 0.0

var _attack_active := false
var _attack_index := 0
var _attack_phase := AttackPhase.WINDUP
var _attack_timer := 0.0
var _attack_buffer := 0.0
var _combo_grace := 0.0

var _air_jumps_left := 1
var _coyote_timer := 0.0
var _jump_buffer := 0.0
var _jump_launch_pending := false

var _air_slash_available := true
var _air_slash_active := false
var _air_slash_phase := AttackPhase.WINDUP
var _air_slash_timer := 0.0
var _air_slash_dir := Vector3.FORWARD

var _skill_cooldowns: Array[float] = []
var _active_skill_slot := -1
var _active_skill: SkillDef
var _skill_phase := SkillPhase.WINDUP
var _skill_timer := 0.0
var _skill_dir := Vector3.FORWARD
var _dash_distance_left := 0.0
var _skill_target: Node3D
var _skill_hit_ids := {}
var _skill_carried: Array = []

var _hit_zone_kind := ""
var _swing_tween: Tween
var _body_mat: StandardMaterial3D
var _base_body_color := Color(0.30, 0.45, 0.72)
var _flash_timer := 0.0
var _shake_time := 0.0
var _shake_duration := 0.18
var _shake_amplitude := 0.0


func _ready() -> void:
	health = max_health
	_setup_visuals()
	_init_skill_cooldowns()
	sword_pivot.rotation = SWORD_REST
	camera_yaw.position = Vector3(0.0, camera_height, 0.0)
	spring_arm.position = Vector3(shoulder_offset, 0.0, 0.0)
	camera_pitch.rotation.x = _pitch
	if DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	health_changed.emit(health, max_health)
	_emit_skill_state()


func _init_skill_cooldowns() -> void:
	_skill_cooldowns.clear()
	if skill_set == null:
		return
	_skill_cooldowns.resize(skill_set.skills.size())
	_skill_cooldowns.fill(0.0)


func _setup_visuals() -> void:
	_body_mat = StandardMaterial3D.new()
	_body_mat.albedo_color = _base_body_color
	_body_mat.metallic = 0.25
	_body_mat.roughness = 0.55
	body_mesh.material_override = _body_mat

	var facing_mat := StandardMaterial3D.new()
	facing_mat.albedo_color = Color(0.92, 0.75, 0.30)
	facing_mat.roughness = 0.4
	facing_mesh.material_override = facing_mat

	var sword_mat := StandardMaterial3D.new()
	sword_mat.albedo_color = Color(0.78, 0.82, 0.9)
	sword_mat.metallic = 0.85
	sword_mat.roughness = 0.25
	sword_mesh.material_override = sword_mat


func _unhandled_input(event: InputEvent) -> void:
	if event.is_action_pressed("ui_cancel") and state != State.DEAD:
		get_viewport().set_input_as_handled()
		if Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
			Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		else:
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
		return

	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED and state != State.DEAD:
		camera_yaw.rotate_y(-event.relative.x * mouse_sensitivity)
		_pitch = clampf(
			_pitch - event.relative.y * mouse_sensitivity,
			deg_to_rad(min_pitch_deg),
			deg_to_rad(max_pitch_deg)
		)
		camera_pitch.rotation.x = _pitch


func _process(delta: float) -> void:
	if _flash_timer > 0.0:
		_flash_timer -= delta
		if _flash_timer <= 0.0 and _body_mat != null:
			_body_mat.albedo_color = _base_body_color

	if _shake_time > 0.0:
		_shake_time = maxf(_shake_time - delta, 0.0)
		var falloff := _shake_time / maxf(_shake_duration, 0.001)
		var amount := _shake_amplitude * falloff
		camera.h_offset = randf_range(-amount, amount)
		camera.v_offset = randf_range(-amount, amount)
	else:
		camera.h_offset = 0.0
		camera.v_offset = 0.0


func _physics_process(delta: float) -> void:
	_sync_hit_zone()
	if state == State.DEAD:
		return

	_dodge_cooldown = maxf(_dodge_cooldown - delta, 0.0)
	_invuln_timer = maxf(_invuln_timer - delta, 0.0)
	_attack_buffer = maxf(_attack_buffer - delta, 0.0)
	_combo_grace = maxf(_combo_grace - delta, 0.0)
	_jump_buffer = maxf(_jump_buffer - delta, 0.0)
	_tick_skill_cooldowns(delta)
	_emit_skill_state()
	_tick_regen(delta)

	if is_on_floor():
		_coyote_timer = coyote_time
		_air_jumps_left = 1
		_air_slash_available = true
	else:
		_coyote_timer = maxf(_coyote_timer - delta, 0.0)

	if _combo_grace <= 0.0 and not _attack_active:
		_attack_index = 0

	if state == State.SKILL:
		_process_skill(delta)
		return
	if state == State.DODGE:
		_process_dodge(delta)
		return

	_handle_actions()
	if state != State.NORMAL:
		return

	_update_attack(delta)
	_update_air_slash(delta)
	_move(delta)


## Visibility and shape are derived from the live phase every physics tick so
## cancels, stuns, carries, death, and overlapping attack windows can never leave
## a stale or mismatched volume behind.
func _sync_hit_zone() -> void:
	var kind := _active_hit_zone_kind()
	if kind == "":
		_hit_zone_kind = ""
		hit_zone.hide_zone()
		return
	if kind != _hit_zone_kind:
		_hit_zone_kind = kind
		_configure_hit_zone(kind)
	hit_zone.visible = true


## One volume per actor means an overlapping air slash and ground combo must
## agree on which active window owns the visual. The ground attack wins because
## it can only begin after the air slash has started.
func _active_hit_zone_kind() -> String:
	if state == State.DEAD:
		return ""
	if _attack_active and _attack_phase == AttackPhase.ACTIVE:
		return "attack_finisher" if _attack_index == 2 else "attack_light"
	if _air_slash_active and _air_slash_phase == AttackPhase.ACTIVE:
		return "air_slash"
	if state == State.SKILL and _active_skill != null:
		match _active_skill.behavior:
			SkillDef.Behavior.JUMP_SLAM:
				return "slam" if _skill_phase == SkillPhase.IMPACT else ""
			_:
				return "skill" if _skill_phase == SkillPhase.ACTIVE else ""
	return ""


func _configure_hit_zone(kind: String) -> void:
	match kind:
		"attack_light":
			hit_zone.show_sphere(
				light_range,
				CHEST_HEIGHT,
				rad_to_deg(acos(LIGHT_MIN_DOT)) * 2.0,
				_attack_forward(),
				vertical_hit_band
			)
		"attack_finisher":
			hit_zone.show_sphere(
				finisher_range,
				CHEST_HEIGHT,
				rad_to_deg(acos(FINISHER_MIN_DOT)) * 2.0,
				_attack_forward(),
				vertical_hit_band
			)
		"air_slash":
			hit_zone.show_cone(
				air_slash_range,
				AIR_SLASH_CHEST_HEIGHT,
				air_slash_arc_degrees,
				_air_slash_dir
			)
		"slam":
			hit_zone.show_box(
				_active_skill.line_width,
				SLAM_BOX_HEIGHT,
				_active_skill.line_length,
				_active_skill.line_offset,
				_skill_dir,
				vertical_hit_band,
				CHEST_HEIGHT
			)
		"skill":
			match _active_skill.behavior:
				SkillDef.Behavior.DASH:
					hit_zone.show_sphere(
						_active_skill.dash_hit_radius,
						CHEST_HEIGHT,
						180.0,
						_skill_dir,
						vertical_hit_band
					)
				SkillDef.Behavior.RADIAL:
					hit_zone.show_sphere(
						_active_skill.radius,
						CHEST_HEIGHT,
						360.0,
						_skill_dir,
						vertical_hit_band
					)
				SkillDef.Behavior.OVERHEAD:
					hit_zone.show_sphere(
						_active_skill.range,
						CHEST_HEIGHT,
						360.0,
						_skill_dir,
						vertical_hit_band
					)
				SkillDef.Behavior.CHARGED_ARC:
					hit_zone.show_sphere(
						_active_skill.range,
						CHEST_HEIGHT,
						_active_skill.arc_degrees,
						_skill_dir,
						vertical_hit_band
					)


func _tick_skill_cooldowns(delta: float) -> void:
	for i in range(_skill_cooldowns.size()):
		_skill_cooldowns[i] = maxf(_skill_cooldowns[i] - delta, 0.0)


func _emit_skill_state() -> void:
	skill_state_changed.emit(get_skill_ratios(), get_skill_remaining())


## After regen_delay seconds without a hit dealt or received, restores health
## at regen_per_second until full. Damage taken and hits landed reset the timer.
func _tick_regen(delta: float) -> void:
	if health >= max_health:
		return
	_combat_timer += delta
	if _combat_timer < regen_delay:
		return
	health = minf(health + regen_per_second * delta, max_health)
	health_changed.emit(health, max_health)


func get_skill_ratios() -> Array[float]:
	var ratios: Array[float] = []
	for i in range(_skill_cooldowns.size()):
		var remaining := _skill_cooldowns[i]
		var skill := _skill_at(i)
		if skill == null or skill.cooldown <= 0.0:
			ratios.append(1.0)
		else:
			ratios.append(clampf(1.0 - remaining / skill.cooldown, 0.0, 1.0))
	return ratios


func get_skill_remaining() -> Array[float]:
	var remaining: Array[float] = []
	for value in _skill_cooldowns:
		remaining.append(value)
	return remaining


func _skill_at(slot: int) -> SkillDef:
	if skill_set == null or slot < 0 or slot >= skill_set.skills.size():
		return null
	return skill_set.skills[slot]


func _handle_actions() -> void:
	var move_dir := _input_dir()

	if Input.is_action_just_pressed("jump") and _jump_input_allowed():
		_jump_buffer = jump_buffer_time
	if _try_jump():
		return

	if Input.is_action_just_pressed("dodge") and is_on_floor() and _dodge_cooldown <= 0.0:
		if not (_attack_active and _attack_phase == AttackPhase.ACTIVE):
			_start_dodge(move_dir)
			return

	if _try_start_skill():
		return

	if Input.is_action_just_pressed("attack"):
		if is_on_floor():
			if _attack_active:
				_attack_buffer = input_buffer_time
			else:
				var next_index := 0
				if _combo_grace > 0.0 and _attack_index < 2:
					next_index = _attack_index + 1
				_start_attack(next_index)
		elif _try_start_air_slash():
			return


func _try_jump() -> bool:
	if _jump_buffer <= 0.0 or state != State.NORMAL:
		return false
	if _is_attack_committed():
		return false

	if is_on_floor() or _coyote_timer > 0.0:
		_cancel_attack()
		_cancel_air_slash()
		velocity.y = _jump_speed(jump_height)
		_jump_buffer = 0.0
		_coyote_timer = 0.0
		_jump_launch_pending = true
		# The ground jump does not consume the midair jump.
		_air_jumps_left = 1
		return true

	if _air_jumps_left > 0:
		_cancel_attack()
		_cancel_air_slash()
		_air_jumps_left -= 1
		velocity.y = _jump_speed(air_jump_height)
		_jump_buffer = 0.0
		return true

	return false


func _jump_speed(height: float) -> float:
	return sqrt(2.0 * gravity * height)


func _jump_input_allowed() -> bool:
	return not _is_attack_committed()


func _is_attack_committed() -> bool:
	return (_attack_active and _attack_phase == AttackPhase.ACTIVE) \
		or (_air_slash_active and _air_slash_phase == AttackPhase.ACTIVE)


func _try_start_air_slash() -> bool:
	if not _air_slash_available or _air_slash_active or _attack_active:
		return false
	_air_slash_available = false
	_air_slash_active = true
	_air_slash_phase = AttackPhase.WINDUP
	_air_slash_timer = air_slash_windup
	_air_slash_dir = _camera_forward_3d()
	visual.rotation.y = _yaw_for_dir(_air_slash_dir)
	_play_swing(0)
	return true


func _update_air_slash(delta: float) -> void:
	if not _air_slash_active:
		return
	_air_slash_timer -= delta
	if _air_slash_timer > 0.0:
		return

	match _air_slash_phase:
		AttackPhase.WINDUP:
			_air_slash_phase = AttackPhase.ACTIVE
			_air_slash_timer = air_slash_active
			_sync_hit_zone()
			_perform_air_slash_hit()
		AttackPhase.ACTIVE:
			_air_slash_phase = AttackPhase.RECOVERY
			_air_slash_timer = air_slash_recovery
			_sync_hit_zone()
		AttackPhase.RECOVERY:
			_air_slash_active = false


func _cancel_air_slash() -> void:
	if not _air_slash_active:
		return
	_air_slash_active = false
	_air_slash_timer = 0.0
	_sync_hit_zone()
	_reset_sword()


func _try_start_skill() -> bool:
	if state == State.DEAD or state == State.DODGE:
		return false
	if _is_attack_committed():
		return false

	for slot in range(mini(_skill_cooldowns.size(), 5)):
		if not Input.is_action_just_pressed("skill_%d" % (slot + 1)):
			continue
		if _skill_cooldowns[slot] > 0.0:
			continue
		var skill := _skill_at(slot)
		if skill == null:
			continue
		_start_skill(slot, skill)
		return true
	return false


func _start_skill(slot: int, skill: SkillDef) -> void:
	_cancel_attack()
	_cancel_air_slash()
	_cancel_skill()
	state = State.SKILL
	_active_skill_slot = slot
	_active_skill = skill
	_skill_dir = _dash_aim_direction() if skill.behavior == SkillDef.Behavior.DASH else _flat_camera_forward()
	_skill_target = null
	_skill_hit_ids.clear()
	_skill_carried.clear()
	_skill_timer = 0.0
	_invuln_timer = 0.0
	_skill_cooldowns[slot] = skill.cooldown
	velocity = Vector3.ZERO
	visual.rotation.y = _yaw_for_dir(_skill_dir)

	match skill.behavior:
		SkillDef.Behavior.DASH:
			_skill_phase = SkillPhase.ACTIVE
			_skill_timer = skill.dash_duration
			_dash_distance_left = skill.dash_distance
		SkillDef.Behavior.JUMP_SLAM:
			if is_on_floor():
				_skill_phase = SkillPhase.HOP_UP
				_skill_timer = skill.hop_up_time
				velocity.y = skill.hop_height / maxf(skill.hop_up_time, 0.001)
			else:
				_skill_phase = SkillPhase.DIVE
				_skill_timer = 0.0
				velocity.y = -skill.dive_speed
		SkillDef.Behavior.CHARGED_ARC:
			_skill_phase = SkillPhase.CHARGE
			_skill_timer = skill.charge_time
		_:
			_skill_phase = SkillPhase.WINDUP
			_skill_timer = skill.windup_time

	if skill.behavior != SkillDef.Behavior.DASH:
		_play_skill_swing(skill)
	_sync_hit_zone()


func _process_skill(delta: float) -> void:
	if Input.is_action_just_pressed("jump") \
		and _skill_cancelable() \
		and _active_skill.behavior != SkillDef.Behavior.DASH:
		_cancel_skill()
		state = State.NORMAL
		_jump_buffer = jump_buffer_time
		_try_jump()
		return

	if Input.is_action_just_pressed("dodge") and is_on_floor() and _dodge_cooldown <= 0.0:
		if _skill_cancelable():
			_start_dodge(_input_dir())
			return

	if _skill_cancelable() and _try_start_skill():
		return

	match _active_skill.behavior:
		SkillDef.Behavior.DASH:
			_process_dash_skill(delta)
		SkillDef.Behavior.JUMP_SLAM:
			_process_jump_slam(delta)
		_:
			_process_timed_skill(delta)


func _skill_cancelable() -> bool:
	if state != State.SKILL or _active_skill == null:
		return true
	match _active_skill.behavior:
		SkillDef.Behavior.DASH:
			return false
		SkillDef.Behavior.JUMP_SLAM:
			return _skill_phase == SkillPhase.HOP_UP or _skill_phase == SkillPhase.RECOVERY
		_:
			return _skill_phase == SkillPhase.WINDUP \
				or _skill_phase == SkillPhase.CHARGE \
				or _skill_phase == SkillPhase.RECOVERY


func _process_timed_skill(delta: float) -> void:
	if _skill_phase == SkillPhase.WINDUP or _skill_phase == SkillPhase.CHARGE:
		_rotate_visual_toward(_flat_camera_forward(), delta)

	_skill_timer -= delta
	if _skill_timer <= 0.0:
		match _skill_phase:
			SkillPhase.WINDUP, SkillPhase.CHARGE:
				if _skill_phase == SkillPhase.CHARGE:
					_skill_dir = _flat_camera_forward()
				_skill_phase = SkillPhase.ACTIVE
				_skill_timer = _active_skill.active_time
				visual.rotation.y = _yaw_for_dir(_skill_dir)
				_sync_hit_zone()
				_perform_skill_hit()
			SkillPhase.ACTIVE:
				_skill_phase = SkillPhase.RECOVERY
				_skill_timer = _active_skill.recovery_time
				_sync_hit_zone()
			SkillPhase.RECOVERY:
				_finish_skill()
				return

	_plant_and_fall(delta)


func _process_dash_skill(delta: float) -> void:
	var speed := _active_skill.dash_distance / maxf(_active_skill.dash_duration, 0.001)
	var step := minf(speed * delta, _dash_distance_left)
	var motion := _skill_dir * step
	_dash_distance_left = maxf(_dash_distance_left - step, 0.0)

	# Collide-and-slide: a glancing wall or platform lip redirects the dash
	# instead of cancelling it. A head-on wall still stops forward progress.
	for _i in range(4):
		var collision := move_and_collide(motion)
		if collision == null:
			break
		var remainder := collision.get_remainder()
		if remainder.length_squared() < 0.0001:
			break
		motion = remainder.slide(collision.get_normal())
		if motion.length_squared() < 0.0001:
			break

	_check_dash_hits()
	_update_carried()
	_skill_timer -= delta

	if _skill_timer <= 0.0 or _dash_distance_left <= 0.0001:
		_finish_skill()


func _check_dash_hits() -> void:
	var hits := _enemies_in_radius(_active_skill.dash_hit_radius)
	var landed := false

	for enemy in hits:
		var id: int = enemy.get_instance_id()
		if _skill_hit_ids.has(id):
			continue
		_skill_hit_ids[id] = true

		_apply_skill_hit(enemy, _skill_dir)
		landed = true

		# The carry is independent of pitch: upward launches and downward
		# dives scoop light enemies just like flat dashes do.
		if enemy.is_alive() and not enemy.is_brute:
			if enemy.begin_carry(self):
				_skill_carried.append(enemy)

	if landed:
		_register_hit(_active_skill.hit_kind)


func _update_carried() -> void:
	var count := _skill_carried.size()
	for i in range(count):
		var enemy = _skill_carried[i]
		if not is_instance_valid(enemy):
			continue
		var side := camera_yaw.global_transform.basis.x
		var lateral := side * ((float(i) - (float(count) - 1.0) * 0.5) * 0.55)
		var desired := global_position + _skill_dir * (1.0 + float(i) * 0.25) + lateral
		# Carried enemies ride along the dash direction, so a launch, a dive,
		# a tier-edge drop, or a stair climb keeps the enemy with the player
		# instead of dropping it. The spot is only adjusted when it
		# would place the enemy inside arena geometry: a stair ramp lifts the
		# enemy onto the slope, and anything taller than the raise range
		# (walls, pillars, cliff faces) holds the enemy at its last valid
		# position until the dash moves clear. Releasing from a clear spot
		# then cannot eject the enemy through geometry.
		if _carry_spot_blocked(enemy, desired):
			var raised := _raise_carry_onto_floor(enemy, desired)
			if raised.y - desired.y > CARRY_RAISE_LIMIT or _carry_spot_blocked(enemy, raised):
				continue
			desired = raised
		enemy.global_position = desired


## When the carry spot would put the enemy inside geometry, lifts the spot
## onto the floor above it so the enemy rides a stair ramp instead of
## clipping into it. The floor is probed at the spot's centre and at the
## capsule's leading edge along the dash direction, and the higher surface
## wins: on a rising ramp the leading edge rests on the slope while the back
## floats slightly. Spots over a drop or in front of a tall wall find no
## floor within range and keep the spot where it is, so the caller's raise
## limit rejects them.
func _raise_carry_onto_floor(enemy: Node, spot: Vector3) -> Vector3:
	var forward := Vector3(_skill_dir.x, 0.0, _skill_dir.z)
	if forward.length_squared() < 0.0001:
		forward = Vector3.FORWARD
	else:
		forward = forward.normalized()
	var floor_y := -INF
	for probe_xz in [spot, spot + forward * enemy.body_radius]:
		var query := PhysicsRayQueryParameters3D.create(
			probe_xz + Vector3.UP * 2.0,
			probe_xz + Vector3.DOWN * 2.5,
			WORLD_LAYER
		)
		query.exclude = [get_rid(), enemy.get_rid()]
		var hit := get_world_3d().direct_space_state.intersect_ray(query)
		if not hit.is_empty():
			floor_y = maxf(floor_y, hit.position.y)
	if floor_y > spot.y:
		spot.y = floor_y
	return spot


## True when the enemy's capsule at the given spot overlaps world geometry.
## The test capsule is lifted a hair so resting exactly on the floor counts
## as clear, while any wall, pillar, or stair overlap still blocks the spot.
func _carry_spot_blocked(enemy: Node, spot: Vector3) -> bool:
	var params := PhysicsShapeQueryParameters3D.new()
	params.shape = enemy.collision_shape.shape
	params.transform = Transform3D(
		Basis.IDENTITY,
		spot + enemy.collision_shape.position + Vector3.UP * CARRY_GEOMETRY_LIFT
	)
	params.collision_mask = WORLD_LAYER
	params.exclude = [get_rid(), enemy.get_rid()]
	return not get_world_3d().direct_space_state.intersect_shape(params, 1).is_empty()


func _process_jump_slam(delta: float) -> void:
	var skill := _active_skill
	velocity.x = 0.0
	velocity.z = 0.0

	match _skill_phase:
		SkillPhase.HOP_UP:
			velocity.y = skill.hop_height / maxf(skill.hop_up_time, 0.001)
			move_and_slide()
			_skill_timer -= delta
			if _skill_timer <= 0.0:
				_skill_phase = SkillPhase.DROP
				_skill_timer = skill.hop_down_time
				velocity.y = -skill.hop_height / maxf(skill.hop_down_time, 0.001)
		SkillPhase.DROP:
			velocity.y = -skill.hop_height / maxf(skill.hop_down_time, 0.001)
			move_and_slide()
			_skill_timer -= delta
			if is_on_floor() or _skill_timer <= 0.0:
				_enter_slam_impact()
		SkillPhase.DIVE:
			velocity.y = -skill.dive_speed
			move_and_slide()
			if is_on_floor():
				_enter_slam_impact()
		SkillPhase.IMPACT:
			_skill_timer -= delta
			_plant_and_fall(delta)
			if _skill_timer <= 0.0:
				_skill_phase = SkillPhase.RECOVERY
				_skill_timer = skill.recovery_time
				_sync_hit_zone()
		SkillPhase.RECOVERY:
			_skill_timer -= delta
			_plant_and_fall(delta)
			if _skill_timer <= 0.0:
				_finish_skill()


func _enter_slam_impact() -> void:
	_skill_phase = SkillPhase.IMPACT
	_skill_timer = _active_skill.active_time
	velocity = Vector3.ZERO
	_sync_hit_zone()
	_perform_slam_hit()


func _perform_slam_hit() -> void:
	var skill := _active_skill
	var params := PhysicsShapeQueryParameters3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(skill.line_width, SLAM_BOX_HEIGHT, skill.line_length)
	params.shape = box
	var center := global_position \
		+ _skill_dir * (skill.line_offset + skill.line_length * 0.5) \
		+ Vector3.UP * (SLAM_BOX_HEIGHT * 0.5 - 0.5)
	params.transform = Transform3D(Basis(Vector3.UP, _yaw_for_dir(_skill_dir)), center)
	params.collision_mask = ENEMY_LAYER
	params.collide_with_bodies = true
	params.collide_with_areas = false

	var hit_any := false
	for hit in get_world_3d().direct_space_state.intersect_shape(params, 32):
		var enemy = hit.get("collider")
		if enemy == null or not enemy.has_method("apply_hit"):
			continue
		if not _in_vertical_band(enemy):
			continue
		if not _has_line_of_sight_to(enemy):
			continue
		_apply_skill_hit(enemy, _skill_dir)
		hit_any = true

	if hit_any:
		_register_hit(skill.hit_kind)


func _apply_skill_hit(enemy: Node, dir: Vector3) -> void:
	enemy.apply_hit(
		_active_skill.damage,
		_active_skill.stun_time,
		dir * _active_skill.knockback_speed,
		_active_skill.hit_kind
	)


func _perform_skill_hit() -> void:
	var skill := _active_skill
	match skill.behavior:
		SkillDef.Behavior.RADIAL:
			var hit_any := false
			for enemy in _enemies_within(skill.radius):
				var dir := _flat_dir_to(enemy.global_position)
				_apply_skill_hit(enemy, dir)
				hit_any = true
			if hit_any:
				_register_hit(skill.hit_kind)
		SkillDef.Behavior.OVERHEAD:
			_skill_target = _best_aim_target(_enemies_within(skill.range), skill.aim_assist_radius)
			if _skill_target != null:
				var dir := _flat_dir_to(_skill_target.global_position)
				_apply_skill_hit(_skill_target, dir)
				if skill.weakness_duration > 0.0 and _skill_target.has_method("apply_weakness"):
					_skill_target.apply_weakness(skill.weakness_duration)
				_register_hit(skill.hit_kind)
		SkillDef.Behavior.CHARGED_ARC:
			var min_dot := cos(deg_to_rad(skill.arc_degrees * 0.5))
			var hit_any := false
			for enemy in _enemies_within(skill.range):
				var dir := _flat_dir_to(enemy.global_position)
				if _skill_dir.dot(dir) < min_dot:
					continue
				_apply_skill_hit(enemy, dir)
				hit_any = true
			if hit_any:
				_register_hit(skill.hit_kind)


func _perform_air_slash_hit() -> void:
	var chest := global_position + Vector3.UP * AIR_SLASH_CHEST_HEIGHT
	var aim := _air_slash_dir
	var min_dot := cos(deg_to_rad(air_slash_arc_degrees * 0.5))
	var hit_any := false

	for enemy in _raw_enemies_in_radius(air_slash_range, chest):
		var point: Vector3 = enemy.get_aim_point()
		var to_enemy := point - chest
		var distance := to_enemy.length()
		if distance > air_slash_range or distance < 0.001:
			continue
		if aim.dot(to_enemy / distance) < min_dot:
			continue
		if not _has_line_of_sight_to(enemy):
			continue

		var push := Vector3(aim.x, 0.0, aim.z)
		if push.length_squared() < 0.001:
			push = _flat_dir_to(enemy.global_position)
		enemy.apply_hit(
			air_slash_damage,
			air_slash_stun,
			push.normalized() * air_slash_knockback,
			"light"
		)
		hit_any = true

	if hit_any:
		_register_hit("light")


func _plant_and_fall(delta: float) -> void:
	velocity.x = 0.0
	velocity.z = 0.0
	if is_on_floor():
		velocity.y = -0.5
	else:
		velocity.y = maxf(velocity.y - gravity * delta, -40.0)
	move_and_slide()


func _finish_skill() -> void:
	_release_carried()
	state = State.NORMAL
	velocity = Vector3.ZERO
	_clear_skill_state()
	_sync_hit_zone()


func _cancel_skill() -> void:
	_release_carried()
	_clear_skill_state()
	_sync_hit_zone()


func _clear_skill_state() -> void:
	_active_skill_slot = -1
	_active_skill = null
	_skill_target = null
	_skill_hit_ids.clear()
	_skill_phase = SkillPhase.WINDUP
	_skill_timer = 0.0
	_dash_distance_left = 0.0


func _release_carried() -> void:
	var release_stun := -1.0
	if _active_skill != null and _active_skill.behavior == SkillDef.Behavior.DASH:
		release_stun = _active_skill.dash_release_stun
	for enemy in _skill_carried:
		if is_instance_valid(enemy):
			enemy.release_from_carry(_skill_dir, release_stun)
	_skill_carried.clear()


func _start_attack(index: int) -> void:
	_attack_active = true
	_attack_index = index
	_attack_phase = AttackPhase.WINDUP
	_attack_timer = finisher_windup if index == 2 else light_windup
	_attack_buffer = 0.0
	visual.rotation.y = camera_yaw.rotation.y
	_play_swing(index)


func _update_attack(delta: float) -> void:
	if not _attack_active:
		return

	_attack_timer -= delta
	if _attack_timer > 0.0:
		return

	match _attack_phase:
		AttackPhase.WINDUP:
			_attack_phase = AttackPhase.ACTIVE
			_attack_timer = finisher_active if _attack_index == 2 else light_active
			_sync_hit_zone()
			_perform_hit()
		AttackPhase.ACTIVE:
			_attack_phase = AttackPhase.RECOVERY
			_attack_timer = finisher_recovery if _attack_index == 2 else light_recovery
			_sync_hit_zone()
		AttackPhase.RECOVERY:
			_attack_active = false
			_combo_grace = combo_window
			if _attack_buffer > 0.0 and _attack_index < 2:
				_start_attack(_attack_index + 1)
			else:
				_attack_buffer = 0.0


func _perform_hit() -> void:
	var enemies := _enemies_in_range(
		finisher_range if _attack_index == 2 else light_range,
		FINISHER_MIN_DOT if _attack_index == 2 else LIGHT_MIN_DOT
	)

	if _attack_index < 2:
		var nearest := _best_aim_target(enemies)
		if nearest != null:
			var dir := _flat_dir_to(nearest.global_position)
			var damage := light1_damage if _attack_index == 0 else light2_damage
			nearest.apply_hit(damage, light_stun, dir * 2.5, "light")
			_register_hit("light")
	else:
		var hit_any := false
		for enemy in enemies:
			var dir := _flat_dir_to(enemy.global_position)
			enemy.apply_hit(finisher_damage, finisher_stun, dir * finisher_knockback, "finisher")
			hit_any = true
		if hit_any:
			_register_hit("finisher")


func _start_dodge(move_dir: Vector3) -> void:
	state = State.DODGE
	_cancel_attack()
	_cancel_air_slash()
	_cancel_skill()
	_dodge_dir = move_dir.normalized() if move_dir.length_squared() > 0.001 else -_flat_camera_forward()
	_dodge_dir.y = 0.0
	_dodge_dir = _dodge_dir.normalized()
	_dodge_timer = dodge_duration
	_dodge_cooldown = dodge_cooldown_time
	_invuln_timer = dodge_iframes
	velocity = _dodge_dir * (dodge_distance / dodge_duration)
	visual.rotation.y = _yaw_for_dir(_dodge_dir)


func _process_dodge(delta: float) -> void:
	_dodge_timer -= delta
	velocity.y = 0.0
	move_and_slide()

	if _dodge_timer <= 0.0:
		state = State.NORMAL
		velocity = Vector3.ZERO


func _cancel_attack() -> void:
	_attack_active = false
	_attack_index = 0
	_attack_buffer = 0.0
	_combo_grace = 0.0
	_sync_hit_zone()
	_reset_sword()


func _move(delta: float) -> void:
	var input := _input_dir()
	var target_speed := walk_speed
	var current_horizontal := Vector2(velocity.x, velocity.z).length()

	if not is_on_floor():
		target_speed = maxf(walk_speed * air_control, minf(current_horizontal, sprint_speed))
	elif Input.is_action_pressed("dodge") and input.length_squared() > 0.001:
		target_speed = sprint_speed

	if _attack_active:
		if _attack_index < 2:
			target_speed = walk_speed * light_strafe_multiplier
		else:
			target_speed = 0.0

	var desired := input * target_speed
	var accel := acceleration if is_on_floor() else acceleration * 0.5
	if not is_on_floor() and input.length_squared() < 0.001:
		# Preserve jump and sprint momentum instead of braking at the walking
		# air-control rate.
		accel = air_drag

	if _attack_active and _attack_index == 2:
		velocity.x = 0.0
		velocity.z = 0.0
	else:
		velocity.x = move_toward(velocity.x, desired.x, accel * delta)
		velocity.z = move_toward(velocity.z, desired.z, accel * delta)

	if is_on_floor():
		if _jump_launch_pending:
			velocity.y = maxf(velocity.y - gravity * delta, -40.0)
		else:
			velocity.y = -0.5
	else:
		velocity.y = maxf(velocity.y - gravity * delta, -40.0)
	_jump_launch_pending = false

	# Face the reticle rather than the movement stick, so strafing keeps the
	# character aligned with the camera. Tracking stays live during windup.
	if not _attack_active or _attack_phase == AttackPhase.WINDUP:
		_rotate_visual_toward(_flat_camera_forward(), delta)

	move_and_slide()


func _input_dir() -> Vector3:
	var forward := -camera_yaw.global_transform.basis.z
	var right := camera_yaw.global_transform.basis.x
	forward.y = 0.0
	right.y = 0.0
	forward = forward.normalized()
	right = right.normalized()

	var raw := Input.get_vector("move_left", "move_right", "move_forward", "move_back")
	var dir := right * raw.x + forward * -raw.y
	dir.y = 0.0
	if dir.length_squared() > 1.0:
		dir = dir.normalized()
	return dir


func _flat_camera_forward() -> Vector3:
	var forward := -camera_yaw.global_transform.basis.z
	forward.y = 0.0
	return forward.normalized()


func _camera_forward_3d() -> Vector3:
	var forward := -camera_pitch.global_transform.basis.z
	return forward.normalized()


## Grounded dashes clamp downward pitch to flat, so looking down or straight
## ahead never drives the dash into the floor. Looking up launches. Airborne
## dashes use the full camera direction, including dives.
func _dash_aim_direction() -> Vector3:
	var dir := _camera_forward_3d()
	if is_on_floor():
		dir.y = maxf(dir.y, 0.0)
		if dir.length_squared() < 0.0001:
			dir = _flat_camera_forward()
	return dir.normalized()


func _attack_forward() -> Vector3:
	# Attacks aim down the camera's flat forward, which is also the direction
	# the character faces. The old visual-basis version lagged behind the mouse.
	return _flat_camera_forward()


func _flat_dir_to(point: Vector3) -> Vector3:
	var dir := point - global_position
	dir.y = 0.0
	if dir.length_squared() < 0.0001:
		return _attack_forward()
	return dir.normalized()


func _enemies_in_range(radius: float, min_dot: float) -> Array:
	var found: Array = []
	var forward := _attack_forward()
	var hits := _shape_query(radius)
	for hit in hits:
		var enemy = hit.get("collider")
		if enemy == null or not enemy.has_method("apply_hit"):
			continue
		if not _in_vertical_band(enemy):
			continue
		if not _has_line_of_sight_to(enemy):
			continue
		var dir := _flat_dir_to(enemy.global_position)
		if forward.dot(dir) >= min_dot:
			found.append(enemy)
	return found


func _enemies_in_radius(radius: float) -> Array:
	var found: Array = []
	for hit in _shape_query(radius):
		var enemy = hit.get("collider")
		if enemy == null or not enemy.has_method("apply_hit"):
			continue
		if not _in_vertical_band(enemy):
			continue
		if not _has_line_of_sight_to(enemy):
			continue
		found.append(enemy)
	return found


## Unfiltered sphere query, used by the air slash which aims in full 3D and
## therefore does not use the grounded vertical band.
func _raw_enemies_in_radius(radius: float, center: Vector3) -> Array:
	var found: Array = []
	for hit in _shape_query_at(center, radius):
		var enemy = hit.get("collider")
		if enemy != null and enemy.has_method("apply_hit"):
			found.append(enemy)
	return found


func _in_vertical_band(enemy: Node3D) -> bool:
	return absf(enemy.global_position.y - global_position.y) <= vertical_hit_band


## Player attacks check world geometry at strike time so cover and floors
## block damage. Enemy and player bodies live on other layers.
func _has_line_of_sight_to(enemy: Node3D) -> bool:
	var from := get_aim_point()
	var to: Vector3 = enemy.get_aim_point()
	var query := PhysicsRayQueryParameters3D.create(from, to, WORLD_LAYER)
	query.collide_with_bodies = true
	query.collide_with_areas = false
	return get_world_3d().direct_space_state.intersect_ray(query).is_empty()


## Enemies whose root is inside the radius, not merely touching the query
## sphere. Radial and arc skills use this so their listed range is the range.
func _enemies_within(radius: float) -> Array:
	var found: Array = []
	for enemy in _enemies_in_radius(radius):
		if global_position.distance_to(enemy.global_position) <= radius:
			found.append(enemy)
	return found


## Picks the in-range enemy closest to the centre reticle. Falls back to the
## nearest enemy so point-blank swings still connect when the crosshair is off.
func _best_aim_target(enemies: Array, assist_radius: float = -1.0) -> Node:
	if enemies.is_empty():
		return null

	var assist := aim_assist_radius if assist_radius < 0.0 else assist_radius
	var viewport_size := get_viewport().get_visible_rect().size
	var screen_center := viewport_size * 0.5
	var aim_origin := camera.project_ray_origin(screen_center)
	var aim_dir := camera.project_ray_normal(screen_center).normalized()

	var best: Node = null
	var best_perp := INF
	var best_distance := INF
	for enemy in enemies:
		var aim_point: Vector3 = enemy.get_aim_point()
		var perpendicular := _aim_perpendicular(aim_point, aim_origin, aim_dir)
		if perpendicular > assist + enemy.body_radius:
			continue
		var distance := global_position.distance_squared_to(enemy.global_position)
		if perpendicular < best_perp - 0.05 or (absf(perpendicular - best_perp) <= 0.05 and distance < best_distance):
			best = enemy
			best_perp = perpendicular
			best_distance = distance

	if best == null:
		for enemy in enemies:
			var distance := global_position.distance_squared_to(enemy.global_position)
			if distance < best_distance:
				best = enemy
				best_distance = distance
	return best


func _aim_perpendicular(point: Vector3, origin: Vector3, dir: Vector3) -> float:
	var to_point := point - origin
	var along := to_point.dot(dir)
	if along <= 0.0:
		return INF
	return (to_point - dir * along).length()


func _shape_query(radius: float) -> Array:
	return _shape_query_at(global_position + Vector3.UP * CHEST_HEIGHT, radius)


func _shape_query_at(center: Vector3, radius: float) -> Array:
	var space := get_world_3d().direct_space_state
	var params := PhysicsShapeQueryParameters3D.new()
	var sphere := SphereShape3D.new()
	sphere.radius = radius
	params.shape = sphere
	params.transform = Transform3D(Basis(), center)
	params.collision_mask = ENEMY_LAYER
	params.collide_with_bodies = true
	params.collide_with_areas = false
	return space.intersect_shape(params, 32)


func _rotate_visual_toward(dir: Vector3, delta: float) -> void:
	var target_yaw := _yaw_for_dir(dir)
	visual.rotation.y = lerp_angle(visual.rotation.y, target_yaw, clampf(turn_speed * delta, 0.0, 1.0))


func _yaw_for_dir(dir: Vector3) -> float:
	return atan2(-dir.x, -dir.z)


func _play_swing(index: int) -> void:
	if _swing_tween != null and _swing_tween.is_valid():
		_swing_tween.kill()
	_swing_tween = create_tween()

	var strike_time := (finisher_windup + finisher_active) if index == 2 else (light_windup + light_active)
	var recovery := finisher_recovery if index == 2 else light_recovery

	if index == 0:
		sword_pivot.rotation = Vector3(-0.2, -1.1, -0.5)
		_swing_tween.tween_property(sword_pivot, "rotation", Vector3(0.35, 1.05, 0.4), strike_time)
	elif index == 1:
		sword_pivot.rotation = Vector3(-0.2, 1.1, 0.4)
		_swing_tween.tween_property(sword_pivot, "rotation", Vector3(0.35, -1.05, -0.4), strike_time)
	else:
		sword_pivot.rotation = Vector3(1.6, 0.0, -0.2)
		_swing_tween.tween_property(sword_pivot, "rotation", Vector3(-1.25, 0.0, 0.1), strike_time)

	_swing_tween.tween_property(sword_pivot, "rotation", SWORD_REST, recovery)


func _play_skill_swing(skill: SkillDef) -> void:
	if _swing_tween != null and _swing_tween.is_valid():
		_swing_tween.kill()
	_swing_tween = create_tween()

	var strike_time := 0.2
	var recovery := 0.25
	match skill.behavior:
		SkillDef.Behavior.RADIAL:
			strike_time = skill.windup_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(0.1, -0.9, -0.6)
			_swing_tween.tween_property(sword_pivot, "rotation", Vector3(0.1, PI + 0.9, -0.6), strike_time)
		SkillDef.Behavior.OVERHEAD:
			strike_time = skill.windup_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(1.7, 0.0, -0.15)
			_swing_tween.tween_property(sword_pivot, "rotation", Vector3(-1.2, 0.0, 0.1), strike_time)
		SkillDef.Behavior.JUMP_SLAM:
			strike_time = skill.hop_up_time + skill.hop_down_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(1.9, 0.0, -0.1)
			_swing_tween.tween_property(sword_pivot, "rotation", Vector3(-1.35, 0.0, 0.05), strike_time)
		SkillDef.Behavior.CHARGED_ARC:
			strike_time = skill.charge_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(0.25, 1.15, 0.35)
			_swing_tween.tween_property(sword_pivot, "rotation", Vector3(0.1, -1.35, -0.35), strike_time)

	_swing_tween.tween_property(sword_pivot, "rotation", SWORD_REST, recovery)


func _reset_sword() -> void:
	if _swing_tween != null and _swing_tween.is_valid():
		_swing_tween.kill()
	sword_pivot.rotation = SWORD_REST


func _register_hit(kind: String) -> void:
	_combat_timer = 0.0
	hit_landed.emit(kind)
	match kind:
		"light":
			_shake(0.012)
		"finisher":
			_shake(0.05)
		"dash":
			_shake(0.03)
		"spin":
			_shake(0.035)
		"overhead":
			_shake(0.03)
		"slam":
			_shake(0.05)
		"charged":
			_shake(0.06)


func take_damage(amount: float, _from_position: Vector3 = Vector3.ZERO) -> void:
	if state == State.DEAD or _invuln_timer > 0.0:
		return

	health = maxf(health - amount, 0.0)
	_combat_timer = 0.0
	health_changed.emit(health, max_health)
	_flash_timer = 0.09
	if _body_mat != null:
		_body_mat.albedo_color = Color(1.0, 0.35, 0.3)
	_shake(0.035)
	hurt.emit()

	if health <= 0.0:
		_die()


func is_alive() -> bool:
	return state != State.DEAD


func is_attacking() -> bool:
	return _attack_active


func get_active_skill_slot() -> int:
	return _active_skill_slot


func is_carrying_enemies() -> bool:
	return not _skill_carried.is_empty()


func get_air_jumps_left() -> int:
	return _air_jumps_left


func is_air_slash_available() -> bool:
	return _air_slash_available


func is_airborne() -> bool:
	return not is_on_floor()


func get_aim_point() -> Vector3:
	return global_position + Vector3.UP * CHEST_HEIGHT


func _die() -> void:
	if state == State.DEAD:
		return
	state = State.DEAD
	_cancel_skill()
	_cancel_air_slash()
	_cancel_attack()
	hit_zone.hide_zone()
	velocity = Vector3.ZERO
	collision_layer = 0
	collision_mask = 0
	visual.rotation.z = PI * 0.5
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	died.emit()


func _shake(amount: float) -> void:
	_shake_amplitude = maxf(_shake_amplitude, amount)
	_shake_duration = 0.18
	_shake_time = _shake_duration
