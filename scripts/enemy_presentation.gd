class_name EnemyPresentation
extends RefCounted

## Presentation for one enemy body: procedural silhouette and props, health bar,
## weakness label, telegraph flash, body/weapon materials, and the weapon tween.
## The action and awareness modules own combat decisions; this module only turns
## their state into nodes and pixels.

const WEAPON_REST := Vector3(0.35, 0.0, -0.45)

var body: Object
var visual: Node3D
var body_mesh: MeshInstance3D
var facing_mesh: MeshInstance3D
var weapon_pivot: Node3D
var weapon_mesh: MeshInstance3D

var body_mat: StandardMaterial3D
var weapon_mat: StandardMaterial3D
var health_bar: Sprite3D
var health_fill: Sprite3D
var weak_label: Label3D
var bar_width := 90.0
var flash_token := 0
var weapon_tween: Tween
var telegraph_on := false


func _init(
	actor_body: Object,
	visual_node: Node3D,
	body_node: MeshInstance3D,
	facing_node: MeshInstance3D,
	pivot: Node3D,
	weapon: MeshInstance3D
) -> void:
	body = actor_body
	visual = visual_node
	body_mesh = body_node
	facing_mesh = facing_node
	weapon_pivot = pivot
	weapon_mesh = weapon


## Builds the collision silhouette, body/facing/weapon props, and the optional
## hat. Called from the body's `_setup_visuals`, which subclasses may extend.
func setup_visuals() -> void:
	var shape := CapsuleShape3D.new()
	shape.radius = body.body_radius
	shape.height = body.body_height
	body.collision_shape.shape = shape
	body.collision_shape.position = Vector3(0.0, body.body_height * 0.5, 0.0)

	var capsule := CapsuleMesh.new()
	capsule.radius = body.body_radius
	capsule.height = body.body_height
	body_mesh.mesh = capsule
	body_mesh.position = Vector3(0.0, body.body_height * 0.5, 0.0)

	body_mat = StandardMaterial3D.new()
	body_mat.albedo_color = body.body_color
	body_mat.roughness = 0.8
	body_mesh.material_override = body_mat

	var face_box := BoxMesh.new()
	face_box.size = Vector3(body.body_radius * 0.8, 0.12, body.body_radius * 0.55)
	facing_mesh.mesh = face_box
	facing_mesh.position = Vector3(
		0.0, body.body_height * 0.72, -(body.body_radius + 0.02)
	)
	var face_mat := StandardMaterial3D.new()
	face_mat.albedo_color = body.body_color.lightened(0.4)
	facing_mesh.material_override = face_mat

	var weapon_box := BoxMesh.new()
	weapon_box.size = Vector3(0.12, body.weapon_length, 0.12)
	weapon_mesh.mesh = weapon_box
	weapon_mesh.position = Vector3(0.0, body.weapon_length * 0.5, 0.0)

	weapon_mat = StandardMaterial3D.new()
	weapon_mat.albedo_color = Color(0.45, 0.46, 0.5)
	weapon_mat.metallic = 0.7
	weapon_mat.roughness = 0.35
	weapon_mesh.material_override = weapon_mat

	_build_weapon_prop()
	if body.wear_hat:
		_build_hat()

	weapon_pivot.position = Vector3(
		body.body_radius * 0.95, body.body_height * 0.58, 0.0
	)
	weapon_pivot.rotation = WEAPON_REST


## Procedural silhouettes keep every archetype readable without authored art.
## The shared pivot and material also let the existing raise/swing tweens and
## windup glow work for bows, daggers, clubs, and staffs.
func _build_weapon_prop() -> void:
	match body.weapon_kind:
		"club":
			var handle := BoxMesh.new()
			handle.size = Vector3(0.11, body.weapon_length * 0.8, 0.11)
			weapon_mesh.mesh = handle
			weapon_mesh.position = Vector3(0.0, body.weapon_length * 0.4, 0.0)
			var head := BoxMesh.new()
			head.size = Vector3(0.36, 0.36, 0.36)
			_add_prop_mesh(
				"ClubHead", head, Vector3(0.0, body.weapon_length * 0.84, 0.0), Vector3.ZERO
			)
		"dagger":
			var blade := BoxMesh.new()
			blade.size = Vector3(0.08, maxf(body.weapon_length, 0.32), 0.08)
			weapon_mesh.mesh = blade
			weapon_mesh.position = Vector3(0.0, blade.size.y * 0.5, 0.0)
			var guard := BoxMesh.new()
			guard.size = Vector3(0.24, 0.06, 0.08)
			_add_prop_mesh("DaggerGuard", guard, Vector3(0.0, 0.05, 0.0), Vector3.ZERO)
		"bow":
			var grip := BoxMesh.new()
			grip.size = Vector3(0.06, 0.3, 0.06)
			weapon_mesh.mesh = grip
			weapon_mesh.position = Vector3(0.0, 0.15, 0.0)
			var upper := BoxMesh.new()
			upper.size = Vector3(0.06, 0.72, 0.06)
			_add_prop_mesh(
				"BowUpper",
				upper,
				Vector3(0.0, 0.62, 0.0),
				Vector3(0.0, 0.0, -0.34)
			)
			var lower := BoxMesh.new()
			lower.size = Vector3(0.06, 0.72, 0.06)
			_add_prop_mesh(
				"BowLower",
				lower,
				Vector3(0.0, -0.32, 0.0),
				Vector3(0.0, 0.0, 0.34)
			)
		"staff":
			var shaft := BoxMesh.new()
			shaft.size = Vector3(0.08, body.weapon_length, 0.08)
			weapon_mesh.mesh = shaft
			weapon_mesh.position = Vector3(0.0, body.weapon_length * 0.5, 0.0)
			var orb_mesh := SphereMesh.new()
			orb_mesh.radius = 0.16
			orb_mesh.height = 0.32
			var orb_mat := StandardMaterial3D.new()
			orb_mat.albedo_color = Color(0.68, 0.42, 1.0)
			orb_mat.emission_enabled = true
			orb_mat.emission = Color(0.58, 0.24, 1.0)
			orb_mat.emission_energy_multiplier = 1.6
			var orb := MeshInstance3D.new()
			orb.name = "StaffOrb"
			orb.mesh = orb_mesh
			orb.material_override = orb_mat
			orb.position = Vector3(0.0, body.weapon_length + 0.08, 0.0)
			weapon_pivot.add_child(orb)
		_:
			pass


func _add_prop_mesh(
	node_name: String, mesh: Mesh, pos: Vector3, rot: Vector3
) -> MeshInstance3D:
	var instance := MeshInstance3D.new()
	instance.name = node_name
	instance.mesh = mesh
	instance.position = pos
	instance.rotation = rot
	instance.material_override = weapon_mat
	weapon_pivot.add_child(instance)
	return instance


func _build_hat() -> void:
	var hat := MeshInstance3D.new()
	hat.name = "Hat"
	var cone := CylinderMesh.new()
	cone.top_radius = 0.02
	cone.bottom_radius = body.body_radius * 1.25
	cone.height = 0.55
	hat.mesh = cone
	var hat_mat := StandardMaterial3D.new()
	hat_mat.albedo_color = body.body_color.darkened(0.22)
	hat_mat.roughness = 0.75
	hat.material_override = hat_mat
	hat.position = Vector3(0.0, body.body_height + 0.18, 0.0)
	visual.add_child(hat)

	var brim := MeshInstance3D.new()
	brim.name = "HatBrim"
	var brim_mesh := CylinderMesh.new()
	brim_mesh.top_radius = body.body_radius * 1.45
	brim_mesh.bottom_radius = body.body_radius * 1.45
	brim_mesh.height = 0.05
	brim.mesh = brim_mesh
	brim.material_override = hat_mat
	brim.position = Vector3(0.0, body.body_height - 0.08, 0.0)
	visual.add_child(brim)


## Health bar and weakness label. Kept separate from `setup_visuals` so a
## subclass can extend the silhouette before the overlays are built.
func setup_overlays() -> void:
	_setup_health_bar()
	_setup_weakness_label()


func _setup_health_bar() -> void:
	var texture := _white_texture()
	bar_width = 140.0 if body.is_brute else 90.0
	var bar_height: float = 12.0 if body.is_brute else 9.0

	health_bar = Sprite3D.new()
	health_bar.texture = texture
	health_bar.pixel_size = 0.01
	health_bar.scale = Vector3(bar_width, bar_height, 1.0)
	health_bar.position = Vector3(0.0, body.body_height + 0.38, 0.0)
	health_bar.modulate = Color(0.03, 0.03, 0.04, 0.9)
	health_bar.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	health_bar.shaded = false
	health_bar.no_depth_test = true
	health_bar.render_priority = 2
	body.add_child(health_bar)

	health_fill = Sprite3D.new()
	health_fill.texture = texture
	health_fill.pixel_size = 0.01
	health_fill.scale = Vector3(bar_width, bar_height - 3.0, 1.0)
	health_fill.position = Vector3(0.0, body.body_height + 0.38, 0.0)
	health_fill.modulate = Color(0.36, 0.86, 0.36)
	health_fill.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	health_fill.shaded = false
	health_fill.no_depth_test = true
	health_fill.render_priority = 3
	body.add_child(health_fill)
	update_health_bar()


func _white_texture() -> ImageTexture:
	var image := Image.create_empty(1, 1, false, Image.FORMAT_RGBA8)
	image.set_pixel(0, 0, Color.WHITE)
	return ImageTexture.create_from_image(image)


func _setup_weakness_label() -> void:
	weak_label = Label3D.new()
	weak_label.text = ""
	weak_label.font_size = 32
	weak_label.pixel_size = 0.01
	weak_label.modulate = Color(0.78, 0.58, 1.0, 1.0)
	weak_label.outline_modulate = Color(0.05, 0.02, 0.09, 0.9)
	weak_label.outline_size = 6
	weak_label.position = Vector3(0.0, body.body_height + 0.62, 0.0)
	weak_label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	weak_label.no_depth_test = true
	weak_label.render_priority = 4
	weak_label.visible = false
	body.add_child(weak_label)


func update_health_bar() -> void:
	if health_fill == null:
		return
	var ratio: float = clampf(body.health / body.max_health, 0.0, 1.0)
	health_fill.scale.x = maxf(bar_width * ratio, 0.01)


func set_weakness(time: float, dead: bool) -> void:
	if weak_label == null:
		return
	var active := time > 0.0 and not dead
	weak_label.visible = active
	if active:
		weak_label.text = "WEAK %.1fs" % time


func is_weakness_visible() -> bool:
	return weak_label != null and weak_label.visible


func get_weakness_text() -> String:
	return weak_label.text if weak_label != null else ""


func is_health_bar_visible() -> bool:
	return health_bar != null and health_bar.visible


func flash() -> void:
	flash_token += 1
	var token := flash_token
	body_mat.albedo_color = Color.WHITE
	await body.get_tree().create_timer(0.08, true, false, true).timeout
	if not is_instance_valid(body) or token != flash_token or not body.is_alive():
		return
	apply_body_color(body.state)


func apply_body_color(state: int) -> void:
	if body_mat == null:
		return
	var color: Color = body.body_color
	if state == CombatEnums.EnemyState.STUN:
		color = color.lerp(Color(0.45, 0.8, 1.0), 0.5)
	body_mat.albedo_color = color


func set_telegraph(on: bool) -> void:
	telegraph_on = on
	if body_mat == null or weapon_mat == null:
		return
	body_mat.emission_enabled = on
	body_mat.emission = Color(1.0, 0.72, 0.15)
	body_mat.emission_energy_multiplier = 1.4 if on else 0.0
	weapon_mat.emission_enabled = on
	weapon_mat.emission = Color(1.0, 0.72, 0.15)
	weapon_mat.emission_energy_multiplier = 1.4 if on else 0.0


func raise_weapon(windup: float) -> void:
	reset_weapon()
	weapon_tween = body.create_tween()
	weapon_tween.tween_property(weapon_pivot, "rotation", Vector3(-1.9, 0.0, -0.55), windup)


func swing_weapon() -> void:
	reset_weapon()
	weapon_tween = body.create_tween()
	weapon_tween.tween_property(weapon_pivot, "rotation", Vector3(0.9, 0.0, -0.55), 0.11)
	weapon_tween.tween_property(weapon_pivot, "rotation", WEAPON_REST, 0.35)


func reset_weapon() -> void:
	if weapon_tween != null and weapon_tween.is_valid():
		weapon_tween.kill()
	weapon_pivot.rotation = WEAPON_REST


## Poses the weapon without killing a live tween; the stun tick keeps the same
## hand-off the original body used.
func set_weapon_rest() -> void:
	weapon_pivot.rotation = WEAPON_REST


func face_dir(dir: Vector3) -> void:
	if dir.length_squared() < 0.0001:
		return
	var target_yaw := atan2(-dir.x, -dir.z)
	visual.rotation.y = lerp_angle(visual.rotation.y, target_yaw, 0.2)


## A distinct violet pulse and staff raise make the summon readable in a crowd.
func play_summon_flash() -> void:
	if body_mat == null or weapon_mat == null:
		return
	body_mat.emission_enabled = true
	body_mat.emission = Color(0.6, 0.25, 1.0)
	body_mat.emission_energy_multiplier = 2.2
	weapon_mat.emission_enabled = true
	weapon_mat.emission = Color(0.6, 0.25, 1.0)
	weapon_mat.emission_energy_multiplier = 2.2
	reset_weapon()
	weapon_tween = body.create_tween()
	weapon_tween.tween_property(weapon_pivot, "rotation", Vector3(-1.4, 0.0, 0.0), 0.16)
	await body.get_tree().create_timer(0.28, true, false, true).timeout
	if not is_instance_valid(body) or not body.is_inside_tree() or not body.is_alive():
		return
	set_telegraph(false)
	apply_body_color(body.state)


func set_dead() -> void:
	set_telegraph(false)
	reset_weapon()
	if health_bar != null:
		health_bar.visible = false
	if health_fill != null:
		health_fill.visible = false
	if weak_label != null:
		weak_label.visible = false
