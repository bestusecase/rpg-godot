class_name StormAim
extends RefCounted

## Arrow Storm aiming: camera-ray floor search, marker lifecycle, confirmation,
## cancellation, and cooldown spending. The placed storm remains a world-owned
## node created by the actor body.

const WORLD_LAYER := 1
const STORM_MARKER_RAY_STEPS := 12

## Weak back-reference: the move set owns this module.
var _owner_ref: WeakRef
var owner: Object:
	get:
		return _owner_ref.get_ref()

var aiming := false
var target_valid := false
var target := Vector3.ZERO
var slot := -1
var skill: SkillDef
var marker_visible := false
## Cooldown array of the weapon that started aiming. Equipment changes must not
## move the eventual spend onto the newly equipped weapon.
var cooldowns: Array = []


func _init(move_set: Object) -> void:
	_owner_ref = weakref(move_set)


func is_aiming() -> bool:
	return aiming


func start(new_slot: int, new_skill: SkillDef) -> void:
	if new_skill == null:
		return
	owner.cancel_attack()
	owner.cancel_air_slash()
	owner.cancel_skill()
	owner.state = CombatEnums.State.NORMAL
	aiming = true
	slot = new_slot
	skill = new_skill
	cooldowns = owner.skill_cooldowns
	owner.body.show_storm_marker(new_skill.storm_radius, false, Vector3.ZERO)
	refresh()
	owner.emit_skill_started(new_skill)


func refresh() -> void:
	target_valid = false
	if skill == null:
		_set_marker(false, Vector3.ZERO)
		if aiming:
			owner.emit_storm_target_changed(false)
		return

	var origin: Vector3 = owner.body.aim_ray_origin()
	var dir: Vector3 = owner.body.aim_ray_dir()
	var cursor := origin

	for _i in range(STORM_MARKER_RAY_STEPS):
		var hit: Dictionary = owner.body.world_ray(
			cursor, cursor + dir * 80.0, WORLD_LAYER
		)
		if hit.is_empty():
			break

		var normal: Vector3 = hit.get("normal", Vector3.UP)
		var point: Vector3 = hit.position
		if normal.y >= 0.5:
			if owner.body.global_position.distance_to(point) <= skill.storm_cast_range:
				target = point
				target_valid = true
			break
		# Walls and ceilings are ignored by the ground-targeting search.
		cursor = point + dir * 0.05

	_set_marker(target_valid, target)
	if aiming:
		owner.emit_storm_target_changed(target_valid)


func process(delta: float) -> void:
	if owner.intent.is_action_pressed(&"ui_cancel"):
		cancel()
		return

	if slot >= 0 and slot < 5 \
		and owner.intent.is_action_pressed(StringName("skill_%d" % (slot + 1))):
		cancel()
		return

	if owner.intent.is_action_pressed(&"jump"):
		cancel()
		owner.jump_buffer = owner.body.jump_buffer_time
		owner.try_jump()
		return

	if owner.intent.is_action_pressed(&"dodge") and owner.can_dodge():
		cancel()
		owner.start_dodge(owner.intent.move)
		return

	if owner.try_start_skill():
		return

	if owner.intent.is_action_pressed(&"attack"):
		if target_valid:
			place()
		return

	refresh()
	owner.move(delta)


func place() -> void:
	if not target_valid or skill == null:
		return
	owner.body.spawn_arrow_storm(skill, target)
	if slot >= 0 and slot < cooldowns.size():
		cooldowns[slot] = skill.cooldown
	owner.emit_skill_state()
	cancel()


func cancel() -> void:
	if not aiming:
		return
	aiming = false
	target_valid = false
	slot = -1
	skill = null
	cooldowns = []
	owner.body.free_storm_marker()
	marker_visible = false
	owner.emit_storm_target_changed(false)


func _set_marker(visible: bool, position: Vector3) -> void:
	var radius := skill.storm_radius if skill != null else 5.0
	owner.body.show_storm_marker(radius, visible, position)
	marker_visible = visible
