extends Node3D

## Builds the vertical three-ring arena (or a flat mechanics fixture), bakes a
## runtime navmesh from the generated geometry, wires the player/enemy signals
## to the HUD, and owns the run-ending flow (death, clear, reload).
##
## The arena is a 48x48 ziggurat: an outer ring at 0 m, a middle ring at 2.2 m,
## an inner ring at 4.5 m, and a 12x12 central tower at 7 m. Stairs are visual
## steps over a smooth collision ramp so CharacterBody3D movement and the
## navmesh agree.

const OUTER_HALF := 24.0
const MIDDLE_HALF := 17.0
const INNER_HALF := 11.0
const TOWER_HALF := 6.0

const MIDDLE_HEIGHT := 2.2
const INNER_HEIGHT := 4.5
const TOWER_HEIGHT := 7.0

const WORLD_SIZE := OUTER_HALF * 2.0
const BOUNDARY_HEIGHT := 19.0
const CEILING_HEIGHT := 20.0
const STAIR_WIDTH := 3.0
const STAIR_RUN_OUTER := 4.0
const STAIR_RUN_MIDDLE := 3.5
const STAIR_RUN_INNER := 3.5
const STAIR_INSET_MIDDLE := 2.5
const STAIR_INSET_INNER := 1.5
const NAV_GROUP := "nav_geometry"

const OUTER_CRATE_POSITIONS := [
	Vector3(20.0, 0.5, 6.0), Vector3(-20.0, 0.5, 6.0),
	Vector3(20.0, 0.5, -6.0), Vector3(-20.0, 0.5, -6.0),
]
const OUTER_PILLAR_POSITIONS := [
	Vector3(12.0, 1.5, 20.0), Vector3(-12.0, 1.5, 20.0),
	Vector3(12.0, 1.5, -20.0), Vector3(-12.0, 1.5, -20.0),
]
const MIDDLE_CRATE_POSITIONS := [
	Vector3(14.0, MIDDLE_HEIGHT + 0.5, 6.0), Vector3(-14.0, MIDDLE_HEIGHT + 0.5, 6.0),
	Vector3(14.0, MIDDLE_HEIGHT + 0.5, -6.0), Vector3(-14.0, MIDDLE_HEIGHT + 0.5, -6.0),
]
const INNER_CRATE_POSITIONS := [
	Vector3(8.5, INNER_HEIGHT + 0.5, 4.0), Vector3(-8.5, INNER_HEIGHT + 0.5, 4.0),
	Vector3(8.5, INNER_HEIGHT + 0.5, -4.0), Vector3(-8.5, INNER_HEIGHT + 0.5, -4.0),
]

const PLAYER_SPAWN := Vector3(0.0, 0.05, 22.5)
const GRUNT_SPAWNS := [
	Vector3(-18.0, 0.05, -15.0),
	Vector3(18.0, 0.05, -15.0),
	Vector3(-14.0, MIDDLE_HEIGHT + 0.05, 0.0),
	Vector3(0.0, MIDDLE_HEIGHT + 0.05, -14.0),
	Vector3(14.0, MIDDLE_HEIGHT + 0.05, 0.0),
	Vector3(-7.5, INNER_HEIGHT + 0.05, 4.5),
]
const BRUTE_SPAWN := Vector3(0.0, TOWER_HEIGHT + 0.05, -2.5)

const FLAT_PLAYER_SPAWN := Vector3(0.0, 0.05, 0.0)
const FLAT_GRUNT_SPAWNS := [
	Vector3(-4.0, 0.05, -8.0),
	Vector3(0.0, 0.05, -9.5),
	Vector3(4.0, 0.05, -8.0),
	Vector3(-12.0, 0.05, 12.0),
	Vector3(-11.5, 0.05, 12.0),
	Vector3(-11.0, 0.05, 12.0),
]
const FLAT_BRUTE_SPAWN := Vector3(0.0, 0.05, 8.0)
const FLAT_WORLD_SIZE := 30.0

## Tests load the same arena scene with this enabled to get predictable ground.
@export var flat_fixture: bool = false

@onready var player = $Player
@onready var hud = $HUD

var enemies_alive := 0
var ended := false

var _hitstop_id := 0
var _grass_mat: StandardMaterial3D
var _middle_mat: StandardMaterial3D
var _inner_mat: StandardMaterial3D
var _tower_mat: StandardMaterial3D
var _wood_mat: StandardMaterial3D
var _crate_mat: StandardMaterial3D
var _pillar_mat: StandardMaterial3D
var _cliff_mat: StandardMaterial3D


func _ready() -> void:
	_build_environment()
	_build_materials()
	if flat_fixture:
		_build_flat_geometry()
		_layout_flat_spawns()
	else:
		_build_geometry()
		_layout_arena_spawns()
	_build_navmesh()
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
	env.ambient_light_energy = 1.3

	var world_environment := WorldEnvironment.new()
	world_environment.environment = env
	add_child(world_environment)

	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-52.0, -35.0, 0.0)
	sun.light_energy = 1.5
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 80.0
	add_child(sun)

	# Cool fill from the opposite side keeps the tier faces and stair sides
	# readable inside the tall boundary cliffs.
	var fill := DirectionalLight3D.new()
	fill.rotation_degrees = Vector3(-25.0, 145.0, 0.0)
	fill.light_energy = 0.55
	fill.light_color = Color(0.72, 0.80, 1.0)
	fill.shadow_enabled = false
	add_child(fill)


func _build_materials() -> void:
	_grass_mat = _checker_material(Color(0.13, 0.20, 0.10), Color(0.20, 0.30, 0.15), 10.0)
	_middle_mat = _solid_material(Color(0.29, 0.29, 0.32))
	_inner_mat = _solid_material(Color(0.38, 0.36, 0.33))
	_tower_mat = _solid_material(Color(0.22, 0.21, 0.25))
	_wood_mat = _solid_material(Color(0.34, 0.22, 0.12))
	_crate_mat = _solid_material(Color(0.45, 0.30, 0.17))
	_pillar_mat = _solid_material(Color(0.48, 0.46, 0.42))
	_cliff_mat = _solid_material(Color(0.18, 0.19, 0.24))


func _build_geometry() -> void:
	# A square outer floor keeps the 48x48 footprint and gives the outer ring
	# broad corners. The three upper tiers are regular octagons so the four
	# stair routes can rotate 45 degrees between tiers without cutting the
	# rings in half.
	_add_box(
		Vector3(WORLD_SIZE, 0.5, WORLD_SIZE),
		Vector3(0.0, -0.25, 0.0),
		_grass_mat,
		true,
		true,
		"OuterFloor"
	)
	_add_tier("MiddleTier", MIDDLE_HALF, MIDDLE_HEIGHT, _middle_mat)
	_add_tier("InnerTier", INNER_HALF, INNER_HEIGHT, _inner_mat)
	_add_tier("CentralTower", TOWER_HALF, TOWER_HEIGHT, _tower_mat)

	# Tier 1: outer -> middle, on the four cardinal sides.
	for i in range(4):
		_add_stair(
			"StairOuter%d" % i,
			float(i) * 90.0,
			0.0,
			MIDDLE_HEIGHT,
			STAIR_RUN_OUTER,
			MIDDLE_HALF + STAIR_RUN_OUTER
		)
	# Tier 2: middle -> inner, rotated 45 degrees onto the octagon's diagonal
	# faces. The lower edge sits inside the six-metre ring so the ring stays
	# walkable around the back of the stair.
	for i in range(4):
		_add_stair(
			"StairMiddle%d" % i,
			float(i) * 90.0 + 45.0,
			MIDDLE_HEIGHT,
			INNER_HEIGHT - MIDDLE_HEIGHT,
			STAIR_RUN_MIDDLE,
			MIDDLE_HALF - STAIR_INSET_MIDDLE
		)
	# Tier 3: inner -> tower, back on the cardinal sides.
	for i in range(4):
		_add_stair(
			"StairInner%d" % i,
			float(i) * 90.0,
			INNER_HEIGHT,
			TOWER_HEIGHT - INNER_HEIGHT,
			STAIR_RUN_INNER,
			INNER_HALF - STAIR_INSET_INNER
		)

	_build_cover()
	_build_boundary()


## Builds a solid regular-octagon tier. The apothem is the distance from the
## centre to a side, so every ring direction has the same width.
func _add_tier(node_name: String, apothem: float, height: float, material: Material) -> void:
	var body := StaticBody3D.new()
	body.name = node_name
	body.collision_layer = 1
	body.collision_mask = 0

	var cut := apothem * tan(deg_to_rad(22.5))
	var ring := [
		Vector2(apothem, cut), Vector2(cut, apothem),
		Vector2(-cut, apothem), Vector2(-apothem, cut),
		Vector2(-apothem, -cut), Vector2(-cut, -apothem),
		Vector2(cut, -apothem), Vector2(apothem, -cut),
	]

	var points := PackedVector3Array()
	for p in ring:
		points.append(Vector3(p.x, 0.0, p.y))
	for p in ring:
		points.append(Vector3(p.x, height, p.y))
	var shape := ConvexPolygonShape3D.new()
	shape.points = points
	var collision := CollisionShape3D.new()
	collision.shape = shape
	body.add_child(collision)

	var surface := SurfaceTool.new()
	surface.begin(Mesh.PRIMITIVE_TRIANGLES)
	var center_top := Vector3(0.0, height, 0.0)
	for i in range(ring.size()):
		var next := (i + 1) % ring.size()
		var top_a := Vector3(ring[i].x, height, ring[i].y)
		var top_b := Vector3(ring[next].x, height, ring[next].y)
		var bottom_a := Vector3(ring[i].x, 0.0, ring[i].y)
		var bottom_b := Vector3(ring[next].x, 0.0, ring[next].y)
		var midpoint: Vector2 = (ring[i] + ring[next]) * 0.5
		var outward := Vector3(midpoint.x, 0.0, midpoint.y).normalized()
		# Top cap, with an explicit up normal.
		surface.set_normal(Vector3.UP)
		surface.add_vertex(top_a)
		surface.set_normal(Vector3.UP)
		surface.add_vertex(top_b)
		surface.set_normal(Vector3.UP)
		surface.add_vertex(center_top)
		# Side quad, with an explicit outward normal.
		surface.set_normal(outward)
		surface.add_vertex(bottom_a)
		surface.set_normal(outward)
		surface.add_vertex(bottom_b)
		surface.set_normal(outward)
		surface.add_vertex(top_b)
		surface.set_normal(outward)
		surface.add_vertex(bottom_a)
		surface.set_normal(outward)
		surface.add_vertex(top_b)
		surface.set_normal(outward)
		surface.add_vertex(top_a)

	var instance := MeshInstance3D.new()
	instance.mesh = surface.commit()
	instance.material_override = material
	body.add_child(instance)

	add_child(body)
	body.add_to_group(NAV_GROUP)


func _build_boundary() -> void:
	# Cliffs replace the old 3 m walls. Their tops sit below the invisible
	# 20 m ceiling so a full jump/dash chain still cannot leave the arena.
	_add_perimeter_walls(WORLD_SIZE, BOUNDARY_HEIGHT, _cliff_mat, "Cliff")
	_add_ceiling(WORLD_SIZE)


func _add_perimeter_walls(size: float, height: float, material: Material, prefix: String) -> void:
	var half := size * 0.5
	var wall_size := size + 2.0
	for side in [
		[Vector3(1.0, height, wall_size), Vector3(-half - 0.5, height * 0.5, 0.0), "%sWest" % prefix],
		[Vector3(1.0, height, wall_size), Vector3(half + 0.5, height * 0.5, 0.0), "%sEast" % prefix],
		[Vector3(wall_size, height, 1.0), Vector3(0.0, height * 0.5, -half - 0.5), "%sNorth" % prefix],
		[Vector3(wall_size, height, 1.0), Vector3(0.0, height * 0.5, half + 0.5), "%sSouth" % prefix],
	]:
		_add_box(side[0], side[1], material, true, true, side[2])


func _add_ceiling(size: float) -> void:
	# Invisible ceiling so upward dashes and jumps cannot leave the arena.
	var wall_size := size + 2.0
	_add_box(
		Vector3(wall_size, 0.5, wall_size),
		Vector3(0.0, CEILING_HEIGHT + 0.25, 0.0),
		null,
		false,
		false,
		"Ceiling"
	)


func _build_cover() -> void:
	var cover := Node3D.new()
	cover.name = "Cover"
	add_child(cover)

	# Low crates break line of sight and double as jump practice.
	for pos in OUTER_CRATE_POSITIONS:
		_add_box(Vector3(1.4, 1.0, 1.4), pos, _crate_mat, true, true, "OuterCrate%d" % cover.get_child_count(), cover)

	# Tall pillars cut the long outer-ring sightlines.
	for pos in OUTER_PILLAR_POSITIONS:
		_add_box(Vector3(1.0, 3.0, 1.0), pos, _pillar_mat, true, true, "OuterPillar%d" % cover.get_child_count(), cover)

	# The middle ring gets scattered blocks, kept clear of stair mouths.
	for pos in MIDDLE_CRATE_POSITIONS:
		_add_box(Vector3(1.2, 1.0, 1.2), pos, _crate_mat, true, true, "MiddleCrate%d" % cover.get_child_count(), cover)

	# One low block per inner-ring quadrant leaves the tower stairs open.
	for pos in INNER_CRATE_POSITIONS:
		_add_box(Vector3(1.0, 1.0, 1.0), pos, _crate_mat, true, true, "InnerCrate%d" % cover.get_child_count(), cover)


func _build_flat_geometry() -> void:
	var flat_mat := _checker_material(Color(0.115, 0.125, 0.155), Color(0.165, 0.175, 0.21), 7.5)
	_add_box(
		Vector3(FLAT_WORLD_SIZE, 0.5, FLAT_WORLD_SIZE),
		Vector3(0.0, -0.25, 0.0),
		flat_mat,
		true,
		true,
		"FlatFloor"
	)

	var wall_mat := _solid_material(Color(0.14, 0.15, 0.19))
	_add_perimeter_walls(FLAT_WORLD_SIZE, 3.0, wall_mat, "FlatWall")
	_add_ceiling(FLAT_WORLD_SIZE)

	# A low platform gives mechanics tests a predictable ledge without the
	# tier geometry of the real arena.
	_add_box(
		Vector3(4.0, 1.0, 4.0),
		Vector3(10.0, 0.5, 10.0),
		_solid_material(Color(0.28, 0.28, 0.31)),
		true,
		true,
		"TestPlatform"
	)


func _add_stair(
	node_name: String,
	yaw_degrees: float,
	base_y: float,
	rise: float,
	run: float,
	start_distance: float,
	width: float = STAIR_WIDTH
) -> void:
	var body := StaticBody3D.new()
	body.name = node_name
	body.collision_layer = 1
	body.collision_mask = 0
	body.position = Vector3(0.0, base_y, 0.0)
	body.rotation.y = deg_to_rad(yaw_degrees)

	var half_width := width * 0.5
	var z_low := -start_distance
	var z_high := -(start_distance - run)
	var base := -0.6

	# Smooth wedge collision. The top face is the walkable ramp.
	var wedge := ConvexPolygonShape3D.new()
	wedge.points = PackedVector3Array([
		Vector3(-half_width, 0.0, z_low), Vector3(half_width, 0.0, z_low),
		Vector3(-half_width, rise, z_high), Vector3(half_width, rise, z_high),
		Vector3(-half_width, base, z_low), Vector3(half_width, base, z_low),
		Vector3(-half_width, base, z_high), Vector3(half_width, base, z_high),
	])
	var collision := CollisionShape3D.new()
	collision.shape = wedge
	body.add_child(collision)

	# Visual steps sit on top of the smooth ramp. Their tops follow the ramp
	# height at the middle of each tread, with a small sink offset, so the
	# capsule does not visibly cut through a full riser. They have no collision.
	var steps := maxi(int(ceil(rise / 0.18)), 2)
	var depth := run / float(steps)
	for i in range(steps):
		var top := rise * (float(i) + 0.5) / float(steps) - 0.03
		var step_mesh := BoxMesh.new()
		step_mesh.size = Vector3(width, top - base, depth + 0.01)
		var step := MeshInstance3D.new()
		step.mesh = step_mesh
		step.material_override = _wood_mat
		step.position = Vector3(
			0.0,
			base + float(step_mesh.size.y) * 0.5,
			z_low + depth * (float(i) + 0.5)
		)
		body.add_child(step)

	add_child(body)
	body.add_to_group(NAV_GROUP)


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


func _layout_arena_spawns() -> void:
	_layout_spawns(PLAYER_SPAWN, GRUNT_SPAWNS, BRUTE_SPAWN)


func _layout_flat_spawns() -> void:
	_layout_spawns(FLAT_PLAYER_SPAWN, FLAT_GRUNT_SPAWNS, FLAT_BRUTE_SPAWN)


## Spawn constants are the runtime source of truth; the scene keeps matching
## preview positions for editing convenience.
func _layout_spawns(player_spawn: Vector3, grunt_spawns: Array, brute_spawn: Vector3) -> void:
	player.global_position = player_spawn
	for i in range(grunt_spawns.size()):
		var grunt = get_node("Grunt%d" % (i + 1))
		grunt.global_position = grunt_spawns[i]
	get_node("Brute").global_position = brute_spawn
	_capture_posts()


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
