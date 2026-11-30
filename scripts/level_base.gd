extends Node3D

## Shared level driver for the combat prototype and the town.
##
## Subclasses own their environment, geometry, and spawn layout. This base owns
## the runtime navmesh bake, player/HUD wiring, enemy-clear tracking, hitstop,
## end screens, and R-to-reload so every level runs the same flow.

const NAV_GROUP := "nav_geometry"

@onready var player = $Player
@onready var hud = $HUD

var enemies_alive := 0
var ended := false

var _hitstop_id := 0


func _ready() -> void:
	_build_environment()
	_build_level_geometry()
	_layout_spawns()
	_capture_posts()
	_build_navmesh()
	_connect_gameplay()


## Environment and lighting hook. Subclasses build their own WorldEnvironment.
func _build_environment() -> void:
	pass


## Geometry hook. Subclasses add their floors, cover, and landmarks.
func _build_level_geometry() -> void:
	pass


## Spawn hook. Subclasses place the player and enemy roster.
func _layout_spawns() -> void:
	pass


func _add_box(
	size: Vector3,
	pos: Vector3,
	material: Material,
	with_mesh: bool,
	nav: bool = true,
	node_name: String = "",
	parent: Node = null
) -> StaticBody3D:
	var body := StaticBody3D.new()
	if not node_name.is_empty():
		body.name = node_name
	body.collision_layer = 1
	body.collision_mask = 0
	body.position = pos

	var collision := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = size
	collision.shape = box
	body.add_child(collision)

	if with_mesh and material != null:
		var mesh := BoxMesh.new()
		mesh.size = size
		var instance := MeshInstance3D.new()
		instance.mesh = mesh
		instance.material_override = material
		body.add_child(instance)

	if parent == null:
		add_child(body)
	else:
		parent.add_child(body)
	if nav:
		body.add_to_group(NAV_GROUP)
	return body


func _solid_material(color: Color) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.roughness = 0.95
	return mat


func _checker_material(dark: Color, light: Color, repeat: float) -> StandardMaterial3D:
	var image := Image.create_empty(64, 64, false, Image.FORMAT_RGB8)
	for y in range(64):
		for x in range(64):
			var is_dark := (int(x / 16.0) + int(y / 16.0)) % 2 == 0
			image.set_pixel(x, y, dark if is_dark else light)
	var texture := ImageTexture.create_from_image(image)

	var mat := StandardMaterial3D.new()
	mat.albedo_texture = texture
	mat.texture_repeat = true
	mat.uv1_scale = Vector3(repeat, repeat, 1.0)
	mat.roughness = 0.95
	return mat


## Spawn constants are the runtime source of truth; scenes keep matching
## preview positions for editing convenience. Every enemy is posted where it
## spawned so leashing works without per-district setup.
func _capture_posts() -> void:
	for enemy in get_tree().get_nodes_in_group("enemies"):
		if enemy.has_method("set_post"):
			enemy.set_post(enemy.global_position)


func _build_navmesh() -> void:
	var region := NavigationRegion3D.new()
	region.name = "Navigation"

	var nav_mesh := NavigationMesh.new()
	nav_mesh.agent_radius = 0.75
	nav_mesh.agent_height = 2.25
	nav_mesh.agent_max_climb = 0.5
	nav_mesh.agent_max_slope = 45.0
	nav_mesh.cell_size = 0.25
	nav_mesh.cell_height = 0.25
	nav_mesh.geometry_parsed_geometry_type = NavigationMesh.PARSED_GEOMETRY_STATIC_COLLIDERS
	nav_mesh.geometry_source_geometry_mode = NavigationMesh.SOURCE_GEOMETRY_GROUPS_WITH_CHILDREN
	nav_mesh.geometry_source_group_name = NAV_GROUP
	region.navigation_mesh = nav_mesh

	add_child(region)
	region.bake_navigation_mesh(false)


func _connect_gameplay() -> void:
	player.health_changed.connect(hud.set_health)
	player.skill_state_changed.connect(hud.set_skill_state)
	player.skill_set_changed.connect(_on_skill_set_changed)
	player.hit_landed.connect(_on_hit_landed)
	player.hurt.connect(_on_player_hurt)
	player.died.connect(_on_player_died)

	for enemy in get_tree().get_nodes_in_group("enemies"):
		if enemy.has_signal("died"):
			enemy.died.connect(_on_enemy_died)
			enemies_alive += 1

	hud.set_health(player.health, player.max_health)
	hud.setup_skills(player.skill_set)
	hud.set_skill_state(player.get_skill_ratios(), player.get_skill_remaining())


func _on_skill_set_changed(new_set: WeaponSkillSet) -> void:
	hud.setup_skills(new_set)
	hud.set_skill_state(player.get_skill_ratios(), player.get_skill_remaining())


func _on_hit_landed(kind: String) -> void:
	match kind:
		"light":
			_hitstop(0.035)
		"finisher":
			_hitstop(0.09)
		"dash":
			_hitstop(0.06)
		"spin":
			_hitstop(0.06)
		"overhead":
			_hitstop(0.07)
		"slam":
			_hitstop(0.09)
		"charged":
			_hitstop(0.11)


func _on_player_hurt() -> void:
	_hitstop(0.05)


func _on_enemy_died() -> void:
	enemies_alive = maxi(enemies_alive - 1, 0)
	if enemies_alive == 0:
		_end_run("AREA CLEARED", Color(0.96, 0.78, 0.30))


func _on_player_died() -> void:
	_end_run("YOU DIED", Color(0.92, 0.20, 0.20))


func _end_run(title: String, color: Color) -> void:
	if ended:
		return
	ended = true
	_hitstop_id += 1
	Engine.time_scale = 1.0
	hud.show_end(title, color)
	if DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	get_tree().paused = true


func _hitstop(duration: float) -> void:
	if ended:
		return
	_hitstop_id += 1
	var id := _hitstop_id
	Engine.time_scale = 0.05
	await get_tree().create_timer(duration, true, false, true).timeout
	if id == _hitstop_id and not ended:
		Engine.time_scale = 1.0


func _unhandled_input(event: InputEvent) -> void:
	if not ended:
		return
	if event is InputEventKey and event.is_echo():
		return
	if event.is_action_pressed("reload"):
		get_viewport().set_input_as_handled()
		get_tree().paused = false
		Engine.time_scale = 1.0
		if DisplayServer.get_name() != "headless":
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
		get_tree().call_deferred("reload_current_scene")
