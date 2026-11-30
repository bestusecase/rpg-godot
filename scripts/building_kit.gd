extends RefCounted

## Reusable builders for the town's dressed blockout. Houses share the box and
## roof helpers; each district adds its own builder (stall, tower, dock, tree)
## without rewriting those primitives.

const Blockout = preload("res://scripts/blockout_kit.gd")

const TOWER_HEIGHT := 8.5
const TOWER_LANDING_Y := 4.25

const WALL_COLORS := [
	Color(0.93, 0.80, 0.62),
	Color(0.90, 0.66, 0.55),
	Color(0.78, 0.74, 0.88),
	Color(0.65, 0.80, 0.74),
	Color(0.94, 0.88, 0.70),
	Color(0.72, 0.79, 0.90),
]
const ROOF_COLORS := [
	Color(0.66, 0.27, 0.17),
	Color(0.52, 0.21, 0.16),
	Color(0.38, 0.30, 0.45),
	Color(0.44, 0.31, 0.21),
]
const AWNING_COLORS := [
	Color(0.78, 0.20, 0.22),
	Color(0.93, 0.86, 0.72),
	Color(0.20, 0.38, 0.62),
	Color(0.92, 0.62, 0.22),
]


class FountainParts:
	var water_root: Node3D
	var jets: Array[MeshInstance3D] = []
	var ripples: Array[MeshInstance3D] = []

	func animate(time: float) -> void:
		if not is_instance_valid(water_root):
			return
		water_root.position.y = sin(time * 2.4) * 0.025
		for i in range(jets.size()):
			jets[i].scale.y = 0.78 + sin(time * 4.5 + float(i)) * 0.22
		for i in range(ripples.size()):
			var pulse := 1.0 + sin(time * 2.0 + float(i) * 1.7) * 0.1
			ripples[i].scale = Vector3(pulse, 1.0, pulse)


var root: Node3D
var rng: RandomNumberGenerator

var _stone_mat: StandardMaterial3D
var _stone_dark_mat: StandardMaterial3D
var _wood_mat: StandardMaterial3D
var _counter_mat: StandardMaterial3D
var _door_mat: StandardMaterial3D
var _window_mat: StandardMaterial3D
var _water_mat: StandardMaterial3D
var _trunk_mat: StandardMaterial3D
var _leaf_mats: Array[StandardMaterial3D] = []
var _roof_mats := {}
var _wall_mats := {}
var _awning_mats := {}


func _init(parent: Node3D, generator: RandomNumberGenerator) -> void:
	root = parent
	rng = generator
	_stone_mat = Blockout.solid_material(Color(0.56, 0.51, 0.45))
	_stone_dark_mat = Blockout.solid_material(Color(0.38, 0.35, 0.33))
	_wood_mat = Blockout.solid_material(Color(0.36, 0.23, 0.13), 0.9)
	_counter_mat = Blockout.solid_material(Color(0.46, 0.30, 0.17), 0.9)
	_door_mat = Blockout.solid_material(Color(0.28, 0.17, 0.10), 0.9)
	_window_mat = Blockout.solid_material(Color(0.30, 0.42, 0.55), 0.35)
	_window_mat.emission_enabled = true
	_window_mat.emission = Color(0.95, 0.66, 0.30)
	_window_mat.emission_energy_multiplier = 0.35
	_water_mat = StandardMaterial3D.new()
	_water_mat.albedo_color = Color(0.28, 0.58, 0.78, 0.72)
	_water_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_water_mat.roughness = 0.15
	_water_mat.metallic = 0.15
	_trunk_mat = Blockout.solid_material(Color(0.32, 0.22, 0.13), 0.95)
	for color in [
		Color(0.20, 0.38, 0.19),
		Color(0.27, 0.46, 0.22),
		Color(0.16, 0.32, 0.18),
	]:
		_leaf_mats.append(Blockout.solid_material(color))


func add_house(pos: Vector3, yaw: float, footprint: Vector2) -> Node3D:
	var width: float = footprint.x + rng.randf_range(-0.25, 0.25)
	var depth: float = footprint.y + rng.randf_range(-0.25, 0.25)
	var height := rng.randf_range(3.8, 5.3)
	var wall_color: Color = WALL_COLORS[rng.randi_range(0, WALL_COLORS.size() - 1)]
	var roof_color: Color = ROOF_COLORS[rng.randi_range(0, ROOF_COLORS.size() - 1)]

	var house := Node3D.new()
	house.name = "House"
	house.position = pos + Vector3(
		rng.randf_range(-0.2, 0.2),
		0.0,
		rng.randf_range(-0.2, 0.2)
	)
	house.rotation.y = yaw
	house.add_to_group("buildings")
	root.add_child(house)

	Blockout.box(
		house,
		Vector3(width, height, depth),
		Vector3(0.0, height * 0.5, 0.0),
		_wall_material(wall_color),
		true,
		true,
		"Walls"
	)
	Blockout.prism(
		house,
		Vector3(width + 0.7, rng.randf_range(1.4, 2.2), depth + 0.7),
		Vector3(0.0, height, 0.0),
		_roof_material(roof_color),
		"Roof"
	)

	# Front door and warm windows are render-only details. The shell is solid.
	Blockout.visual_box(
		house,
		Vector3(1.0, 2.0, 0.08),
		Vector3(0.0, 1.0, depth * 0.5 + 0.03),
		_door_mat
	)
	for side in [-1.0, 1.0]:
		Blockout.visual_box(
			house,
			Vector3(0.7, 0.8, 0.06),
			Vector3(side * width * 0.28, height * 0.62, depth * 0.5 + 0.02),
			_window_mat
		)
	Blockout.visual_box(
		house,
		Vector3(width + 0.16, 0.22, depth + 0.16),
		Vector3(0.0, 0.11, 0.0),
		_stone_dark_mat
	)

	if rng.randf() < 0.55:
		Blockout.visual_box(
			house,
			Vector3(0.5, 1.5, 0.5),
			Vector3(width * 0.28, height + 0.85, depth * 0.18),
			_stone_dark_mat
		)
	return house


func add_stall(pos: Vector3, yaw: float, awning_index: int) -> Node3D:
	var stall := Node3D.new()
	stall.name = "Stall"
	stall.position = pos
	stall.rotation.y = yaw
	stall.add_to_group("market_stalls")
	root.add_child(stall)

	Blockout.box(
		stall,
		Vector3(2.5, 0.95, 1.0),
		Vector3(0.0, 0.475, 0.0),
		_counter_mat,
		true,
		true,
		"Counter"
	)
	for x in [-1.15, 1.15]:
		for z in [-0.55, 0.55]:
			Blockout.box(
				stall,
				Vector3(0.13, 2.45, 0.13),
				Vector3(x, 1.225, z),
				_wood_mat,
				true,
				true,
				"Post"
			)

	var awning := Node3D.new()
	awning.position = Vector3(0.0, 2.42, 0.0)
	awning.rotation.x = deg_to_rad(-8.0)
	stall.add_child(awning)
	for i in range(4):
		var strip_color: Color = AWNING_COLORS[(awning_index + i) % AWNING_COLORS.size()]
		Blockout.visual_box(
			awning,
			Vector3(0.64, 0.06, 1.75),
			Vector3(-0.96 + float(i) * 0.64, 0.0, 0.0),
			_awning_material(strip_color)
		)

	# Dressed goods on the counter, kept out of the walking lane.
	Blockout.visual_box(
		stall,
		Vector3(0.45, 0.32, 0.4),
		Vector3(-0.55, 1.11, 0.12),
		_wood_mat
	)
	Blockout.visual_box(
		stall,
		Vector3(0.38, 0.26, 0.38),
		Vector3(0.45, 1.08, -0.08),
		_leaf_mats[1]
	)
	return stall


func add_fountain(pos: Vector3) -> FountainParts:
	var fountain := Node3D.new()
	fountain.name = "Fountain"
	fountain.position = pos
	fountain.add_to_group("fountain")
	root.add_child(fountain)

	Blockout.cylinder(
		fountain,
		3.2,
		0.6,
		Vector3(0.0, 0.3, 0.0),
		_stone_mat,
		true,
		"Basin",
		18
	)
	Blockout.visual_cylinder(
		fountain,
		3.45,
		0.18,
		Vector3(0.0, 0.09, 0.0),
		_stone_dark_mat,
		18
	)
	Blockout.cylinder(
		fountain,
		0.55,
		1.7,
		Vector3(0.0, 1.45, 0.0),
		_stone_mat,
		true,
		"Pedestal",
		10
	)
	Blockout.visual_cylinder(
		fountain,
		1.15,
		0.18,
		Vector3(0.0, 2.34, 0.0),
		_stone_dark_mat,
		14
	)

	var parts := FountainParts.new()
	var water_root := Node3D.new()
	water_root.name = "Water"
	water_root.add_to_group("fountain_water")
	fountain.add_child(water_root)
	parts.water_root = water_root

	var surface := Blockout.visual_cylinder(
		water_root,
		2.95,
		0.06,
		Vector3(0.0, 0.63, 0.0),
		_water_mat,
		20
	)
	surface.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF

	for angle in [0.0, PI * 0.5, PI, PI * 1.5]:
		var jet := Blockout.visual_cylinder(
			water_root,
			0.055,
			0.95,
			Vector3(cos(angle) * 0.42, 2.78, sin(angle) * 0.42),
			_water_mat,
			6
		)
		jet.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		parts.jets.append(jet)
	parts.jets.append(Blockout.visual_cylinder(
		water_root,
		0.07,
		1.15,
		Vector3(0.0, 2.9, 0.0),
		_water_mat,
		6
	))

	for radius in [1.55, 2.25]:
		var ripple := Blockout.visual_cylinder(
			water_root,
			radius,
			0.025,
			Vector3(0.0, 0.68, 0.0),
			_water_mat,
			20
		)
		ripple.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		parts.ripples.append(ripple)
	return parts


func add_tower(pos: Vector3, yaw: float) -> Node3D:
	var tower := Node3D.new()
	tower.name = "Tower"
	tower.position = pos
	tower.rotation.y = yaw
	tower.add_to_group("towers")
	root.add_child(tower)

	var height := TOWER_HEIGHT
	Blockout.box(
		tower,
		Vector3(8.0, height, 8.0),
		Vector3(0.0, height * 0.5, 0.0),
		_stone_mat,
		true,
		true,
		"Body"
	)
	Blockout.visual_box(
		tower,
		Vector3(8.4, 0.5, 8.4),
		Vector3(0.0, 0.25, 0.0),
		_stone_dark_mat
	)

	# Parapet walls leave a gap on the west edge where the stair bridge lands.
	Blockout.box(tower, Vector3(8.0, 0.8, 0.4), Vector3(0.0, TOWER_HEIGHT + 0.4, -3.8), _stone_dark_mat, true, false, "ParapetNorth")
	Blockout.box(tower, Vector3(0.4, 0.8, 7.6), Vector3(3.8, TOWER_HEIGHT + 0.4, 0.0), _stone_dark_mat, true, false, "ParapetEast")
	Blockout.box(tower, Vector3(8.0, 0.8, 0.4), Vector3(0.0, TOWER_HEIGHT + 0.4, 3.8), _stone_dark_mat, true, false, "ParapetSouth")
	Blockout.box(tower, Vector3(0.4, 0.8, 1.4), Vector3(-3.8, TOWER_HEIGHT + 0.4, -3.3), _stone_dark_mat, true, false, "ParapetWestNorth")
	Blockout.box(tower, Vector3(0.4, 0.8, 3.1), Vector3(-3.8, TOWER_HEIGHT + 0.4, 2.45), _stone_dark_mat, true, false, "ParapetWestSouth")
	for x in [-3.8, 3.8]:
		for z in [-3.8, 3.8]:
			Blockout.box(
				tower,
				Vector3(0.75, 1.3, 0.75),
				Vector3(x, TOWER_HEIGHT + 0.65, z),
				_stone_dark_mat,
				true,
				false,
				"CornerPost"
			)

	# Exterior switchback on the west face: south along the tower wall, landing,
	# then north in the outer lane, ending at a bridge to the parapet. Both
	# flights are 7 m runs, so the navmesh can climb them.
	Blockout.ramp_between(
		tower,
		Vector3(-5.7, 0.0, -2.5),
		Vector3(-5.7, TOWER_LANDING_Y, 4.5),
		3.2,
		_wood_mat,
		"StairLower"
	)
	Blockout.box(
		tower,
		Vector3(4.2, 0.35, 3.8),
		Vector3(-7.7, TOWER_LANDING_Y - 0.175, 6.0),
		_wood_mat,
		true,
		true,
		"StairLanding"
	)
	Blockout.ramp_between(
		tower,
		Vector3(-9.1, TOWER_LANDING_Y, 6.2),
		Vector3(-9.1, TOWER_HEIGHT, -0.8),
		3.2,
		_wood_mat,
		"StairUpper"
	)
	Blockout.box(
		tower,
		Vector3(5.8, 0.35, 2.8),
		Vector3(-6.4, TOWER_HEIGHT - 0.175, -2.2),
		_wood_mat,
		true,
		true,
		"StairBridge"
	)

	# Render-only supports and banners keep the silhouette readable.
	Blockout.visual_box(tower, Vector3(0.28, 4.0, 0.28), Vector3(-6.0, 2.0, 6.2), _wood_mat)
	Blockout.visual_box(tower, Vector3(0.28, 4.0, 0.28), Vector3(-9.0, 2.0, 6.2), _wood_mat)
	Blockout.visual_box(tower, Vector3(0.28, TOWER_HEIGHT, 0.28), Vector3(-4.6, TOWER_HEIGHT * 0.5, -0.8), _wood_mat)
	Blockout.visual_box(tower, Vector3(1.6, 2.6, 0.08), Vector3(0.0, 6.0, 4.06), _awning_material(AWNING_COLORS[2]))
	return tower


func add_pier(start: Vector3, length: float, width: float) -> Node3D:
	var pier := Node3D.new()
	pier.name = "Pier"
	pier.position = start
	pier.add_to_group("docks")
	root.add_child(pier)

	Blockout.box(
		pier,
		Vector3(width, 0.5, length),
		Vector3(0.0, -0.05, length * 0.5),
		_wood_mat,
		true,
		true,
		"Deck"
	)
	for z in [2.0, 6.0, 10.0, length - 0.5]:
		for x in [-width * 0.42, width * 0.42]:
			Blockout.visual_cylinder(
				pier,
				0.18,
				2.0,
				Vector3(x, -1.0, z),
				_stone_dark_mat,
				6
			)
	for z in [1.0, 4.0, 7.0, 10.0, 13.0]:
		for x in [-width * 0.46, width * 0.46]:
			Blockout.visual_box(
				pier,
				Vector3(0.12, 0.9, 0.12),
				Vector3(x, 0.65, z),
				_wood_mat
			)
	Blockout.visual_box(
		pier,
		Vector3(0.6, 0.45, 0.6),
		Vector3(width * 0.3, 0.425, length - 1.4),
		_wood_mat
	)
	return pier


func add_tree(pos: Vector3) -> Node3D:
	var tree := Node3D.new()
	tree.name = "Tree"
	tree.position = pos + Vector3(
		rng.randf_range(-0.6, 0.6),
		0.0,
		rng.randf_range(-0.6, 0.6)
	)
	tree.rotation.y = rng.randf_range(0.0, TAU)
	tree.add_to_group("trees")
	root.add_child(tree)

	var scale := rng.randf_range(0.85, 1.25)
	Blockout.cylinder(
		tree,
		0.32 * scale,
		2.6 * scale,
		Vector3(0.0, 1.3 * scale, 0.0),
		_trunk_mat,
		true,
		"Trunk",
		6
	)
	var leaf_mat: StandardMaterial3D = _leaf_mats[rng.randi_range(0, _leaf_mats.size() - 1)]
	if rng.randf() < 0.5:
		for i in range(2):
			var cone := CylinderMesh.new()
			cone.top_radius = 0.0
			cone.bottom_radius = (1.65 - float(i) * 0.42) * scale
			cone.height = (2.5 - float(i) * 0.35) * scale
			cone.radial_segments = 6
			cone.rings = 1
			var crown := MeshInstance3D.new()
			crown.mesh = cone
			crown.material_override = leaf_mat
			crown.position = Vector3(0.0, (2.6 + float(i) * 1.35) * scale, 0.0)
			tree.add_child(crown)
	else:
		var sphere := SphereMesh.new()
		sphere.radius = 1.6 * scale
		sphere.height = 3.0 * scale
		sphere.radial_segments = 6
		sphere.rings = 4
		var crown := MeshInstance3D.new()
		crown.mesh = sphere
		crown.material_override = leaf_mat
		crown.position = Vector3(0.0, 3.4 * scale, 0.0)
		tree.add_child(crown)
	return tree


func _wall_material(color: Color) -> StandardMaterial3D:
	if not _wall_mats.has(color):
		_wall_mats[color] = Blockout.solid_material(color.lerp(Color.WHITE, 0.04))
	return _wall_mats[color]


func _roof_material(color: Color) -> StandardMaterial3D:
	if not _roof_mats.has(color):
		var mat := Blockout.solid_material(color.darkened(0.05), 0.9)
		mat.cull_mode = BaseMaterial3D.CULL_DISABLED
		_roof_mats[color] = mat
	return _roof_mats[color]


func _awning_material(color: Color) -> StandardMaterial3D:
	if not _awning_mats.has(color):
		var mat := Blockout.solid_material(color, 0.85)
		mat.cull_mode = BaseMaterial3D.CULL_DISABLED
		_awning_mats[color] = mat
	return _awning_mats[color]
