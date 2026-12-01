extends "res://scripts/simulation/level_simulation.gd"

## A seeded coastal town blockout: plaza with an animated fountain, market
## street, two climbable towers, piers over the water, and a field strip.
## The occupying force is fixed at fifteen enemies across four district
## identities; clearing them all ends the run.

const BuildingKit = preload("res://scripts/building_kit.gd")
const FriendlyBlobScript = preload("res://scripts/friendly_blob.gd")
const TRAINING_DUMMY_SCENE = preload("res://scenes/training_dummy.tscn")

const WORLD_SIZE := Vector2(110.0, 80.0)
const LAND_MIN := Vector3(-34.0, 0.0, -40.0)
const LAND_MAX := Vector3(55.0, 0.0, 26.0)
const WATER_LEVEL := -1.2
const WATER_KILL_Y := -1.45
const CLIFF_HEIGHT := 12.0
const TOWER_HEIGHT := BuildingKit.TOWER_HEIGHT

const PLAZA_CENTER := Vector3(8.0, 0.0, -6.0)
const PLAZA_PATH_TARGET := Vector3(8.0, 0.2, 2.0)
const TOWER_POSITIONS := [
	Vector3(-6.0, 0.0, -20.0),
	Vector3(22.0, 0.0, -20.0),
]

const PLAYER_SPAWN := Vector3(44.0, 0.05, 14.0)
## Four safe co-op entries around the single-player spawn point.
const PLAYER_SPAWN_OFFSETS := [
	Vector3.ZERO,
	Vector3(2.0, 0.0, 0.0),
	Vector3(0.0, 0.0, 2.0),
	Vector3(2.0, 0.0, 2.0),
]

## A three-sided practice yard immediately north of the east-gate spawn. The
## south side is open to the spawn so the blob and dummies are the first things
## the player sees, and the yard never gates the route into town.
const TRAINING_YARD_CENTER := Vector3(47.5, 0.0, 9.5)
const TRAINING_YARD_SIZE := Vector2(7.0, 8.0)
const TRAINING_BLOB_POSITION := Vector3(45.5, 0.065, 12.0)
const TRAINING_DUMMY_POSITIONS := [
	Vector3(47.5, 0.065, 7.5),
	Vector3(49.5, 0.065, 9.5),
	Vector3(47.0, 0.065, 10.5),
]

const PLAZA_GRUNT_SPAWNS := [
	Vector3(3.0, 0.05, -2.0),
	Vector3(13.0, 0.05, -2.0),
]
const PLAZA_SUMMONER_SPAWN := Vector3(8.0, 0.05, 1.0)
## The market mixes a fast pincer with a ranged threat and a forward grunt.
## The forward dagger is the lone first fight on the east approach.
const MARKET_GRUNT_SPAWN := Vector3(7.0, 0.05, 9.0)
const MARKET_DAGGER_SPAWNS := [
	Vector3(26.0, 0.05, 18.0),
	Vector3(10.0, 0.05, 14.0),
]
const MARKET_ARCHER_SPAWN := Vector3(30.0, 0.05, 12.0)
const DOCKS_GRUNT_SPAWNS := [
	Vector3(-20.0, 0.25, 30.0),
	Vector3(-4.0, 0.25, 30.0),
]
const DOCKS_BRUTE_SPAWN := Vector3(-12.0, 0.05, 23.0)
## Ground level with a clear lane down the waterfront, so it can kite.
const DOCKS_ARCHER_SPAWN := Vector3(-18.0, 0.05, 21.0)
const FIELD_GRUNT_SPAWNS := [
	Vector3(38.0, 0.05, -22.0),
]
const FIELD_BRUTE_SPAWN := Vector3(40.0, 0.05, -26.0)
const FIELD_ARCHER_SPAWN := Vector3(33.0, 0.05, -18.0)
const FIELD_DAGGER_SPAWN := Vector3(43.0, 0.05, -17.0)

const HOUSE_LAYOUT := [
	[Vector3(-30.0, 0.0, -30.0), 0.0, Vector2(6.0, 5.0)],
	[Vector3(-20.0, 0.0, -30.0), 0.0, Vector2(6.0, 5.0)],
	[Vector3(-8.0, 0.0, -30.0), 0.0, Vector2(6.0, 5.0)],
	[Vector3(4.0, 0.0, -30.0), 0.0, Vector2(6.0, 5.0)],
	[Vector3(14.0, 0.0, -30.0), 0.0, Vector2(6.0, 5.0)],
	[Vector3(26.0, 0.0, -30.0), 0.0, Vector2(6.0, 5.0)],
	[Vector3(36.0, 0.0, -30.0), 0.0, Vector2(6.0, 5.0)],
	[Vector3(46.0, 0.0, -30.0), 0.0, Vector2(6.0, 5.0)],
	[Vector3(-28.0, 0.0, -18.0), PI * 0.5, Vector2(6.0, 5.0)],
	[Vector3(-28.0, 0.0, -10.0), PI * 0.5, Vector2(6.0, 5.0)],
	[Vector3(-28.0, 0.0, -2.0), PI * 0.5, Vector2(6.0, 5.0)],
	[Vector3(-28.0, 0.0, 8.0), PI * 0.5, Vector2(6.0, 5.0)],
	[Vector3(-28.0, 0.0, 16.0), PI * 0.5, Vector2(6.0, 5.0)],
	[Vector3(-28.0, 0.0, 22.5), PI * 0.5, Vector2(6.0, 5.0)],
	[Vector3(34.0, 0.0, -12.0), -PI * 0.5, Vector2(6.0, 5.0)],
	[Vector3(34.0, 0.0, -4.0), -PI * 0.5, Vector2(6.0, 5.0)],
	[Vector3(34.0, 0.0, 4.0), -PI * 0.5, Vector2(6.0, 5.0)],
	[Vector3(34.0, 0.0, 12.0), -PI * 0.5, Vector2(6.0, 5.0)],
	[Vector3(34.0, 0.0, 20.0), -PI * 0.5, Vector2(6.0, 5.0)],
	[Vector3(-4.0, 0.0, 9.0), PI * 0.5, Vector2(5.0, 4.0)],
	[Vector3(-4.0, 0.0, 15.0), PI * 0.5, Vector2(5.0, 4.0)],
	[Vector3(-4.0, 0.0, 21.0), PI * 0.5, Vector2(5.0, 4.0)],
	[Vector3(20.0, 0.0, 9.0), -PI * 0.5, Vector2(5.0, 4.0)],
	[Vector3(20.0, 0.0, 15.0), -PI * 0.5, Vector2(5.0, 4.0)],
	[Vector3(20.0, 0.0, 21.0), -PI * 0.5, Vector2(5.0, 4.0)],
	[Vector3(-14.0, 0.0, 2.0), 0.0, Vector2(6.0, 5.0)],
	[Vector3(26.0, 0.0, 2.0), PI, Vector2(6.0, 5.0)],
	[Vector3(28.0, 0.0, 22.0), 0.0, Vector2(6.0, 5.0)],
	[Vector3(-20.0, 0.0, 8.0), 0.0, Vector2(6.0, 5.0)],
	[Vector3(-20.0, 0.0, -4.0), 0.0, Vector2(6.0, 5.0)],
]

const MARKET_STALL_LAYOUT := [
	[Vector3(2.0, 0.0, 8.0), PI * 0.5, 0],
	[Vector3(2.0, 0.0, 12.0), PI * 0.5, 1],
	[Vector3(2.0, 0.0, 16.0), PI * 0.5, 2],
	[Vector3(2.0, 0.0, 20.0), PI * 0.5, 3],
	[Vector3(2.0, 0.0, 24.0), PI * 0.5, 0],
	[Vector3(14.0, 0.0, 10.0), -PI * 0.5, 1],
	[Vector3(14.0, 0.0, 14.0), -PI * 0.5, 2],
	[Vector3(14.0, 0.0, 18.0), -PI * 0.5, 3],
	[Vector3(14.0, 0.0, 22.0), -PI * 0.5, 0],
]

const TREE_POSITIONS := [
	Vector3(31.0, 0.0, -19.0),
	Vector3(35.0, 0.0, -20.0),
	Vector3(39.0, 0.0, -19.0),
	Vector3(43.0, 0.0, -20.0),
	Vector3(47.0, 0.0, -19.0),
	Vector3(50.0, 0.0, -23.0),
	Vector3(33.0, 0.0, -25.0),
	Vector3(37.0, 0.0, -25.0),
	Vector3(45.0, 0.0, -25.0),
]

## Layout jitter and palette choices come from this seed. Geometry is stable
## for a given seed so the smoke test and visual reviews see the same town.
@export var layout_seed: int = 20261130

var _rng := RandomNumberGenerator.new()
var _kit: BuildingKit
var _fountain: BuildingKit.FountainParts
var _fountain_time := 0.0
var _ground_mat: StandardMaterial3D
var _paving_mat: StandardMaterial3D
var _sand_mat: StandardMaterial3D
var _cliff_mat: StandardMaterial3D
var _field_mat: StandardMaterial3D
var _water_mat: StandardMaterial3D


func _tune_environment(
	env: Environment,
	sky_mat: ProceduralSkyMaterial,
	sun: DirectionalLight3D,
	fill: DirectionalLight3D
) -> void:
	sky_mat.sky_top_color = Color(0.19, 0.28, 0.47)
	sky_mat.sky_horizon_color = Color(1.0, 0.62, 0.34)
	sky_mat.ground_bottom_color = Color(0.10, 0.09, 0.12)
	sky_mat.ground_horizon_color = Color(0.52, 0.33, 0.20)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.ambient_light_energy = 1.15

	sun.rotation_degrees = Vector3(-18.0, -52.0, 0.0)
	sun.light_color = Color(1.0, 0.79, 0.55)
	sun.light_energy = 1.9
	sun.directional_shadow_max_distance = 130.0

	fill.rotation_degrees = Vector3(-30.0, 135.0, 0.0)
	fill.light_energy = 0.38
	fill.light_color = Color(0.62, 0.74, 1.0)


func _build_materials() -> void:
	_ground_mat = Blockout.checker_material(
		Color(0.24, 0.29, 0.16),
		Color(0.31, 0.35, 0.20),
		16.0
	)
	_paving_mat = Blockout.solid_material(Color(0.60, 0.53, 0.41), 0.95)
	_sand_mat = Blockout.solid_material(Color(0.66, 0.59, 0.43), 0.98)
	_cliff_mat = Blockout.solid_material(Color(0.30, 0.28, 0.27), 0.98)
	_field_mat = Blockout.solid_material(Color(0.48, 0.44, 0.22), 0.98)
	_water_mat = StandardMaterial3D.new()
	_water_mat.albedo_color = Color(0.10, 0.30, 0.44, 0.88)
	_water_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_water_mat.roughness = 0.16
	_water_mat.metallic = 0.28
	_water_mat.emission_enabled = true
	_water_mat.emission = Color(0.03, 0.10, 0.15)
	_water_mat.emission_energy_multiplier = 0.4


func _build_level_geometry() -> void:
	_build_materials()
	_rng.seed = layout_seed
	_kit = BuildingKit.new(self, _rng)
	_build_ground_and_water()
	_build_cliffs()
	_build_plaza()
	_build_houses()
	_build_market()
	_build_towers()
	_build_docks()
	_build_fields()
	_build_training_yard()


func _build_ground_and_water() -> void:
	var land_size := Vector3(
		LAND_MAX.x - LAND_MIN.x,
		1.0,
		LAND_MAX.z - LAND_MIN.z
	)
	var land_center := Vector3(
		(LAND_MIN.x + LAND_MAX.x) * 0.5,
		-0.5,
		(LAND_MIN.z + LAND_MAX.z) * 0.5
	)
	_add_box(land_size, land_center, _ground_mat, true, true, "Land")

	var water := MeshInstance3D.new()
	water.name = "Water"
	var plane := PlaneMesh.new()
	plane.size = WORLD_SIZE
	water.mesh = plane
	water.material_override = _water_mat
	water.position = Vector3(0.0, WATER_LEVEL, 0.0)
	water.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(water)
	water.add_to_group("water")

	# Sandy shoreline strips read as the edge between town and harbour.
	Blockout.visual_box(
		self,
		Vector3(2.0, 0.05, LAND_MAX.z - LAND_MIN.z),
		Vector3(LAND_MIN.x + 1.0, 0.03, (LAND_MIN.z + LAND_MAX.z) * 0.5),
		_sand_mat
	)
	Blockout.visual_box(
		self,
		Vector3(LAND_MAX.x - LAND_MIN.x, 0.05, 2.0),
		Vector3((LAND_MIN.x + LAND_MAX.x) * 0.5, 0.03, LAND_MAX.z - 1.0),
		_sand_mat
	)

	# Paving is render-only; the land slab remains the walkable surface.
	Blockout.visual_cylinder(self, 15.0, 0.04, PLAZA_CENTER + Vector3.UP * 0.04, _paving_mat, 32)
	Blockout.visual_box(self, Vector3(10.0, 0.04, 20.0), Vector3(8.0, 0.04, 16.0), _paving_mat)
	Blockout.visual_box(self, Vector3(8.0, 0.04, 22.0), Vector3(-10.0, 0.04, 14.0), _paving_mat)
	Blockout.visual_box(self, Vector3(24.0, 0.04, 7.0), Vector3(36.0, 0.04, 14.0), _paving_mat)


func _build_cliffs() -> void:
	# The land touches the north and east world bounds, so stone cliffs close
	# those sides. West and south drop into the harbour kill plane.
	_add_box(
		Vector3(LAND_MAX.x - LAND_MIN.x + 4.0, CLIFF_HEIGHT, 3.0),
		Vector3((LAND_MIN.x + LAND_MAX.x) * 0.5, CLIFF_HEIGHT * 0.5, LAND_MIN.z),
		_cliff_mat,
		true,
		true,
		"NorthCliff"
	)
	_add_box(
		Vector3(3.0, CLIFF_HEIGHT, LAND_MAX.z - LAND_MIN.z + 4.0),
		Vector3(LAND_MAX.x, CLIFF_HEIGHT * 0.5, (LAND_MIN.z + LAND_MAX.z) * 0.5),
		_cliff_mat,
		true,
		true,
		"EastCliff"
	)

	for i in range(10):
		var x := LAND_MIN.x + 4.0 + _rng.randf_range(0.0, LAND_MAX.x - LAND_MIN.x - 8.0)
		Blockout.visual_box(
			self,
			Vector3(_rng.randf_range(1.2, 2.8), _rng.randf_range(0.5, 1.4), 2.2),
			Vector3(x, CLIFF_HEIGHT + _rng.randf_range(0.0, 0.4), LAND_MIN.z),
			_cliff_mat
		)
	for i in range(8):
		var z := LAND_MIN.z + 6.0 + _rng.randf_range(0.0, LAND_MAX.z - LAND_MIN.z - 12.0)
		Blockout.visual_box(
			self,
			Vector3(2.2, _rng.randf_range(0.5, 1.3), _rng.randf_range(1.2, 2.8)),
			Vector3(LAND_MAX.x, CLIFF_HEIGHT + _rng.randf_range(0.0, 0.4), z),
			_cliff_mat
		)


func _build_plaza() -> void:
	_fountain = _kit.add_fountain(PLAZA_CENTER)
	for pos in [
		Vector3(-2.0, 0.0, -6.0),
		Vector3(18.0, 0.0, -6.0),
		Vector3(8.0, 0.0, -16.0),
		Vector3(8.0, 0.0, 4.0),
	]:
		_add_lamp(pos)


func _add_lamp(pos: Vector3) -> void:
	Blockout.box(
		self,
		Vector3(0.18, 3.4, 0.18),
		pos + Vector3.UP * 1.7,
		Blockout.solid_material(Color(0.16, 0.15, 0.16)),
		true,
		true,
		"LampPost"
	)
	var glow := Blockout.visual_box(
		self,
		Vector3(0.34, 0.45, 0.34),
		pos + Vector3.UP * 3.55,
		Blockout.solid_material(Color(1.0, 0.72, 0.32))
	)
	glow.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var light := OmniLight3D.new()
	light.position = pos + Vector3.UP * 3.6
	light.light_color = Color(1.0, 0.72, 0.38)
	light.light_energy = 0.8
	light.omni_range = 8.0
	light.shadow_enabled = false
	add_child(light)


func _build_houses() -> void:
	for spec in HOUSE_LAYOUT:
		_kit.add_house(spec[0], spec[1], spec[2])


func _build_market() -> void:
	for spec in MARKET_STALL_LAYOUT:
		_kit.add_stall(spec[0], spec[1], spec[2])


func _build_towers() -> void:
	for pos in TOWER_POSITIONS:
		_kit.add_tower(pos, 0.0)


func _build_docks() -> void:
	_kit.add_pier(Vector3(-20.0, 0.0, 24.0), 14.0, 4.5)
	_kit.add_pier(Vector3(-4.0, 0.0, 24.0), 14.0, 4.5)

	# Dockside cargo makes the waterfront read as a working harbour.
	Blockout.box(
		self,
		Vector3(1.3, 1.0, 1.3),
		Vector3(-25.0, 0.5, 22.5),
		Blockout.solid_material(Color(0.45, 0.30, 0.17)),
		true,
		true,
		"CargoCrate"
	)
	Blockout.box(
		self,
		Vector3(1.0, 0.8, 1.0),
		Vector3(-23.4, 0.4, 23.4),
		Blockout.solid_material(Color(0.40, 0.27, 0.16)),
		true,
		true,
		"CargoCrate"
	)
	Blockout.box(
		self,
		Vector3(1.2, 0.9, 1.2),
		Vector3(-0.5, 0.45, 22.2),
		Blockout.solid_material(Color(0.44, 0.29, 0.17)),
		true,
		true,
		"CargoCrate"
	)


func _build_fields() -> void:
	Blockout.visual_box(
		self,
		Vector3(20.0, 0.05, 12.0),
		Vector3(40.0, 0.03, -22.0),
		_field_mat
	)
	for i in range(5):
		Blockout.visual_box(
			self,
			Vector3(19.0, 0.03, 0.18),
			Vector3(40.0, 0.06, -27.0 + float(i) * 2.2),
			Blockout.solid_material(Color(0.38, 0.35, 0.17))
		)
	for pos in TREE_POSITIONS:
		_kit.add_tree(pos)

	# A light post-and-rail fence separates the field strip from the street.
	var fence_mat := Blockout.solid_material(Color(0.38, 0.25, 0.14))
	for i in range(11):
		var x := 30.0 + float(i) * 2.0
		Blockout.visual_box(self, Vector3(0.12, 1.0, 0.12), Vector3(x, 0.5, -15.0), fence_mat)
	Blockout.visual_box(self, Vector3(20.0, 0.1, 0.1), Vector3(40.0, 0.78, -15.0), fence_mat)
	Blockout.visual_box(self, Vector3(20.0, 0.1, 0.1), Vector3(40.0, 0.42, -15.0), fence_mat)


func _build_training_yard() -> void:
	Blockout.visual_box(
		self,
		Vector3(TRAINING_YARD_SIZE.x, 0.02, TRAINING_YARD_SIZE.y),
		TRAINING_YARD_CENTER + Vector3.UP * 0.055,
		_sand_mat
	)
	_build_yard_fence(Blockout.solid_material(Color(0.38, 0.25, 0.14)))

	var blob := FriendlyBlobScript.new()
	blob.name = "FriendlyBlob"
	blob.position = TRAINING_BLOB_POSITION
	add_child(blob)

	for i in range(TRAINING_DUMMY_POSITIONS.size()):
		var dummy: Node3D = TRAINING_DUMMY_SCENE.instantiate()
		dummy.name = "TrainingDummy%d" % (i + 1)
		dummy.position = TRAINING_DUMMY_POSITIONS[i]
		dummy.rotation.y = PI
		add_child(dummy)


func _build_yard_fence(mat: Material) -> void:
	var half := TRAINING_YARD_SIZE * 0.5
	var min_x := TRAINING_YARD_CENTER.x - half.x
	var max_x := TRAINING_YARD_CENTER.x + half.x
	var min_z := TRAINING_YARD_CENTER.z - half.y
	var max_z := TRAINING_YARD_CENTER.z + half.y

	for y in [0.45, 0.85]:
		_yard_rail(
			Vector3(TRAINING_YARD_SIZE.x, 0.12, 0.12),
			Vector3(TRAINING_YARD_CENTER.x, y, min_z),
			mat
		)
		_yard_rail(
			Vector3(0.12, 0.12, TRAINING_YARD_SIZE.y),
			Vector3(min_x, y, TRAINING_YARD_CENTER.z),
			mat
		)
		_yard_rail(
			Vector3(0.12, 0.12, TRAINING_YARD_SIZE.y),
			Vector3(max_x, y, TRAINING_YARD_CENTER.z),
			mat
		)

	for pos in [
		Vector3(min_x, 0.0, min_z),
		Vector3(max_x, 0.0, min_z),
		Vector3(min_x, 0.0, max_z),
		Vector3(max_x, 0.0, max_z),
		Vector3(TRAINING_YARD_CENTER.x, 0.0, min_z),
		Vector3(min_x, 0.0, TRAINING_YARD_CENTER.z),
		Vector3(max_x, 0.0, TRAINING_YARD_CENTER.z),
	]:
		Blockout.visual_box(
			self,
			Vector3(0.18, 1.25, 0.18),
			pos + Vector3.UP * 0.625,
			mat
		)


func _yard_rail(size: Vector3, pos: Vector3, mat: Material) -> void:
	Blockout.visual_box(self, size, pos, mat)


func get_player_spawn_position(slot_id: int) -> Vector3:
	var index := posmod(slot_id, PLAYER_SPAWN_OFFSETS.size())
	return PLAYER_SPAWN + PLAYER_SPAWN_OFFSETS[index]


## A reconnect may not resume inside the harbour kill plane or outside the
## playable footprint. The generic ground probe then rejects water and mid-air
## points, so an unsafe save falls back to the slot spawn instead.
func _is_reconnect_position_allowed(position: Vector3, _slot_id: int) -> bool:
	if position.y <= WATER_KILL_Y + 0.01:
		return false
	if position.y > CLIFF_HEIGHT * 4.0:
		return false
	return absf(position.x) <= WORLD_SIZE.x and absf(position.z) <= WORLD_SIZE.y


func _layout_spawns() -> void:
	if spawn_local_player:
		spawn_player_slot(0, PLAYER_SPAWN)
	# Plaza: the summoner boss plus a grunt honour guard.
	spawn_enemy("PlazaSummoner", PLAZA_SUMMONER_SPAWN, "summoner")
	spawn_enemy_group("PlazaGrunt", PLAZA_GRUNT_SPAWNS, "grunt")
	# Market: two dagger skirmishers, an archer, and one grunt.
	spawn_enemy_group("MarketDagger", MARKET_DAGGER_SPAWNS, "dagger")
	spawn_enemy("MarketArcher", MARKET_ARCHER_SPAWN, "archer")
	spawn_enemy("MarketGrunt1", MARKET_GRUNT_SPAWN, "grunt")
	# Docks: open-ground archer pressure behind grunts and a brute.
	spawn_enemy("DocksArcher", DOCKS_ARCHER_SPAWN, "archer")
	spawn_enemy_group("DocksGrunt", DOCKS_GRUNT_SPAWNS, "grunt")
	spawn_enemy("DocksBrute", DOCKS_BRUTE_SPAWN, "brute")
	# Fields: the mixed fight that teaches target priority.
	spawn_enemy("FieldArcher", FIELD_ARCHER_SPAWN, "archer")
	spawn_enemy("FieldDagger", FIELD_DAGGER_SPAWN, "dagger")
	spawn_enemy_group("FieldGrunt", FIELD_GRUNT_SPAWNS, "grunt")
	spawn_enemy("FieldBrute", FIELD_BRUTE_SPAWN, "brute")


func _process(delta: float) -> void:
	_fountain_time += delta
	if _fountain != null:
		_fountain.animate(_fountain_time)


## Environmental death belongs to the simulation, not to the local HUD or
## scene driver. It keeps running after a run ends so the world stays live.
func _simulate(_delta: float) -> void:
	for body in players:
		if body.is_alive() and body.global_position.y < WATER_KILL_Y:
			body.take_damage(
				body.max_health + 1.0,
				body.global_position + Vector3.UP,
				"harbour"
			)
	# A shove off a pier must still count toward the clear, otherwise a drowned
	# enemy would leave the district permanently uncleared.
	for enemy in enemies:
		if is_instance_valid(enemy) and enemy.is_alive() \
			and enemy.global_position.y < WATER_KILL_Y:
			enemy.apply_hit(enemy.max_health + 1.0, 0.0, Vector3.ZERO, "finisher")
