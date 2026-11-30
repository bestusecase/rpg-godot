extends CharacterBody3D

## Shared melee enemy for the combat prototype. Stats are overridden per
## instance in arena.tscn (grunts vs the brute).

signal died

enum State { CHASE, WINDUP, ACTIVE, RECOVER, STUN, CARRIED, DEAD }

const WEAPON_REST := Vector3(0.35, 0.0, -0.45)

@export_group("Stats")
@export var max_health: float = 80.0
@export var move_speed: float = 3.6
@export var damage: float = 16.0
@export var attack_range: float = 1.8
@export var windup_time: float = 0.45
@export var active_time: float = 0.12
@export var recovery_time: float = 0.6
@export var attack_interval: float = 1.0
@export var gravity: float = 22.0

@export_group("Archetype")
@export var is_brute: bool = false
@export var light_stun_immune: bool = false
@export var body_height: float = 1.5
@export var body_radius: float = 0.35
@export var body_color: Color = Color(0.62, 0.24, 0.19)
@export var weapon_length: float = 0.7
@export var carried_release_stun: float = 0.8

@onready var collision_shape: CollisionShape3D = $CollisionShape3D
@onready var visual: Node3D = $Visual
@onready var body_mesh: MeshInstance3D = $Visual/Body
@onready var facing_mesh: MeshInstance3D = $Visual/Facing
@onready var weapon_pivot: Node3D = $Visual/WeaponPivot
@onready var weapon_mesh: MeshInstance3D = $Visual/WeaponPivot/Weapon

var health: float
var state := State.CHASE
var state_timer := 0.0
var attack_cd := 0.0
var target: Node3D
var knockback := Vector3.ZERO
var weakness_time := 0.0

var _dead := false
var _body_mat: StandardMaterial3D
var _weapon_mat: StandardMaterial3D
var _health_bar: Sprite3D
var _health_fill: Sprite3D
var _weak_label: Label3D
var _bar_width := 90.0
var _flash_token := 0
var _weapon_tween: Tween


func _ready() -> void:
	health = max_health
	attack_cd = randf_range(0.2, 0.7)
	target = get_tree().get_first_node_in_group("player")
	_setup_visuals()
	_setup_health_bar()
	_setup_weakness_label()


func _setup_visuals() -> void:
	var shape := CapsuleShape3D.new()
	shape.radius = body_radius
	shape.height = body_height
	collision_shape.shape = shape
	collision_shape.position = Vector3(0.0, body_height * 0.5, 0.0)

	var capsule := CapsuleMesh.new()
	capsule.radius = body_radius
	capsule.height = body_height
	body_mesh.mesh = capsule
	body_mesh.position = Vector3(0.0, body_height * 0.5, 0.0)

	_body_mat = StandardMaterial3D.new()
	_body_mat.albedo_color = body_color
	_body_mat.roughness = 0.8
	body_mesh.material_override = _body_mat

	var face_box := BoxMesh.new()
	face_box.size = Vector3(body_radius * 0.8, 0.12, body_radius * 0.55)
	facing_mesh.mesh = face_box
	facing_mesh.position = Vector3(0.0, body_height * 0.72, -(body_radius + 0.02))
	var face_mat := StandardMaterial3D.new()
	face_mat.albedo_color = body_color.lightened(0.4)
	facing_mesh.material_override = face_mat

	var weapon_box := BoxMesh.new()
	weapon_box.size = Vector3(0.12, weapon_length, 0.12)
	weapon_mesh.mesh = weapon_box
	weapon_mesh.position = Vector3(0.0, weapon_length * 0.5, 0.0)

	_weapon_mat = StandardMaterial3D.new()
	_weapon_mat.albedo_color = Color(0.45, 0.46, 0.5)
	_weapon_mat.metallic = 0.7
	_weapon_mat.roughness = 0.35
	weapon_mesh.material_override = _weapon_mat

	weapon_pivot.position = Vector3(body_radius * 0.95, body_height * 0.58, 0.0)
	weapon_pivot.rotation = WEAPON_REST


func _setup_health_bar() -> void:
	var texture := _white_texture()
	_bar_width = 140.0 if is_brute else 90.0
	var bar_height := 12.0 if is_brute else 9.0

	_health_bar = Sprite3D.new()
	_health_bar.texture = texture
	_health_bar.pixel_size = 0.01
	_health_bar.scale = Vector3(_bar_width, bar_height, 1.0)
	_health_bar.position = Vector3(0.0, body_height + 0.38, 0.0)
	_health_bar.modulate = Color(0.03, 0.03, 0.04, 0.9)
	_health_bar.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_health_bar.shaded = false
	_health_bar.no_depth_test = true
	_health_bar.render_priority = 2
	add_child(_health_bar)

	_health_fill = Sprite3D.new()
	_health_fill.texture = texture
	_health_fill.pixel_size = 0.01
	_health_fill.scale = Vector3(_bar_width, bar_height - 3.0, 1.0)
	_health_fill.position = Vector3(0.0, body_height + 0.38, 0.0)
	_health_fill.modulate = Color(0.36, 0.86, 0.36)
	_health_fill.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_health_fill.shaded = false
	_health_fill.no_depth_test = true
	_health_fill.render_priority = 3
	add_child(_health_fill)
	_update_health_bar()


func _white_texture() -> ImageTexture:
	var image := Image.create_empty(1, 1, false, Image.FORMAT_RGBA8)
	image.set_pixel(0, 0, Color.WHITE)
	return ImageTexture.create_from_image(image)


func _setup_weakness_label() -> void:
	_weak_label = Label3D.new()
	_weak_label.text = ""
	_weak_label.font_size = 32
	_weak_label.pixel_size = 0.01
	_weak_label.modulate = Color(0.78, 0.58, 1.0, 1.0)
	_weak_label.outline_modulate = Color(0.05, 0.02, 0.09, 0.9)
	_weak_label.outline_size = 6
	_weak_label.position = Vector3(0.0, body_height + 0.62, 0.0)
	_weak_label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_weak_label.no_depth_test = true
	_weak_label.render_priority = 4
	_weak_label.visible = false
	add_child(_weak_label)


func _tick_weakness(delta: float) -> void:
	if weakness_time <= 0.0:
		return
	weakness_time = maxf(weakness_time - delta, 0.0)
	_update_weakness_label()


func _update_weakness_label() -> void:
	if _weak_label == null:
		return
	var active := weakness_time > 0.0 and not _dead
	_weak_label.visible = active
	if active:
		_weak_label.text = "WEAK %.1fs" % weakness_time


func apply_weakness(duration: float) -> void:
	if _dead or duration <= 0.0:
		return
	weakness_time += duration
	_update_weakness_label()


func _physics_process(delta: float) -> void:
	_tick_weakness(delta)
	if state == State.DEAD or state == State.CARRIED:
		return

	if target == null or not is_instance_valid(target):
		target = get_tree().get_first_node_in_group("player")

	attack_cd = maxf(attack_cd - delta, 0.0)

	if is_on_floor():
		velocity.y = -0.5
	else:
		velocity.y = maxf(velocity.y - gravity * delta, -40.0)

	match state:
		State.STUN:
			_tick_stun(delta)
		State.WINDUP:
			_tick_windup(delta)
		State.ACTIVE:
			_tick_active(delta)
		State.RECOVER:
			_tick_recover(delta)
		State.CHASE:
			_tick_chase(delta)

	move_and_slide()


func _tick_chase(delta: float) -> void:
	if not _target_is_alive():
		velocity.x = move_toward(velocity.x, 0.0, 20.0 * delta)
		velocity.z = move_toward(velocity.z, 0.0, 20.0 * delta)
		return

	var dir := _flat_dir_to_target()
	var distance := _flat_distance_to_target()

	_face_dir(dir)

	if distance <= attack_range and attack_cd <= 0.0:
		_start_windup()
		return

	if distance > attack_range * 0.92:
		var push := _separation()
		var desired := dir * move_speed + push * 2.5
		desired.y = 0.0
		desired = desired.limit_length(move_speed)
		velocity.x = move_toward(velocity.x, desired.x, 18.0 * delta)
		velocity.z = move_toward(velocity.z, desired.z, 18.0 * delta)
	else:
		velocity.x = move_toward(velocity.x, 0.0, 20.0 * delta)
		velocity.z = move_toward(velocity.z, 0.0, 20.0 * delta)


func _tick_windup(delta: float) -> void:
	velocity.x = 0.0
	velocity.z = 0.0
	if _target_is_alive():
		_face_dir(_flat_dir_to_target())
	state_timer -= delta
	if state_timer <= 0.0:
		state = State.ACTIVE
		state_timer = active_time
		_strike()
		_swing_weapon()
		_set_telegraph(false)


func _tick_active(delta: float) -> void:
	velocity.x = 0.0
	velocity.z = 0.0
	state_timer -= delta
	if state_timer <= 0.0:
		state = State.RECOVER
		state_timer = recovery_time


func _tick_recover(delta: float) -> void:
	velocity.x = 0.0
	velocity.z = 0.0
	state_timer -= delta
	if state_timer <= 0.0:
		state = State.CHASE
		attack_cd = attack_interval


func _tick_stun(delta: float) -> void:
	velocity.x = knockback.x
	velocity.z = knockback.z
	knockback = knockback.move_toward(Vector3.ZERO, 30.0 * delta)
	state_timer -= delta
	if state_timer <= 0.0:
		state = State.CHASE
		attack_cd = minf(attack_cd, 0.25)
		_apply_body_color()
		weapon_pivot.rotation = WEAPON_REST


func _start_windup() -> void:
	state = State.WINDUP
	state_timer = windup_time
	velocity.x = 0.0
	velocity.z = 0.0
	_set_telegraph(true)
	_raise_weapon()


func _strike() -> void:
	if not _target_is_alive():
		return
	var dir := _flat_dir_to_target()
	var distance := _flat_distance_to_target()
	var facing := -visual.global_transform.basis.z
	facing.y = 0.0
	facing = facing.normalized()

	if distance <= attack_range + 0.45 and facing.dot(dir) >= 0.0:
		target.take_damage(damage, global_position)


func _separation() -> Vector3:
	var push := Vector3.ZERO
	for other in get_tree().get_nodes_in_group("enemies"):
		if other == self or not is_instance_valid(other):
			continue
		if other.state == State.DEAD or other.state == State.CARRIED:
			continue
		var away: Vector3 = global_position - other.global_position
		away.y = 0.0
		var length: float = away.length()
		if length > 0.001 and length < 1.15:
			push += away.normalized() * (1.15 - length)
	return push


func _target_is_alive() -> bool:
	if target == null or not is_instance_valid(target):
		return false
	if target.has_method("is_alive"):
		return target.is_alive()
	return true


func _flat_dir_to_target() -> Vector3:
	var dir := target.global_position - global_position
	dir.y = 0.0
	if dir.length_squared() < 0.0001:
		return Vector3.FORWARD
	return dir.normalized()


func _flat_distance_to_target() -> float:
	var offset := target.global_position - global_position
	offset.y = 0.0
	return offset.length()


func _face_dir(dir: Vector3) -> void:
	if dir.length_squared() < 0.0001:
		return
	var target_yaw := atan2(-dir.x, -dir.z)
	visual.rotation.y = lerp_angle(visual.rotation.y, target_yaw, 0.2)


func apply_hit(amount: float, stun_time: float, knockback_velocity: Vector3, kind: String) -> void:
	if _dead or state == State.CARRIED:
		return

	if weakness_time > 0.0:
		amount *= 2.0
	health = maxf(health - amount, 0.0)
	_update_health_bar()
	_flash()

	var can_stun := stun_time > 0.0
	if kind == "light" and light_stun_immune:
		can_stun = false

	if is_brute:
		knockback_velocity = Vector3.ZERO
		if kind == "dash":
			stun_time = minf(stun_time, 0.5)

	if can_stun:
		_enter_stun(stun_time, knockback_velocity)
	else:
		# Basic attacks can shove without interrupting the enemy's state.
		velocity.x += knockback_velocity.x
		velocity.z += knockback_velocity.z

	if health <= 0.0:
		_die()


func _enter_stun(duration: float, impulse: Vector3) -> void:
	var previous := state_timer if state == State.STUN else 0.0
	state = State.STUN
	state_timer = maxf(previous, duration)
	knockback = Vector3(impulse.x, 0.0, impulse.z)
	_set_telegraph(false)
	_reset_weapon()
	_apply_body_color()


func begin_carry(_carrier: Node3D) -> bool:
	if _dead or is_brute:
		return false
	if state == State.CARRIED:
		return true
	state = State.CARRIED
	collision_layer = 0
	collision_mask = 0
	velocity = Vector3.ZERO
	knockback = Vector3.ZERO
	_set_telegraph(false)
	_reset_weapon()
	_apply_body_color()
	return true


func release_from_carry(direction: Vector3, stun_time: float = -1.0) -> void:
	if _dead:
		return
	var flat := Vector3(direction.x, 0.0, direction.z)
	if flat.length_squared() > 0.001:
		flat = flat.normalized()
	knockback = flat * 7.0
	collision_layer = 4
	collision_mask = 1
	state = State.STUN
	state_timer = carried_release_stun if stun_time < 0.0 else stun_time
	_apply_body_color()


func is_alive() -> bool:
	return not _dead


func is_stunned() -> bool:
	return state == State.STUN


func _update_health_bar() -> void:
	if _health_fill == null:
		return
	var ratio := clampf(health / max_health, 0.0, 1.0)
	_health_fill.scale.x = maxf(_bar_width * ratio, 0.01)


func _flash() -> void:
	_flash_token += 1
	var token := _flash_token
	_body_mat.albedo_color = Color.WHITE
	await get_tree().create_timer(0.08, true, false, true).timeout
	if token == _flash_token and not _dead:
		_apply_body_color()


func _apply_body_color() -> void:
	if _body_mat == null:
		return
	var color := body_color
	if state == State.STUN:
		color = color.lerp(Color(0.45, 0.8, 1.0), 0.5)
	_body_mat.albedo_color = color


func _set_telegraph(on: bool) -> void:
	if _body_mat == null or _weapon_mat == null:
		return
	_body_mat.emission_enabled = on
	_body_mat.emission = Color(1.0, 0.72, 0.15)
	_body_mat.emission_energy_multiplier = 1.4 if on else 0.0
	_weapon_mat.emission_enabled = on
	_weapon_mat.emission = Color(1.0, 0.72, 0.15)
	_weapon_mat.emission_energy_multiplier = 1.4 if on else 0.0


func _raise_weapon() -> void:
	_reset_weapon()
	_weapon_tween = create_tween()
	_weapon_tween.tween_property(weapon_pivot, "rotation", Vector3(-1.9, 0.0, -0.55), windup_time)


func _swing_weapon() -> void:
	_reset_weapon()
	_weapon_tween = create_tween()
	_weapon_tween.tween_property(weapon_pivot, "rotation", Vector3(0.9, 0.0, -0.55), 0.11)
	_weapon_tween.tween_property(weapon_pivot, "rotation", WEAPON_REST, 0.35)


func _reset_weapon() -> void:
	if _weapon_tween != null and _weapon_tween.is_valid():
		_weapon_tween.kill()
	weapon_pivot.rotation = WEAPON_REST


func _die() -> void:
	if _dead:
		return
	_dead = true
	state = State.DEAD
	health = 0.0
	collision_layer = 0
	collision_mask = 0
	_set_telegraph(false)
	_reset_weapon()
	if _health_bar != null:
		_health_bar.visible = false
	if _health_fill != null:
		_health_fill.visible = false
	if _weak_label != null:
		_weak_label.visible = false
	died.emit()

	var tween := create_tween()
	tween.tween_property(visual, "scale", Vector3(0.02, 0.02, 0.02), 0.25)
	tween.parallel().tween_property(visual, "rotation:z", 0.7, 0.25)
	await tween.finished
	queue_free()
