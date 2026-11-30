extends Node3D

## Builds the flat test arena, wires the player/enemy signals to the HUD, and
## owns the run-ending flow (death, clear, reload).

const WORLD_SIZE := 30.0
const WALL_HEIGHT := 3.0
const CEILING_HEIGHT := 10.0

@onready var player = $Player
@onready var hud = $HUD

var enemies_alive := 0
var ended := false

var _hitstop_id := 0


func _ready() -> void:
	_build_environment()
	_build_geometry()
	_connect_gameplay()


func _build_environment() -> void:
	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	var sky := Sky.new()
	var sky_mat := ProceduralSkyMaterial.new()
	sky_mat.sky_top_color = Color(0.16, 0.20, 0.31)
	sky_mat.sky_horizon_color = Color(0.48, 0.50, 0.56)
	sky_mat.ground_bottom_color = Color(0.05, 0.06, 0.08)
	sky_mat.ground_horizon_color = Color(0.14, 0.15, 0.19)
	sky.sky_material = sky_mat
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.ambient_light_energy = 1.0

	var world_environment := WorldEnvironment.new()
	world_environment.environment = env
	add_child(world_environment)

	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-52.0, -35.0, 0.0)
	sun.light_energy = 1.5
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 60.0
	add_child(sun)


func _build_geometry() -> void:
	var floor_mat := _checker_material()
	_add_box(Vector3(WORLD_SIZE, 0.5, WORLD_SIZE), Vector3(0.0, -0.25, 0.0), floor_mat, true)

	var wall_mat := StandardMaterial3D.new()
	wall_mat.albedo_color = Color(0.14, 0.15, 0.19)
	wall_mat.roughness = 0.95

	var half := WORLD_SIZE * 0.5
	var wall_size := WORLD_SIZE + 1.0
	_add_box(Vector3(1.0, WALL_HEIGHT, wall_size), Vector3(-half - 0.5, WALL_HEIGHT * 0.5, 0.0), wall_mat, true)
	_add_box(Vector3(1.0, WALL_HEIGHT, wall_size), Vector3(half + 0.5, WALL_HEIGHT * 0.5, 0.0), wall_mat, true)
	_add_box(Vector3(wall_size, WALL_HEIGHT, 1.0), Vector3(0.0, WALL_HEIGHT * 0.5, -half - 0.5), wall_mat, true)
	_add_box(Vector3(wall_size, WALL_HEIGHT, 1.0), Vector3(0.0, WALL_HEIGHT * 0.5, half + 0.5), wall_mat, true)

	# Invisible ceiling so vertical dashes cannot leave the arena.
	_add_box(Vector3(wall_size, 0.5, wall_size), Vector3(0.0, CEILING_HEIGHT, 0.0), null, false)


func _add_box(size: Vector3, pos: Vector3, material: Material, with_mesh: bool) -> void:
	var body := StaticBody3D.new()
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

	add_child(body)


func _checker_material() -> StandardMaterial3D:
	var image := Image.create_empty(64, 64, false, Image.FORMAT_RGB8)
	var dark := Color(0.115, 0.125, 0.155)
	var light := Color(0.165, 0.175, 0.21)
	for y in range(64):
		for x in range(64):
			var is_dark := (int(x / 16.0) + int(y / 16.0)) % 2 == 0
			image.set_pixel(x, y, dark if is_dark else light)
	var texture := ImageTexture.create_from_image(image)

	var mat := StandardMaterial3D.new()
	mat.albedo_texture = texture
	mat.texture_repeat = true
	mat.uv1_scale = Vector3(7.5, 7.5, 1.0)
	mat.roughness = 0.95
	return mat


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
