class_name HitZone
extends MeshInstance3D

## Shared cosmetic visual for an attack's damage volume. Gameplay code only
## tells it which shape to show; it owns the mesh, red material, and visibility.
## Every volume is drawn in actor-local space and follows the actor because the
## node is a direct child of the player or enemy root.

const FILL_COLOR := Color(0.95, 0.10, 0.07, 0.35)
const RIM_COLOR := Color(1.0, 0.42, 0.32, 0.85)
const RIM_POWER := 2.5
const CIRCLE_SEGMENTS := 48
const RING_SEGMENTS := 24

const SHADER_CODE := """
shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never, shadows_disabled;

uniform vec4 fill_color : source_color;
uniform vec4 rim_color : source_color;
uniform float rim_power;

void fragment() {
	float edge = 1.0 - abs(dot(normalize(NORMAL), normalize(VIEW)));
	float rim = pow(clamp(edge, 0.0, 1.0), rim_power);
	ALBEDO = mix(fill_color.rgb, rim_color.rgb, rim);
	ALPHA = mix(fill_color.a, rim_color.a, rim);
}
"""

func _ready() -> void:
	cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var material := ShaderMaterial.new()
	var shader := Shader.new()
	shader.code = SHADER_CODE
	material.shader = shader
	material.set_shader_parameter("fill_color", FILL_COLOR)
	material.set_shader_parameter("rim_color", RIM_COLOR)
	material.set_shader_parameter("rim_power", RIM_POWER)
	material_override = material
	visible = false


func hide_zone() -> void:
	visible = false


## A sphere at chest height, clipped to the vertical hit band and limited to an
## arc around the flat forward direction. Used by lights, the finisher, radial
## skills, and the dash's forward half.
func show_sphere(
	radius: float,
	center_height: float,
	arc_degrees: float,
	forward: Vector3,
	band: float
) -> void:
	_place_flat(center_height, forward)
	var half_arc := deg_to_rad(clampf(arc_degrees, 0.0, 360.0)) * 0.5
	_apply_mesh(_sphere_patch(radius, half_arc, -band - center_height, band - center_height))


## The air slash's true 3D spherical cone. Not clipped to the hit band.
func show_cone(radius: float, center_height: float, arc_degrees: float, direction: Vector3) -> void:
	_place_aimed(center_height, direction)
	var half_arc := deg_to_rad(clampf(arc_degrees, 0.0, 360.0)) * 0.5
	_apply_mesh(_cone_patch(radius, half_arc))


## The jump slam corridor, clipped to the vertical hit band.
func show_box(
	width: float,
	height: float,
	length: float,
	offset: float,
	forward: Vector3,
	band: float,
	center_height: float = 1.0
) -> void:
	_place_flat(center_height, forward)
	var bottom := maxf(-height * 0.5, -band - center_height)
	var top := minf(height * 0.5, band - center_height)
	if top <= bottom:
		return
	var center := Vector3(0.0, (top + bottom) * 0.5, -(offset + length * 0.5))
	_apply_mesh(_box_mesh(Vector3(width, top - bottom, length), center))


## The enemy swing's front half-cylinder, centred on the root and spanning the
## vertical hit band.
func show_half_cylinder(radius: float, band: float, forward: Vector3) -> void:
	_place_flat(0.0, forward)
	_apply_mesh(_half_cylinder_mesh(radius, -band, band))


func _apply_mesh(built: ArrayMesh) -> void:
	if built == null:
		hide_zone()
		return
	mesh = built
	visible = true


func _place_flat(center_height: float, forward: Vector3) -> void:
	position = Vector3(0.0, center_height, 0.0)
	var local_forward := _to_parent_basis(forward)
	local_forward.y = 0.0
	if local_forward.length_squared() < 0.0001:
		local_forward = Vector3.FORWARD
	local_forward = local_forward.normalized()
	basis = Basis(Vector3.UP, atan2(-local_forward.x, -local_forward.z))


func _place_aimed(center_height: float, direction: Vector3) -> void:
	position = Vector3(0.0, center_height, 0.0)
	var local_dir := _to_parent_basis(direction).normalized()
	if local_dir.length_squared() < 0.0001:
		local_dir = Vector3.FORWARD
	var up := Vector3.UP
	if absf(local_dir.dot(up)) > 0.99:
		up = Vector3.FORWARD
	basis = Basis.looking_at(local_dir, up)


func _to_parent_basis(direction: Vector3) -> Vector3:
	var parent := get_parent() as Node3D
	if parent == null:
		return direction
	return parent.global_transform.basis.inverse() * direction


## A sphere surface patch over an azimuth arc, clipped to a local vertical slab.
func _sphere_patch(radius: float, half_arc: float, y_min: float, y_max: float) -> ArrayMesh:
	var low := maxf(y_min, -radius)
	var high := minf(y_max, radius)
	if high <= low:
		return null
	var theta_start := acos(clampf(high / radius, -1.0, 1.0))
	var theta_end := acos(clampf(low / radius, -1.0, 1.0))
	if theta_end <= theta_start:
		return null

	var arc := half_arc * 2.0
	var segments := maxi(8, int(ceil(CIRCLE_SEGMENTS * arc / TAU)))
	var rings := maxi(4, int(ceil(RING_SEGMENTS * (theta_end - theta_start) / PI)))
	var surface := SurfaceTool.new()
	surface.begin(Mesh.PRIMITIVE_TRIANGLES)

	var rows: Array = []
	for i in range(rings + 1):
		var theta := lerpf(theta_start, theta_end, float(i) / float(rings))
		var row: Array = []
		for j in range(segments + 1):
			var phi := lerpf(-half_arc, half_arc, float(j) / float(segments))
			row.append(Vector3(
				sin(theta) * sin(phi),
				cos(theta),
				-sin(theta) * cos(phi)
			))
		rows.append(row)

	_append_grid(surface, rows, radius)
	return surface.commit()


## A spherical cap plus apex side: a true 3D spherical cone.
func _cone_patch(radius: float, half_arc: float) -> ArrayMesh:
	if half_arc <= 0.0:
		return null
	var segments := maxi(12, int(ceil(CIRCLE_SEGMENTS * half_arc / PI)))
	var rings := maxi(4, int(ceil(RING_SEGMENTS * half_arc / PI)))
	var surface := SurfaceTool.new()
	surface.begin(Mesh.PRIMITIVE_TRIANGLES)

	var rows: Array = []
	for i in range(rings + 1):
		var theta := lerpf(0.0, half_arc, float(i) / float(rings))
		var row: Array = []
		for j in range(segments + 1):
			var phi := TAU * float(j) / float(segments)
			row.append(Vector3(
				sin(theta) * cos(phi),
				sin(theta) * sin(phi),
				-cos(theta)
			))
		rows.append(row)

	_append_grid(surface, rows, radius)

	var rim: Array = rows[rings]
	for j in range(segments):
		var a: Vector3 = rim[j]
		var b: Vector3 = rim[j + 1]
		var normal := Vector3(a.x, a.y, 0.0).normalized()
		_add_triangle(
			surface,
			Vector3.ZERO, a * radius, b * radius,
			normal, normal, normal
		)

	return surface.commit()


## A closed axis-aligned box centred in local space.
func _box_mesh(size: Vector3, center: Vector3) -> ArrayMesh:
	var half := size * 0.5
	var low := center - half
	var high := center + half
	var surface := SurfaceTool.new()
	surface.begin(Mesh.PRIMITIVE_TRIANGLES)

	_add_quad(surface,
		Vector3(low.x, high.y, low.z), Vector3(high.x, high.y, low.z),
		Vector3(high.x, high.y, high.z), Vector3(low.x, high.y, high.z),
		Vector3.UP)
	_add_quad(surface,
		Vector3(low.x, low.y, high.z), Vector3(high.x, low.y, high.z),
		Vector3(high.x, low.y, low.z), Vector3(low.x, low.y, low.z),
		Vector3.DOWN)
	_add_quad(surface,
		Vector3(low.x, low.y, low.z), Vector3(high.x, low.y, low.z),
		Vector3(high.x, high.y, low.z), Vector3(low.x, high.y, low.z),
		Vector3.FORWARD)
	_add_quad(surface,
		Vector3(high.x, low.y, high.z), Vector3(low.x, low.y, high.z),
		Vector3(low.x, high.y, high.z), Vector3(high.x, high.y, high.z),
		Vector3.BACK)
	_add_quad(surface,
		Vector3(low.x, low.y, high.z), Vector3(low.x, low.y, low.z),
		Vector3(low.x, high.y, low.z), Vector3(low.x, high.y, high.z),
		Vector3.LEFT)
	_add_quad(surface,
		Vector3(high.x, low.y, low.z), Vector3(high.x, low.y, high.z),
		Vector3(high.x, high.y, high.z), Vector3(high.x, high.y, low.z),
		Vector3.RIGHT)

	return surface.commit()


## The forward half-cylinder with closed top, bottom, and back faces.
func _half_cylinder_mesh(radius: float, y_min: float, y_max: float) -> ArrayMesh:
	var segments := maxi(12, CIRCLE_SEGMENTS / 2)
	var surface := SurfaceTool.new()
	surface.begin(Mesh.PRIMITIVE_TRIANGLES)

	for j in range(segments):
		var a0 := lerpf(-PI * 0.5, PI * 0.5, float(j) / float(segments))
		var a1 := lerpf(-PI * 0.5, PI * 0.5, float(j + 1) / float(segments))
		var r0 := Vector3(sin(a0), 0.0, -cos(a0))
		var r1 := Vector3(sin(a1), 0.0, -cos(a1))
		var bottom0 := Vector3(r0.x * radius, y_min, r0.z * radius)
		var bottom1 := Vector3(r1.x * radius, y_min, r1.z * radius)
		var top0 := Vector3(r0.x * radius, y_max, r0.z * radius)
		var top1 := Vector3(r1.x * radius, y_max, r1.z * radius)
		_add_quad(surface, bottom0, bottom1, top1, top0, r0)

		var top_center := Vector3(0.0, y_max, 0.0)
		var bottom_center := Vector3(0.0, y_min, 0.0)
		_add_triangle(surface, top_center, top0, top1, Vector3.UP, Vector3.UP, Vector3.UP)
		_add_triangle(surface, bottom_center, bottom1, bottom0, Vector3.DOWN, Vector3.DOWN, Vector3.DOWN)

	_add_quad(surface,
		Vector3(-radius, y_min, 0.0), Vector3(radius, y_min, 0.0),
		Vector3(radius, y_max, 0.0), Vector3(-radius, y_max, 0.0),
		Vector3.BACK)

	return surface.commit()


func _append_grid(surface: SurfaceTool, rows: Array, radius: float) -> void:
	for i in range(rows.size() - 1):
		var row: Array = rows[i]
		var next_row: Array = rows[i + 1]
		for j in range(row.size() - 1):
			var a: Vector3 = row[j]
			var b: Vector3 = row[j + 1]
			var c: Vector3 = next_row[j + 1]
			var d: Vector3 = next_row[j]
			_add_triangle(surface, a * radius, b * radius, c * radius, a, b, c)
			_add_triangle(surface, a * radius, c * radius, d * radius, a, c, d)


func _add_quad(
	surface: SurfaceTool,
	a: Vector3, b: Vector3, c: Vector3, d: Vector3,
	normal: Vector3
) -> void:
	_add_triangle(surface, a, b, c, normal, normal, normal)
	_add_triangle(surface, a, c, d, normal, normal, normal)


func _add_triangle(
	surface: SurfaceTool,
	a: Vector3, b: Vector3, c: Vector3,
	na: Vector3, nb: Vector3, nc: Vector3
) -> void:
	surface.set_normal(na)
	surface.add_vertex(a)
	surface.set_normal(nb)
	surface.add_vertex(b)
	surface.set_normal(nc)
	surface.add_vertex(c)
