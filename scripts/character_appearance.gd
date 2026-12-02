class_name CharacterAppearance
extends RefCounted

## Shared procedural appearance builder for the in-world player and the
## equipment preview. It owns the body placeholder, the weapon pivots, and the
## cosmetic attachment nodes so both views can never disagree about what is
## equipped. It builds only primitives and never loads external art.

const COSMETIC_PREFIX := "Equipment_"
const BODY_COLOR := Color(0.30, 0.45, 0.72)

var visual: Node3D
var sword_pivot: Node3D
var bow_pivot: Node3D
var body_material: StandardMaterial3D
var body_color := BODY_COLOR

var _facing_material: StandardMaterial3D


func _init(root: Node3D) -> void:
	visual = root
	body_material = StandardMaterial3D.new()
	body_material.albedo_color = body_color
	body_material.metallic = 0.25
	body_material.roughness = 0.55
	_ensure_base()
	_ensure_weapon_pivots()


func set_body_color(color: Color) -> void:
	body_color = color
	if body_material != null:
		body_material.albedo_color = color


## Rebuilds every visual attachment from the authoritative equipment state.
## `equipment_by_slot` maps a character slot to its EquipmentDef. The off-hand
## node is omitted entirely when the equipped weapon makes it inactive.
func rebuild(
	weapon: WeaponDef,
	equipment_by_slot: Dictionary,
	off_hand_active: bool
) -> void:
	_clear_cosmetics()
	_apply_weapon(weapon)
	for slot in EquipmentSlots.ALL:
		if slot == EquipmentSlots.Slot.WEAPON:
			continue
		if slot == EquipmentSlots.Slot.OFF_HAND and not off_hand_active:
			continue
		var equipment: EquipmentDef = equipment_by_slot.get(slot, null)
		if equipment == null:
			continue
		_build_cosmetic(slot, equipment)


func _ensure_base() -> void:
	var body := visual.get_node_or_null("Body") as MeshInstance3D
	if body == null:
		body = MeshInstance3D.new()
		body.name = "Body"
		var capsule := CapsuleMesh.new()
		capsule.radius = 0.4
		capsule.height = 1.8
		body.mesh = capsule
		body.position = Vector3(0.0, 0.9, 0.0)
		visual.add_child(body)
	body.material_override = body_material

	var facing := visual.get_node_or_null("Facing") as MeshInstance3D
	if facing == null:
		facing = MeshInstance3D.new()
		facing.name = "Facing"
		var box := BoxMesh.new()
		box.size = Vector3(0.16, 0.12, 0.16)
		facing.mesh = box
		facing.position = Vector3(0.0, 1.25, -0.38)
		visual.add_child(facing)
	if _facing_material == null:
		_facing_material = StandardMaterial3D.new()
		_facing_material.albedo_color = Color(0.92, 0.75, 0.30)
		_facing_material.roughness = 0.4
	facing.material_override = _facing_material


func _ensure_weapon_pivots() -> void:
	sword_pivot = visual.get_node_or_null("SwordPivot") as Node3D
	if sword_pivot == null:
		sword_pivot = Node3D.new()
		sword_pivot.name = "SwordPivot"
		sword_pivot.position = Vector3(0.48, 1.0, 0.0)
		visual.add_child(sword_pivot)
	var sword := sword_pivot.get_node_or_null("Sword") as MeshInstance3D
	if sword == null:
		sword = MeshInstance3D.new()
		sword.name = "Sword"
		var box := BoxMesh.new()
		box.size = Vector3(0.09, 1.15, 0.09)
		sword.mesh = box
		sword.position = Vector3(0.0, 0.55, 0.0)
		sword_pivot.add_child(sword)
	var sword_mat := StandardMaterial3D.new()
	sword_mat.albedo_color = Color(0.78, 0.82, 0.9)
	sword_mat.metallic = 0.85
	sword_mat.roughness = 0.25
	sword.material_override = sword_mat

	bow_pivot = visual.get_node_or_null("BowPivot") as Node3D
	if bow_pivot != null:
		return
	bow_pivot = Node3D.new()
	bow_pivot.name = "BowPivot"
	bow_pivot.position = Vector3(-0.46, 1.02, 0.0)
	visual.add_child(bow_pivot)

	var wood := StandardMaterial3D.new()
	wood.albedo_color = Color(0.38, 0.22, 0.12)
	wood.roughness = 0.65

	var upper := _box_mesh(
		"BowUpper", Vector3(0.055, 0.72, 0.055), Vector3(0.0, 0.36, 0.0), wood
	)
	upper.rotation.z = -0.26
	bow_pivot.add_child(upper)

	var lower := _box_mesh(
		"BowLower", Vector3(0.055, 0.72, 0.055), Vector3(0.0, -0.36, 0.0), wood
	)
	lower.rotation.z = 0.26
	bow_pivot.add_child(lower)

	var grip_mat := StandardMaterial3D.new()
	grip_mat.albedo_color = Color(0.20, 0.16, 0.14)
	grip_mat.roughness = 0.85
	bow_pivot.add_child(
		_box_mesh("Grip", Vector3(0.09, 0.24, 0.10), Vector3.ZERO, grip_mat)
	)

	var string_mat := StandardMaterial3D.new()
	string_mat.albedo_color = Color(0.88, 0.86, 0.78)
	string_mat.roughness = 0.5
	bow_pivot.add_child(
		_box_mesh("String", Vector3(0.012, 0.92, 0.012), Vector3(0.0, 0.0, 0.12), string_mat)
	)


func _apply_weapon(weapon: WeaponDef) -> void:
	var style := weapon.visual_style if weapon != null else WeaponDef.VisualStyle.NONE
	sword_pivot.visible = style == WeaponDef.VisualStyle.GREATSWORD
	bow_pivot.visible = style == WeaponDef.VisualStyle.BOW


func _clear_cosmetics() -> void:
	for child in visual.get_children():
		if String(child.name).begins_with(COSMETIC_PREFIX):
			visual.remove_child(child)
			child.queue_free()


func _build_cosmetic(slot: int, equipment: EquipmentDef) -> void:
	var root := Node3D.new()
	root.name = "%s%s" % [COSMETIC_PREFIX, _slot_node_name(slot)]
	root.set_meta("equipment_id", String(equipment.id))
	root.set_meta("equipment_slot", slot)
	visual.add_child(root)

	var primary := _material(equipment.primary_color, 0.45)
	var secondary := _material(equipment.secondary_color, 0.65)
	var accent := _material(equipment.accent_color, 0.35)

	match equipment.visual_style:
		EquipmentDef.VisualStyle.HOOD:
			var hood := _cylinder_mesh("Hood", 0.34, 0.30, 0.42, primary)
			hood.position = Vector3(0.0, 1.58, 0.04)
			root.add_child(hood)
			var rim := _box_mesh(
				"Rim", Vector3(0.46, 0.10, 0.46), Vector3(0.0, 1.48, -0.06), secondary
			)
			root.add_child(rim)
		EquipmentDef.VisualStyle.HELM:
			var dome := _sphere_mesh("Helm", 0.30, primary)
			dome.position = Vector3(0.0, 1.58, 0.0)
			dome.scale = Vector3(1.0, 0.9, 1.0)
			root.add_child(dome)
			var brim := _box_mesh(
				"Brim", Vector3(0.62, 0.08, 0.54), Vector3(0.0, 1.48, -0.02), accent
			)
			root.add_child(brim)
		EquipmentDef.VisualStyle.JERKIN:
			var torso := _box_mesh(
				"Torso", Vector3(0.70, 0.62, 0.48), Vector3(0.0, 1.02, 0.0), primary
			)
			root.add_child(torso)
			var belt := _box_mesh(
				"Belt", Vector3(0.72, 0.10, 0.50), Vector3(0.0, 0.72, 0.0), secondary
			)
			root.add_child(belt)
		EquipmentDef.VisualStyle.CUIRASS:
			var plate := _box_mesh(
				"Plate", Vector3(0.74, 0.58, 0.50), Vector3(0.0, 1.04, 0.0), primary
			)
			root.add_child(plate)
			var trim := _box_mesh(
				"Trim", Vector3(0.68, 0.08, 0.54), Vector3(0.0, 1.28, 0.0), accent
			)
			root.add_child(trim)
			var lower_trim := _box_mesh(
				"LowerTrim", Vector3(0.68, 0.08, 0.54), Vector3(0.0, 0.80, 0.0), accent
			)
			root.add_child(lower_trim)
		EquipmentDef.VisualStyle.CLOTH_LEGGINGS:
			_add_leg(root, "LeftLeg", -0.18, primary)
			_add_leg(root, "RightLeg", 0.18, primary)
			var hem := _box_mesh(
				"Hem", Vector3(0.62, 0.10, 0.44), Vector3(0.0, 0.72, 0.0), secondary
			)
			root.add_child(hem)
		EquipmentDef.VisualStyle.PADDED_GREAVES:
			_add_leg(root, "LeftGreave", -0.18, primary)
			_add_leg(root, "RightGreave", 0.18, primary)
			for x in [-0.18, 0.18]:
				var pad := _box_mesh(
					"Pad", Vector3(0.22, 0.16, 0.30), Vector3(x, 0.58, -0.14), accent
				)
				root.add_child(pad)
		EquipmentDef.VisualStyle.BOOTS:
			_add_boot(root, "LeftBoot", -0.18, primary, secondary)
			_add_boot(root, "RightBoot", 0.18, primary, secondary)
		EquipmentDef.VisualStyle.PLATE_BOOTS:
			_add_boot(root, "LeftBoot", -0.18, primary, secondary)
			_add_boot(root, "RightBoot", 0.18, primary, secondary)
			for x in [-0.18, 0.18]:
				var toe := _box_mesh(
					"ToeCap", Vector3(0.20, 0.08, 0.16), Vector3(x, 0.09, -0.24), accent
				)
				root.add_child(toe)
		EquipmentDef.VisualStyle.BUCKLER:
			var shield := _cylinder_mesh("Buckler", 0.30, 0.30, 0.08, primary)
			shield.rotation.z = PI * 0.5
			shield.position = Vector3(-0.52, 1.00, 0.0)
			root.add_child(shield)
			var boss := _sphere_mesh("Boss", 0.10, accent)
			boss.position = Vector3(-0.58, 1.00, 0.0)
			root.add_child(boss)
		EquipmentDef.VisualStyle.LANTERN:
			var handle := _box_mesh(
				"Handle", Vector3(0.05, 0.26, 0.05), Vector3(-0.52, 0.94, 0.0), secondary
			)
			root.add_child(handle)
			var cage := _box_mesh(
				"Cage", Vector3(0.20, 0.28, 0.20), Vector3(-0.52, 0.74, 0.0), primary
			)
			root.add_child(cage)
			var glow := _sphere_mesh("Glow", 0.09, accent)
			glow.position = Vector3(-0.52, 0.74, 0.0)
			root.add_child(glow)
		EquipmentDef.VisualStyle.RING:
			var ring := _torus_mesh("Ring", 0.085, 0.028, accent)
			ring.rotation.z = PI * 0.5
			ring.position = Vector3(-0.47, 0.90, -0.04)
			root.add_child(ring)
		EquipmentDef.VisualStyle.BRACELET:
			var band := _torus_mesh("Bracelet", 0.11, 0.030, accent)
			band.rotation.z = PI * 0.5
			band.position = Vector3(0.47, 0.92, -0.04)
			root.add_child(band)
		EquipmentDef.VisualStyle.CHARM:
			var cord := _box_mesh(
				"Cord", Vector3(0.02, 0.30, 0.02), Vector3(0.0, 1.18, -0.27), secondary
			)
			root.add_child(cord)
			var fang := _cone_mesh("Fang", 0.055, 0.20, accent)
			fang.rotation.x = PI
			fang.position = Vector3(0.0, 1.00, -0.29)
			root.add_child(fang)
		EquipmentDef.VisualStyle.TAIL:
			var tail := _cone_mesh("Tail", 0.13, 0.62, primary)
			tail.rotation.x = PI * 0.38
			tail.position = Vector3(0.0, 0.72, 0.28)
			root.add_child(tail)
			var tip := _sphere_mesh("Tip", 0.09, accent)
			tip.position = Vector3(0.0, 0.48, 0.52)
			root.add_child(tip)


func _add_leg(root: Node3D, node_name: String, x: float, material: Material) -> void:
	var leg := _box_mesh(node_name, Vector3(0.24, 0.62, 0.32), Vector3(x, 0.40, 0.0), material)
	root.add_child(leg)


func _add_boot(
	root: Node3D, node_name: String, x: float, primary: Material, sole: Material
) -> void:
	var boot := _box_mesh(node_name, Vector3(0.24, 0.20, 0.40), Vector3(x, 0.12, -0.06), primary)
	root.add_child(boot)
	var sole_mesh := _box_mesh(
		"Sole", Vector3(0.25, 0.05, 0.42), Vector3(x, 0.03, -0.06), sole
	)
	root.add_child(sole_mesh)


func _slot_node_name(slot: int) -> String:
	match slot:
		EquipmentSlots.Slot.HELMET:
			return "Helmet"
		EquipmentSlots.Slot.CHEST:
			return "Chest"
		EquipmentSlots.Slot.LEGGINGS:
			return "Leggings"
		EquipmentSlots.Slot.BOOTS:
			return "Boots"
		EquipmentSlots.Slot.OFF_HAND:
			return "OffHand"
		EquipmentSlots.Slot.ACCESSORY_1:
			return "Accessory1"
		EquipmentSlots.Slot.ACCESSORY_2:
			return "Accessory2"
	return "Unknown"


func _material(color: Color, roughness: float) -> StandardMaterial3D:
	var material := StandardMaterial3D.new()
	material.albedo_color = color
	material.roughness = roughness
	return material


func _box_mesh(
	node_name: String, size: Vector3, position: Vector3, material: Material
) -> MeshInstance3D:
	var instance := MeshInstance3D.new()
	instance.name = node_name
	var mesh := BoxMesh.new()
	mesh.size = size
	instance.mesh = mesh
	instance.position = position
	instance.material_override = material
	return instance


func _sphere_mesh(node_name: String, radius: float, material: Material) -> MeshInstance3D:
	var instance := MeshInstance3D.new()
	instance.name = node_name
	var mesh := SphereMesh.new()
	mesh.radius = radius
	mesh.height = radius * 2.0
	instance.mesh = mesh
	instance.material_override = material
	return instance


func _cylinder_mesh(
	node_name: String, top_radius: float, bottom_radius: float, height: float, material: Material
) -> MeshInstance3D:
	var instance := MeshInstance3D.new()
	instance.name = node_name
	var mesh := CylinderMesh.new()
	mesh.top_radius = top_radius
	mesh.bottom_radius = bottom_radius
	mesh.height = height
	instance.mesh = mesh
	instance.material_override = material
	return instance


func _cone_mesh(node_name: String, radius: float, height: float, material: Material) -> MeshInstance3D:
	return _cylinder_mesh(node_name, 0.0, radius, height, material)


func _torus_mesh(
	node_name: String, inner_radius: float, outer_radius: float, material: Material
) -> MeshInstance3D:
	var instance := MeshInstance3D.new()
	instance.name = node_name
	var mesh := TorusMesh.new()
	mesh.inner_radius = inner_radius
	mesh.outer_radius = outer_radius
	mesh.rings = 24
	mesh.ring_segments = 8
	instance.mesh = mesh
	instance.material_override = material
	return instance
