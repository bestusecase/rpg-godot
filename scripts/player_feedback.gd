class_name PlayerFeedback
extends RefCounted

## Presentation sink for the player move set. Subscribes to domain events and
## owns flash, camera shake, weapon tweens, and visual facing. It never runs
## simulation logic and can be omitted entirely by a headless or server body.

const SWORD_REST := Vector3(-0.1, 0.0, -0.12)
const BOW_REST := Vector3(0.0, 0.0, 0.0)

var actor: Node3D
var visual: Node3D
var sword_pivot: Node3D
var bow_pivot: Node3D
var camera: Camera3D
var body_mat: StandardMaterial3D
var swing_tween: Tween

var active_weapon: WeaponDef
var base_body_color := Color(0.30, 0.45, 0.72)
var flash_timer := 0.0
var shake_time := 0.0
var shake_duration := 0.18
var shake_amplitude := 0.0


func _init(
	node: Node3D,
	visual_node: Node3D,
	sword_node: Node3D,
	bow_node: Node3D,
	camera_node: Camera3D,
	body_material: StandardMaterial3D
) -> void:
	actor = node
	visual = visual_node
	sword_pivot = sword_node
	bow_pivot = bow_node
	camera = camera_node
	body_mat = body_material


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


func set_body_color(color: Color) -> void:
	base_body_color = color
	if body_mat != null:
		body_mat.albedo_color = color


func update_weapon_visuals() -> void:
	var style := active_weapon.visual_style if active_weapon != null \
		else WeaponDef.VisualStyle.NONE
	var bow_equipped := style == WeaponDef.VisualStyle.BOW
	var armed := style != WeaponDef.VisualStyle.NONE
	sword_pivot.visible = armed and not bow_equipped
	if bow_pivot != null:
		bow_pivot.visible = bow_equipped
	reset_weapon_visual()


func reset_weapon_visual() -> void:
	if swing_tween != null and swing_tween.is_valid():
		swing_tween.kill()
	sword_pivot.rotation = SWORD_REST
	if bow_pivot != null:
		bow_pivot.rotation = BOW_REST


func set_facing_yaw(yaw: float) -> void:
	visual.rotation.y = yaw


func turn_facing(dir: Vector3, delta: float) -> void:
	if dir.length_squared() < 0.0001:
		return
	var target_yaw := yaw_for_dir(dir)
	var speed: float = actor.turn_speed if actor.get("turn_speed") != null else 16.0
	visual.rotation.y = lerp_angle(
		visual.rotation.y, target_yaw, clampf(speed * delta, 0.0, 1.0)
	)


func yaw_for_dir(dir: Vector3) -> float:
	return atan2(-dir.x, -dir.z)


func flash_body() -> void:
	flash_timer = 0.09
	if body_mat != null:
		body_mat.albedo_color = Color(1.0, 0.35, 0.3)


func shake(amount: float) -> void:
	shake_amplitude = maxf(shake_amplitude, amount)
	shake_duration = 0.18
	shake_time = shake_duration


func tick(delta: float) -> void:
	if flash_timer > 0.0:
		flash_timer -= delta
		if flash_timer <= 0.0 and body_mat != null:
			body_mat.albedo_color = base_body_color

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
	# An in-flight attack or skill keeps the mesh it started with. The actor
	# applies the new appearance once that action settles.
	if actor.has_method("should_defer_weapon_visuals") \
		and actor.should_defer_weapon_visuals():
		return
	update_weapon_visuals()


func _on_damaged() -> void:
	flash_body()
	shake(0.035)


func _on_died() -> void:
	visual.rotation.z = PI * 0.5


func play_swing(index: int) -> void:
	if active_weapon != null \
		and active_weapon.visual_style == WeaponDef.VisualStyle.BOW:
		play_bow_shot(index == 2)
		return

	if swing_tween != null and swing_tween.is_valid():
		swing_tween.kill()
	swing_tween = actor.create_tween()

	var weapon := active_weapon
	var strike_time := (
		weapon.finisher_windup + weapon.finisher_active
		if index == 2
		else weapon.light_windup + weapon.light_active
	)
	var recovery := weapon.finisher_recovery if index == 2 else weapon.light_recovery

	if index == 0:
		sword_pivot.rotation = Vector3(-0.2, -1.1, -0.5)
		swing_tween.tween_property(sword_pivot, "rotation", Vector3(0.35, 1.05, 0.4), strike_time)
	elif index == 1:
		sword_pivot.rotation = Vector3(-0.2, 1.1, 0.4)
		swing_tween.tween_property(sword_pivot, "rotation", Vector3(0.35, -1.05, -0.4), strike_time)
	else:
		sword_pivot.rotation = Vector3(1.6, 0.0, -0.2)
		swing_tween.tween_property(sword_pivot, "rotation", Vector3(-1.25, 0.0, 0.1), strike_time)

	swing_tween.tween_property(sword_pivot, "rotation", SWORD_REST, recovery)


func play_bow_shot(heavy: bool) -> void:
	if bow_pivot == null:
		return
	if swing_tween != null and swing_tween.is_valid():
		swing_tween.kill()
	swing_tween = actor.create_tween()
	var windup := 0.20 if heavy else 0.09
	var recovery := 0.24 if heavy else 0.14
	bow_pivot.rotation = Vector3(0.0, 0.0, 0.55)
	swing_tween.tween_property(bow_pivot, "rotation", Vector3(0.0, 0.0, -0.22), windup)
	swing_tween.tween_property(bow_pivot, "rotation", BOW_REST, recovery)


func play_skill_swing(skill: SkillDef) -> void:
	if skill == null:
		return
	if active_weapon != null \
		and active_weapon.visual_style == WeaponDef.VisualStyle.BOW:
		play_bow_skill_swing(skill)
		return

	if swing_tween != null and swing_tween.is_valid():
		swing_tween.kill()
	swing_tween = actor.create_tween()

	var strike_time := 0.2
	var recovery := 0.25
	match skill.behavior:
		SkillDef.Behavior.RADIAL:
			strike_time = skill.windup_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(0.1, -0.9, -0.6)
			swing_tween.tween_property(sword_pivot, "rotation", Vector3(0.1, PI + 0.9, -0.6), strike_time)
		SkillDef.Behavior.OVERHEAD:
			strike_time = skill.windup_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(1.7, 0.0, -0.15)
			swing_tween.tween_property(sword_pivot, "rotation", Vector3(-1.2, 0.0, 0.1), strike_time)
		SkillDef.Behavior.JUMP_SLAM:
			strike_time = skill.hop_up_time + skill.hop_down_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(1.9, 0.0, -0.1)
			swing_tween.tween_property(sword_pivot, "rotation", Vector3(-1.35, 0.0, 0.05), strike_time)
		SkillDef.Behavior.CHARGED_ARC:
			strike_time = skill.charge_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(0.25, 1.15, 0.35)
			swing_tween.tween_property(sword_pivot, "rotation", Vector3(0.1, -1.35, -0.35), strike_time)

	swing_tween.tween_property(sword_pivot, "rotation", SWORD_REST, recovery)


func play_bow_skill_swing(skill: SkillDef) -> void:
	if bow_pivot == null:
		return
	if swing_tween != null and swing_tween.is_valid():
		swing_tween.kill()
	swing_tween = actor.create_tween()

	var draw_time := 0.1
	var recovery := skill.recovery_time
	match skill.behavior:
		SkillDef.Behavior.PIERCE_SHOT:
			draw_time = skill.charge_time
		SkillDef.Behavior.BURST_SHOT:
			draw_time = maxf(skill.shot_interval * float(skill.projectile_count), 0.15)
		SkillDef.Behavior.SINGLE_SHOT:
			draw_time = 0.08
		_:
			draw_time = maxf(skill.windup_time + skill.active_time, 0.1)

	bow_pivot.rotation = Vector3(0.0, 0.0, 0.58)
	swing_tween.tween_property(bow_pivot, "rotation", Vector3(0.0, 0.0, -0.24), draw_time)
	swing_tween.tween_property(bow_pivot, "rotation", BOW_REST, maxf(recovery, 0.08))
