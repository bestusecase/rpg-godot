extends CharacterBody3D

## Over-the-shoulder Warrior prototype.
## LMB: three-hit combo (two fast reticle-targeted hits, one planted arc finisher)
## Shift: dodge with i-frames; hold through it to sprint
## 1: camera-aimed dash attack that carries light enemies

signal health_changed(current: float, maximum: float)
signal dash_state_changed(ratio: float, remaining: float)
signal hit_landed(kind: String)
signal hurt
signal died

enum State { NORMAL, DODGE, DASH, DEAD }
enum AttackPhase { WINDUP, ACTIVE, RECOVERY }

const ENEMY_LAYER := 4
const SWORD_REST := Vector3(-0.1, 0.0, -0.12)

@export_group("Health")
@export var max_health: float = 100.0

@export_group("Movement")
@export var walk_speed: float = 5.5
@export var sprint_speed: float = 8.0
@export var acceleration: float = 35.0
@export var air_control: float = 0.4
@export var gravity: float = 22.0
@export var mouse_sensitivity: float = 0.0028
@export var min_pitch_deg: float = -70.0
@export var max_pitch_deg: float = 75.0
@export var turn_speed: float = 16.0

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
@export var light_stun: float = 0.5
@export var finisher_stun: float = 1.0
@export var finisher_knockback: float = 10.0

@export_group("Dash Attack")
@export var dash_damage: float = 25.0
@export var dash_distance: float = 8.0
@export var dash_duration: float = 0.3
@export var dash_cooldown_time: float = 3.0
@export var dash_hit_radius: float = 1.2
@export var dash_release_stun: float = 0.8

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

var _dash_dir := Vector3.FORWARD
var _dash_timer := 0.0
var _dash_cooldown := 0.0
var _dash_hit_ids := {}
var _dash_carried: Array = []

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
	sword_pivot.rotation = SWORD_REST
	camera_yaw.position = Vector3(0.0, camera_height, 0.0)
	spring_arm.position = Vector3(shoulder_offset, 0.0, 0.0)
	camera_pitch.rotation.x = _pitch
	if DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	health_changed.emit(health, max_health)
	dash_state_changed.emit(1.0, 0.0)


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
	if state == State.DEAD:
		return

	_dash_cooldown = maxf(_dash_cooldown - delta, 0.0)
	_dodge_cooldown = maxf(_dodge_cooldown - delta, 0.0)
	_invuln_timer = maxf(_invuln_timer - delta, 0.0)
	_attack_buffer = maxf(_attack_buffer - delta, 0.0)
	_combo_grace = maxf(_combo_grace - delta, 0.0)

	if _combo_grace <= 0.0 and not _attack_active:
		_attack_index = 0

	var dash_ratio := 1.0 - (_dash_cooldown / dash_cooldown_time) if dash_cooldown_time > 0.0 else 1.0
	dash_state_changed.emit(clampf(dash_ratio, 0.0, 1.0), _dash_cooldown)

	if state == State.DASH:
		_process_dash(delta)
		return
	if state == State.DODGE:
		_process_dodge(delta)
		return

	_handle_actions()
	if state != State.NORMAL:
		return

	_update_attack(delta)
	_move(delta)


func _handle_actions() -> void:
	var move_dir := _input_dir()

	if Input.is_action_just_pressed("dodge") and is_on_floor() and _dodge_cooldown <= 0.0:
		if not (_attack_active and _attack_phase == AttackPhase.ACTIVE):
			_start_dodge(move_dir)
			return

	if Input.is_action_just_pressed("dash_attack") and _dash_cooldown <= 0.0 and not _attack_active:
		_start_dash()
		return

	if Input.is_action_just_pressed("attack") and is_on_floor():
		if _attack_active:
			_attack_buffer = input_buffer_time
		else:
			var next_index := 0
			if _combo_grace > 0.0 and _attack_index < 2:
				next_index = _attack_index + 1
			_start_attack(next_index)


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
			_perform_hit()
		AttackPhase.ACTIVE:
			_attack_phase = AttackPhase.RECOVERY
			_attack_timer = finisher_recovery if _attack_index == 2 else light_recovery
		AttackPhase.RECOVERY:
			_attack_active = false
			_combo_grace = combo_window
			if _attack_buffer > 0.0 and _attack_index < 2:
				_start_attack(_attack_index + 1)
			else:
				_attack_buffer = 0.0


func _perform_hit() -> void:
	var enemies := _enemies_in_range(finisher_range if _attack_index == 2 else light_range, -0.1 if _attack_index == 2 else 0.1)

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


func _start_dash() -> void:
	state = State.DASH
	_cancel_attack()
	# Keep the dash on the floor plane. Using the full camera vector made a
	# downward glance drive the dash straight into the ground and stop instantly.
	_dash_dir = _flat_camera_forward()
	_dash_timer = dash_duration
	_dash_cooldown = dash_cooldown_time
	_dash_hit_ids.clear()
	_dash_carried.clear()
	_invuln_timer = 0.0
	velocity = Vector3.ZERO

	visual.rotation.y = _yaw_for_dir(_dash_dir)


func _process_dash(delta: float) -> void:
	var speed := dash_distance / maxf(dash_duration, 0.001)
	var collision := move_and_collide(_dash_dir * speed * delta)
	_check_dash_hits()
	_update_carried()
	_dash_timer -= delta

	if _dash_timer <= 0.0 or collision != null:
		_finish_dash()


func _check_dash_hits() -> void:
	var hits := _enemies_in_radius(dash_hit_radius)
	var landed := false

	for enemy in hits:
		var id: int = enemy.get_instance_id()
		if _dash_hit_ids.has(id):
			continue
		_dash_hit_ids[id] = true

		enemy.apply_hit(dash_damage, dash_release_stun, _dash_dir * 4.0, "dash")
		landed = true

		if enemy.is_alive() and not enemy.is_brute:
			if enemy.begin_carry(self):
				_dash_carried.append(enemy)

	if landed:
		_register_hit("dash")


func _update_carried() -> void:
	var count := _dash_carried.size()
	for i in range(count):
		var enemy = _dash_carried[i]
		if not is_instance_valid(enemy):
			continue
		var side := camera_yaw.global_transform.basis.x
		var lateral := side * ((float(i) - (float(count) - 1.0) * 0.5) * 0.55)
		enemy.global_position = global_position + _dash_dir * (1.0 + float(i) * 0.25) + lateral


func _finish_dash() -> void:
	_release_carried()
	state = State.NORMAL
	velocity = Vector3.ZERO
	_dash_hit_ids.clear()


func _release_carried() -> void:
	for enemy in _dash_carried:
		if is_instance_valid(enemy):
			enemy.release_from_carry(_dash_dir)
	_dash_carried.clear()


func _cancel_attack() -> void:
	_attack_active = false
	_attack_index = 0
	_attack_buffer = 0.0
	_combo_grace = 0.0
	_reset_sword()


func _move(delta: float) -> void:
	var input := _input_dir()
	var target_speed := walk_speed

	if not is_on_floor():
		target_speed = walk_speed * air_control
	elif Input.is_action_pressed("dodge") and input.length_squared() > 0.001:
		target_speed = sprint_speed

	if _attack_active:
		if _attack_index < 2:
			target_speed = walk_speed * light_strafe_multiplier
		else:
			target_speed = 0.0

	var desired := input * target_speed
	var accel := acceleration if is_on_floor() else acceleration * 0.5

	if _attack_active and _attack_index == 2:
		velocity.x = 0.0
		velocity.z = 0.0
	else:
		velocity.x = move_toward(velocity.x, desired.x, accel * delta)
		velocity.z = move_toward(velocity.z, desired.z, accel * delta)

	if is_on_floor():
		velocity.y = -0.5
	else:
		velocity.y = maxf(velocity.y - gravity * delta, -40.0)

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
		var dir := _flat_dir_to(enemy.global_position)
		if forward.dot(dir) >= min_dot:
			found.append(enemy)
	return found


func _enemies_in_radius(radius: float) -> Array:
	var found: Array = []
	for hit in _shape_query(radius):
		var enemy = hit.get("collider")
		if enemy != null and enemy.has_method("apply_hit"):
			found.append(enemy)
	return found


## Picks the in-range enemy closest to the centre reticle. Falls back to the
## nearest enemy so point-blank swings still connect when the crosshair is off.
func _best_aim_target(enemies: Array) -> Node:
	if enemies.is_empty():
		return null

	var viewport_size := get_viewport().get_visible_rect().size
	var screen_center := viewport_size * 0.5
	var aim_origin := camera.project_ray_origin(screen_center)
	var aim_dir := camera.project_ray_normal(screen_center).normalized()

	var best: Node = null
	var best_perp := INF
	var best_distance := INF
	for enemy in enemies:
		var center_height: float = clampf(enemy.body_height * 0.5, 0.5, 1.2)
		var aim_point: Vector3 = enemy.global_position + Vector3.UP * center_height
		var perpendicular := _aim_perpendicular(aim_point, aim_origin, aim_dir)
		if perpendicular > aim_assist_radius + enemy.body_radius:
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
	var space := get_world_3d().direct_space_state
	var params := PhysicsShapeQueryParameters3D.new()
	var sphere := SphereShape3D.new()
	sphere.radius = radius
	params.shape = sphere
	params.transform = Transform3D(Basis(), global_position + Vector3.UP * 1.0)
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


func _reset_sword() -> void:
	if _swing_tween != null and _swing_tween.is_valid():
		_swing_tween.kill()
	sword_pivot.rotation = SWORD_REST


func _register_hit(kind: String) -> void:
	hit_landed.emit(kind)
	match kind:
		"light":
			_shake(0.012)
		"finisher":
			_shake(0.05)
		"dash":
			_shake(0.03)


func take_damage(amount: float, _from_position: Vector3 = Vector3.ZERO) -> void:
	if state == State.DEAD or _invuln_timer > 0.0:
		return

	health = maxf(health - amount, 0.0)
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


func _die() -> void:
	if state == State.DEAD:
		return
	state = State.DEAD
	_release_carried()
	_cancel_attack()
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
