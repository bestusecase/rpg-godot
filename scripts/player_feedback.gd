class_name PlayerFeedback
extends RefCounted

## Presentation sink for the player move set. Subscribes to domain events and
## forwards flash, weapon tweens, facing, and camera shake to the shared
## PlayerAppearance stack. It never runs simulation logic and can be omitted
## entirely by a headless or server body.

var actor: Node3D
var appearance: PlayerAppearance
var camera: Camera3D

var active_weapon: WeaponDef
var shake_time := 0.0
var shake_duration := 0.18
var shake_amplitude := 0.0


func _init(
	node: Node3D, appearance_node: PlayerAppearance, camera_node: Camera3D
) -> void:
	actor = node
	appearance = appearance_node
	camera = camera_node


## Connects the presentation layer to the move-set domain events. All calls are
## synchronous signal emissions, so ordering matches the old inline effects.
func bind(move_set: Object) -> void:
	move_set.attack_event.connect(_on_attack_event)
	move_set.skill_swing_requested.connect(_on_skill_swing)
	move_set.hit_event.connect(_on_hit)
	move_set.facing_requested.connect(_on_facing)
	move_set.weapon_changed.connect(_on_weapon_changed)
	move_set.damaged_event.connect(_on_damaged)
	move_set.died_event.connect(_on_died)


func set_weapon(weapon: WeaponDef) -> void:
	active_weapon = weapon


func update_weapon_visuals() -> void:
	appearance.show_weapon(active_weapon)


func set_facing_yaw(yaw: float) -> void:
	appearance.rotation.y = yaw


func turn_facing(dir: Vector3, delta: float) -> void:
	if dir.length_squared() < 0.0001:
		return
	var target_yaw := yaw_for_dir(dir)
	var speed: float = actor.turn_speed if actor.get("turn_speed") != null else 16.0
	appearance.rotation.y = lerp_angle(
		appearance.rotation.y, target_yaw, clampf(speed * delta, 0.0, 1.0)
	)


func yaw_for_dir(dir: Vector3) -> float:
	return atan2(-dir.x, -dir.z)


func flash_body() -> void:
	appearance.flash()


func shake(amount: float) -> void:
	shake_amplitude = maxf(shake_amplitude, amount)
	shake_duration = 0.18
	shake_time = shake_duration


func tick(delta: float) -> void:
	if shake_time > 0.0:
		shake_time = maxf(shake_time - delta, 0.0)
		var falloff := shake_time / maxf(shake_duration, 0.001)
		var amount := shake_amplitude * falloff
		camera.h_offset = randf_range(-amount, amount)
		camera.v_offset = randf_range(-amount, amount)
	else:
		camera.h_offset = 0.0
		camera.v_offset = 0.0


func _on_attack_event(index: int, _kind: String) -> void:
	play_swing(index)


func _on_skill_swing(skill: SkillDef) -> void:
	play_skill_swing(skill)


func _on_hit(kind: String) -> void:
	match kind:
		"light":
			shake(0.012)
		"finisher":
			shake(0.05)
		"dash":
			shake(0.03)
		"spin":
			shake(0.035)
		"overhead":
			shake(0.03)
		"slam":
			shake(0.05)
		"charged":
			shake(0.06)
		"arrow":
			shake(0.018)
		"burst":
			shake(0.012)
		"knockback":
			shake(0.04)
		"storm":
			pass


func _on_facing(dir: Vector3, delta: float, snap: bool) -> void:
	if dir.length_squared() < 0.0001:
		return
	if snap:
		set_facing_yaw(yaw_for_dir(dir))
	else:
		turn_facing(dir, delta)


func _on_weapon_changed(weapon: WeaponDef) -> void:
	set_weapon(weapon)
	update_weapon_visuals()


func _on_damaged() -> void:
	flash_body()
	shake(0.035)


func _on_died() -> void:
	appearance.rotation.z = PI * 0.5


func play_swing(index: int) -> void:
	appearance.play_swing(active_weapon, index)


func play_skill_swing(skill: SkillDef) -> void:
	appearance.play_skill_swing(active_weapon, skill)
