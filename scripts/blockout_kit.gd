extends RefCounted

## Low-level helpers for the code-built blockout levels. Every helper here
## produces either a collision body that can join the runtime navmesh or a
## render-only mesh. The building kit composes these into landmarks.

const NAV_GROUP := "nav_geometry"


static func solid_material(color: Color, roughness: float = 0.95) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.roughness = roughness
	return mat


static func checker_material(dark: Color, light: Color, repeat: float) -> StandardMaterial3D:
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


static func box(
	parent: Node,
	size: Vector3,
	pos: Vector3,
	material: Material,
	with_mesh: bool = true,
	nav: bool = true,
	node_name: String = "",
	yaw: float = 0.0
) -> StaticBody3D:
	var body := StaticBody3D.new()
	if not node_name.is_empty():
		body.name = node_name
	body.collision_layer = 1
	body.collision_mask = 0
	body.position = pos
	body.rotation.y = yaw

	var collision := CollisionShape3D.new()
	var shape := BoxShape3D.new()
	shape.size = size
	collision.shape = shape
	body.add_child(collision)

	if with_mesh and material != null:
		var mesh := BoxMesh.new()
		mesh.size = size
		var instance := MeshInstance3D.new()
		instance.mesh = mesh
		instance.material_override = material
		body.add_child(instance)

	parent.add_child(body)
	if nav:
		body.add_to_group(NAV_GROUP)
	return body


static func visual_box(
	parent: Node,
	size: Vector3,
	pos: Vector3,
	material: Material,
	yaw: float = 0.0,
	pitch: float = 0.0
) -> MeshInstance3D:
	var mesh := BoxMesh.new()
	mesh.size = size
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	instance.position = pos
	instance.rotation = Vector3(pitch, yaw, 0.0)
	parent.add_child(instance)
	return instance


static func cylinder(
	parent: Node,
	radius: float,
	height: float,
	pos: Vector3,
	material: Material,
	nav: bool = true,
	node_name: String = "",
	sides: int = 10
) -> StaticBody3D:
	var body := StaticBody3D.new()
	if not node_name.is_empty():
		body.name = node_name
	body.collision_layer = 1
	body.collision_mask = 0
	body.position = pos

	var collision := CollisionShape3D.new()
	var shape := CylinderShape3D.new()
	shape.radius = radius
	shape.height = height
	collision.shape = shape
	body.add_child(collision)

	var mesh := CylinderMesh.new()
	mesh.top_radius = radius
	mesh.bottom_radius = radius
	mesh.height = height
	mesh.radial_segments = sides
	mesh.rings = 1
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	body.add_child(instance)

	parent.add_child(body)
	if nav:
		body.add_to_group(NAV_GROUP)
	return body


static func visual_cylinder(
	parent: Node,
	radius: float,
	height: float,
	pos: Vector3,
	material: Material,
	sides: int = 10
) -> MeshInstance3D:
	var mesh := CylinderMesh.new()
	mesh.top_radius = radius
	mesh.bottom_radius = radius
	mesh.height = height
	mesh.radial_segments = sides
	mesh.rings = 1
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	instance.position = pos
	parent.add_child(instance)
	return instance


## Triangular roof prism with the ridge running along local Z. The base sits at
## local y=0. Roofs are solid so the camera spring arm stops at them.
static func prism(
	parent: Node,
	size: Vector3,
	pos: Vector3,
	material: Material,
	node_name: String = ""
) -> StaticBody3D:
	var width := size.x
	var height := size.y
	var depth := size.z
	var half_w := width * 0.5
	var half_d := depth * 0.5

	var body := StaticBody3D.new()
	if not node_name.is_empty():
		body.name = node_name
	body.collision_layer = 1
	body.collision_mask = 0
	body.position = pos

	var shape := ConvexPolygonShape3D.new()
	shape.points = PackedVector3Array([
		Vector3(-half_w, 0.0, -half_d), Vector3(half_w, 0.0, -half_d),
		Vector3(half_w, 0.0, half_d), Vector3(-half_w, 0.0, half_d),
		Vector3(0.0, height, -half_d), Vector3(0.0, height, half_d),
	])
	var collision := CollisionShape3D.new()
	collision.shape = shape
	body.add_child(collision)

	var a := Vector3(-half_w, 0.0, -half_d)
	var b := Vector3(half_w, 0.0, -half_d)
	var c := Vector3(half_w, 0.0, half_d)
	var d := Vector3(-half_w, 0.0, half_d)
	var e := Vector3(0.0, height, -half_d)
	var f := Vector3(0.0, height, half_d)
	var left_normal := Vector3(-height, half_w, 0.0).normalized()
	var right_normal := Vector3(height, half_w, 0.0).normalized()

	var surface := SurfaceTool.new()
	surface.begin(Mesh.PRIMITIVE_TRIANGLES)
	_face(surface, a, b, e, Vector3.FORWARD)
	_face(surface, c, d, f, Vector3.BACK)
	_face(surface, a, e, f, left_normal)
	_face(surface, a, f, d, left_normal)
	_face(surface, b, c, f, right_normal)
	_face(surface, b, f, e, right_normal)
	_face(surface, a, d, c, Vector3.DOWN)
	_face(surface, a, c, b, Vector3.DOWN)

	var instance := MeshInstance3D.new()
	instance.mesh = surface.commit()
	instance.material_override = material
	body.add_child(instance)

	parent.add_child(body)
	return body


static func _face(
	surface: SurfaceTool,
	a: Vector3,
	b: Vector3,
	c: Vector3,
	normal: Vector3
) -> void:
	surface.set_normal(normal)
	surface.add_vertex(a)
	surface.set_normal(normal)
	surface.add_vertex(b)
	surface.set_normal(normal)
	surface.add_vertex(c)


## Solid ramp from a low point to a high point. The walkable top is one smooth
## collision wedge, with render-only steps on top so it reads as a staircase.
static func ramp_between(
	parent: Node,
	from: Vector3,
	to: Vector3,
	width: float,
	material: Material,
	node_name: String = ""
) -> StaticBody3D:
	var offset := to - from
	var run := Vector2(offset.x, offset.z).length()
	var rise := offset.y
	if run < 0.01:
		return null
	var yaw := atan2(-offset.x, -offset.z)

	var body := StaticBody3D.new()
	if not node_name.is_empty():
		body.name = node_name
	body.collision_layer = 1
	body.collision_mask = 0
	body.position = from
	body.rotation.y = yaw

	var half_width := width * 0.5
	var base := -0.6
	var wedge := ConvexPolygonShape3D.new()
	wedge.points = PackedVector3Array([
		Vector3(-half_width, 0.0, 0.0), Vector3(half_width, 0.0, 0.0),
		Vector3(-half_width, rise, -run), Vector3(half_width, rise, -run),
		Vector3(-half_width, base, 0.0), Vector3(half_width, base, 0.0),
		Vector3(-half_width, base, -run), Vector3(half_width, base, -run),
	])
	var collision := CollisionShape3D.new()
	collision.shape = wedge
	body.add_child(collision)

	var steps := maxi(int(ceil(rise / 0.18)), 2)
	var depth := run / float(steps)
	for i in range(steps):
		var top := rise * (float(i) + 0.5) / float(steps) - 0.03
		var step_mesh := BoxMesh.new()
		step_mesh.size = Vector3(width, top - base, depth + 0.01)
		var step := MeshInstance3D.new()
		step.mesh = step_mesh
		step.material_override = material
		step.position = Vector3(
			0.0,
			base + float(step_mesh.size.y) * 0.5,
			-depth * (float(i) + 0.5)
		)
		body.add_child(step)

	parent.add_child(body)
	body.add_to_group(NAV_GROUP)
	return body
