class_name PlayerAppearance
extends Node3D

## Shared player appearance stack: the body capsule, facing marker, weapons, and
## cosmetic gear. The world PlayerCharacter owns one instance of
## `player_appearance.tscn`; the equipment preview instantiates the same scene
## in a SubViewport at any transform. Movement, camera, and combat stay on the
## owning body, so this node only knows how to look like the player.

const SWORD_REST := Vector3(-0.1, 0.0, -0.12)
const BOW_REST := Vector3(0.0, 0.0, 0.0)
const BASE_BODY_COLOR := Color(0.30, 0.45, 0.72)
const FACING_COLOR := Color(0.92, 0.75, 0.30)
const SWORD_COLOR := Color(0.78, 0.82, 0.9)
const FLASH_COLOR := Color(1.0, 0.35, 0.3)
const FLASH_TIME := 0.09
const COSMETIC_PREFIX := "Cosmetic_"

@onready var body_mesh: MeshInstance3D = $Body
@onready var facing_mesh: MeshInstance3D = $Facing
@onready var sword_pivot: Node3D = $SwordPivot
@onready var sword_mesh: MeshInstance3D = $SwordPivot/Sword
@onready var bow_pivot: Node3D = $BowPivot

var body_material: StandardMaterial3D

var _base_body_color := BASE_BODY_COLOR
var _flash_timer := 0.0
var _swing_tween: Tween
var _cosmetics_root: Node3D
var _cosmetic_nodes: Dictionary = {}
var _off_hand_active := true


func _ready() -> void:
	_setup_materials()
	_ensure_cosmetics_root()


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
## pivots to rest. A null weapon is the unarmed state: both hands stay empty.
func show_weapon(weapon: WeaponDef) -> void:
	var has_weapon := weapon != null and not String(weapon.id).is_empty()
	var bow_equipped := has_weapon \
		and weapon.visual_style == WeaponDef.VisualStyle.BOW
	sword_pivot.visible = has_weapon and not bow_equipped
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


# --- Cosmetics -------------------------------------------------------------

## Rebuilds the procedural cosmetic meshes from the equipped item list. Both
## the in-world body and the equipment preview use this one builder, so the
## preview can never disagree with the world model.
func set_cosmetics(items: Array[EquipmentDef]) -> void:
	_ensure_cosmetics_root()
	for child in _cosmetics_root.get_children():
		_cosmetics_root.remove_child(child)
		child.queue_free()
	_cosmetic_nodes.clear()

	for item in items:
		var node := _build_cosmetic(item)
		if node == null:
			continue
		_cosmetics_root.add_child(node)
		_cosmetic_nodes[String(item.id)] = node

	_apply_off_hand_visibility()


## Marks the off-hand item active or inactive. An inactive item stays in its
## slot but is hidden on the character and preview (the HUD dims its label).
func set_off_hand_active(active: bool) -> void:
	_off_hand_active = active
	_apply_off_hand_visibility()


func is_off_hand_active() -> bool:
	return _off_hand_active


func get_cosmetic_ids() -> Array[String]:
	var ids: Array[String] = []
	for id in _cosmetic_nodes.keys():
		ids.append(String(id))
	ids.sort()
	return ids


func has_cosmetic(item_id: String) -> bool:
	return _cosmetic_nodes.has(item_id)


func get_cosmetic_node(item_id: String) -> Node3D:
	return _cosmetic_nodes.get(item_id) as Node3D


func _ensure_cosmetics_root() -> void:
	if _cosmetics_root != null and is_instance_valid(_cosmetics_root):
		return
	_cosmetics_root = Node3D.new()
	_cosmetics_root.name = "Cosmetics"
	add_child(_cosmetics_root)


func _build_cosmetic(item: EquipmentDef) -> Node3D:
	var holder := Node3D.new()
	holder.name = COSMETIC_PREFIX + String(item.id)
	holder.set_meta("content_id", String(item.id))
	holder.set_meta("slot", int(item.slot))

	var material := _material(item.primary_color, 0.55, 0.5)
	var accent := _material(item.secondary_color, 0.35, 0.7)

	match item.slot:
		EquipmentDef.Slot.HELMET:
			var cap := CylinderMesh.new()
			cap.top_radius = 0.20
			cap.bottom_radius = 0.25
			cap.height = 0.26
			_add_mesh(holder, cap, Vector3(0.0, 1.62, 0.0), material)
			var brim := CylinderMesh.new()
			brim.top_radius = 0.30
			brim.bottom_radius = 0.30
			brim.height = 0.05
			_add_mesh(holder, brim, Vector3(0.0, 1.51, 0.0), accent)
		EquipmentDef.Slot.CHEST:
			var torso := BoxMesh.new()
			torso.size = Vector3(0.60, 0.52, 0.42)
			_add_mesh(holder, torso, Vector3(0.0, 1.02, 0.0), material)
			var belt := BoxMesh.new()
			belt.size = Vector3(0.66, 0.08, 0.46)
			_add_mesh(holder, belt, Vector3(0.0, 0.74, 0.0), accent)
		EquipmentDef.Slot.LEGGINGS:
			var leg := BoxMesh.new()
			leg.size = Vector3(0.20, 0.52, 0.24)
			_add_mesh(holder, leg, Vector3(-0.15, 0.52, 0.0), material)
			_add_mesh(holder, leg, Vector3(0.15, 0.52, 0.0), material)
		EquipmentDef.Slot.BOOTS:
			var boot := BoxMesh.new()
			boot.size = Vector3(0.22, 0.20, 0.34)
			_add_mesh(holder, boot, Vector3(-0.15, 0.11, -0.05), material)
			_add_mesh(holder, boot, Vector3(0.15, 0.11, -0.05), material)
			var toe := BoxMesh.new()
			toe.size = Vector3(0.22, 0.08, 0.12)
			_add_mesh(holder, toe, Vector3(-0.15, 0.05, -0.20), accent)
			_add_mesh(holder, toe, Vector3(0.15, 0.05, -0.20), accent)
		EquipmentDef.Slot.OFF_HAND:
			if item.visual_style == &"lantern":
				var frame := BoxMesh.new()
				frame.size = Vector3(0.16, 0.22, 0.16)
				_add_mesh(holder, frame, Vector3(-0.56, 1.05, -0.08), material)
				var glow := SphereMesh.new()
				glow.radius = 0.10
				glow.height = 0.18
				_add_mesh(holder, glow, Vector3(-0.56, 1.05, -0.08), accent)
			else:
				var shield := CylinderMesh.new()
				shield.top_radius = 0.30
				shield.bottom_radius = 0.30
				shield.height = 0.06
				var shield_node := _add_mesh(
					holder, shield, Vector3(-0.56, 1.02, -0.10), material
				)
				shield_node.rotation.x = PI * 0.5
				var boss := SphereMesh.new()
				boss.radius = 0.08
				boss.height = 0.14
				_add_mesh(holder, boss, Vector3(-0.56, 1.02, -0.14), accent)
		EquipmentDef.Slot.ACCESSORY_1, EquipmentDef.Slot.ACCESSORY_2:
			var trinket := TorusMesh.new()
			trinket.inner_radius = 0.045
			trinket.outer_radius = 0.10
			trinket.rings = 20
			trinket.ring_segments = 8
			var trinket_node := _add_mesh(
				holder, trinket, Vector3(0.52, 1.16, -0.06), material
			)
			trinket_node.rotation.x = PI * 0.5
			var bead := SphereMesh.new()
			bead.radius = 0.035
			bead.height = 0.07
			_add_mesh(holder, bead, Vector3(0.52, 1.16, -0.18), accent)
		_:
			holder.queue_free()
			return null

	return holder


func _add_mesh(
	parent: Node3D, mesh: Mesh, position: Vector3, material: Material
) -> MeshInstance3D:
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.position = position
	instance.material_override = material
	instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	parent.add_child(instance)
	return instance


func _material(color: Color, metallic: float, roughness: float) -> StandardMaterial3D:
	var material := StandardMaterial3D.new()
	material.albedo_color = color
	material.metallic = metallic
	material.roughness = roughness
	return material


func _apply_off_hand_visibility() -> void:
	for id in _cosmetic_nodes.keys():
		var node := _cosmetic_nodes[id] as Node3D
		if node == null or not is_instance_valid(node):
			continue
		if int(node.get_meta("slot", -1)) == int(EquipmentDef.Slot.OFF_HAND):
			node.visible = _off_hand_active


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
