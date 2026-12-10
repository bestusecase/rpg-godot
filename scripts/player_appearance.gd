class_name PlayerAppearance
extends Node3D

## Shared player appearance stack: the body capsule, facing marker, sword, and
## bow. The world PlayerCharacter owns one instance of `player_appearance.tscn`;
## presentation surfaces such as the equipment preview can instantiate the same
## scene standalone at any transform. Movement, camera, and combat stay on the
## owning body, so this node only knows how to look like the player.

const SWORD_REST := Vector3(-0.1, 0.0, -0.12)
const BOW_REST := Vector3(0.0, 0.0, 0.0)
const BASE_BODY_COLOR := Color(0.30, 0.45, 0.72)
const FACING_COLOR := Color(0.92, 0.75, 0.30)
const SWORD_COLOR := Color(0.78, 0.82, 0.9)
const FLASH_COLOR := Color(1.0, 0.35, 0.3)
const FLASH_TIME := 0.09

@onready var body_mesh: MeshInstance3D = $Body
@onready var facing_mesh: MeshInstance3D = $Facing
@onready var sword_pivot: Node3D = $SwordPivot
@onready var sword_mesh: MeshInstance3D = $SwordPivot/Sword
@onready var bow_pivot: Node3D = $BowPivot

var body_material: StandardMaterial3D

var _base_body_color := BASE_BODY_COLOR
var _flash_timer := 0.0
var _swing_tween: Tween


func _ready() -> void:
	_setup_materials()


func _process(delta: float) -> void:
	if _flash_timer <= 0.0:
		return
	_flash_timer -= delta
	if _flash_timer <= 0.0:
		_restore_body_color()


## Applies the account's body colour. A standalone appearance keeps its default
## until this is called.
func set_body_color(color: Color) -> void:
	_base_body_color = color
	_restore_body_color()


## The account body colour currently applied to this appearance.
func get_body_color() -> Color:
	return _base_body_color


## Replaces the body colour with the damage flash colour for a short beat, then
## restores the account colour. Used by the owning body on damage.
func flash() -> void:
	_flash_timer = FLASH_TIME
	if body_material != null:
		body_material.albedo_color = FLASH_COLOR


## Shows the sword or bow that matches the equipped weapon and returns the
## pivots to rest. Call after a weapon swap.
func show_weapon(weapon: WeaponDef) -> void:
	var bow_equipped := weapon != null \
		and weapon.visual_style == WeaponDef.VisualStyle.BOW
	sword_pivot.visible = not bow_equipped
	if bow_pivot != null:
		bow_pivot.visible = bow_equipped
	reset_weapon()


## Returns both weapon pivots to their rest rotation and stops any tween.
func reset_weapon() -> void:
	if _swing_tween != null and _swing_tween.is_valid():
		_swing_tween.kill()
	sword_pivot.rotation = SWORD_REST
	if bow_pivot != null:
		bow_pivot.rotation = BOW_REST


func _start_swing_tween() -> Tween:
	if _swing_tween != null and _swing_tween.is_valid():
		_swing_tween.kill()
	_swing_tween = create_tween()
	return _swing_tween


## Plays the three-hit combo swing for the equipped weapon's visual style.
func play_swing(weapon: WeaponDef, index: int) -> void:
	if weapon == null:
		return
	if weapon.visual_style == WeaponDef.VisualStyle.BOW:
		play_bow_shot(index == 2)
		return

	var tween := _start_swing_tween()

	var strike_time := (
		weapon.finisher_windup + weapon.finisher_active
		if index == 2
		else weapon.light_windup + weapon.light_active
	)
	var recovery := weapon.finisher_recovery if index == 2 else weapon.light_recovery

	if index == 0:
		sword_pivot.rotation = Vector3(-0.2, -1.1, -0.5)
		tween.tween_property(sword_pivot, "rotation", Vector3(0.35, 1.05, 0.4), strike_time)
	elif index == 1:
		sword_pivot.rotation = Vector3(-0.2, 1.1, 0.4)
		tween.tween_property(sword_pivot, "rotation", Vector3(0.35, -1.05, -0.4), strike_time)
	else:
		sword_pivot.rotation = Vector3(1.6, 0.0, -0.2)
		tween.tween_property(sword_pivot, "rotation", Vector3(-1.25, 0.0, 0.1), strike_time)

	tween.tween_property(sword_pivot, "rotation", SWORD_REST, recovery)


## Plays the draw-and-loose bow animation. A heavy shot draws longer and
## recovers slower, matching the old in-body presentation.
func play_bow_shot(heavy: bool) -> void:
	if bow_pivot == null:
		return
	var tween := _start_swing_tween()
	var windup := 0.20 if heavy else 0.09
	var recovery := 0.24 if heavy else 0.14
	bow_pivot.rotation = Vector3(0.0, 0.0, 0.55)
	tween.tween_property(bow_pivot, "rotation", Vector3(0.0, 0.0, -0.22), windup)
	tween.tween_property(bow_pivot, "rotation", BOW_REST, recovery)


## Plays the weapon animation that matches a skill's behaviour.
func play_skill_swing(weapon: WeaponDef, skill: SkillDef) -> void:
	if skill == null:
		return
	if weapon != null and weapon.visual_style == WeaponDef.VisualStyle.BOW:
		play_bow_skill_swing(skill)
		return

	var tween := _start_swing_tween()

	var strike_time := 0.2
	var recovery := 0.25
	match skill.behavior:
		SkillDef.Behavior.RADIAL:
			strike_time = skill.windup_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(0.1, -0.9, -0.6)
			tween.tween_property(sword_pivot, "rotation", Vector3(0.1, PI + 0.9, -0.6), strike_time)
		SkillDef.Behavior.OVERHEAD:
			strike_time = skill.windup_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(1.7, 0.0, -0.15)
			tween.tween_property(sword_pivot, "rotation", Vector3(-1.2, 0.0, 0.1), strike_time)
		SkillDef.Behavior.JUMP_SLAM:
			strike_time = skill.hop_up_time + skill.hop_down_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(1.9, 0.0, -0.1)
			tween.tween_property(sword_pivot, "rotation", Vector3(-1.35, 0.0, 0.05), strike_time)
		SkillDef.Behavior.CHARGED_ARC:
			strike_time = skill.charge_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(0.25, 1.15, 0.35)
			tween.tween_property(sword_pivot, "rotation", Vector3(0.1, -1.35, -0.35), strike_time)

	tween.tween_property(sword_pivot, "rotation", SWORD_REST, recovery)


func play_bow_skill_swing(skill: SkillDef) -> void:
	if bow_pivot == null:
		return
	var tween := _start_swing_tween()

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
	tween.tween_property(bow_pivot, "rotation", Vector3(0.0, 0.0, -0.24), draw_time)
	tween.tween_property(bow_pivot, "rotation", BOW_REST, maxf(recovery, 0.08))


func _restore_body_color() -> void:
	if body_material != null:
		body_material.albedo_color = _base_body_color


func _setup_materials() -> void:
	body_material = StandardMaterial3D.new()
	body_material.albedo_color = _base_body_color
	body_material.metallic = 0.25
	body_material.roughness = 0.55
	body_mesh.material_override = body_material

	var facing_mat := StandardMaterial3D.new()
	facing_mat.albedo_color = FACING_COLOR
	facing_mat.roughness = 0.4
	facing_mesh.material_override = facing_mat

	var sword_mat := StandardMaterial3D.new()
	sword_mat.albedo_color = SWORD_COLOR
	sword_mat.metallic = 0.85
	sword_mat.roughness = 0.25
	sword_mesh.material_override = sword_mat

