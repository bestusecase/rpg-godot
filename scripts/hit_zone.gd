class_name HitZone
extends MeshInstance3D

## The single owner of attack shapes. It derives the volume from the existing
## weapon, skill, enemy, or storm data, draws that volume, and answers what the
## same volume hits. Callers pass the attack definition and direction, never
## radii, arcs, bands, or offsets, so the telegraph and the damage query cannot
## disagree.
##
## Every shape host owns its own zone: the player, each enemy, the storm, and an
## arrow's query-only instance. The zone draws in its parent's local space; the
## parent drives show/hide every tick, and a full-shape cache skips redundant
## mesh rebuilds.

enum ShapeKind {
	NONE,
	SPHERE_SECTOR,
	CONE,
	BOX,
	HALF_CYLINDER,
	CYLINDER,
	PATH,
}

## Which melee attack a weapon is performing. The bow never draws a melee
## volume; its arrows carry the swept-path query instead.
enum WeaponAttack {
	LIGHT,
	FINISHER,
	AIR_SLASH,
}

const FILL_COLOR := Color(0.95, 0.10, 0.07, 0.35)
const RIM_COLOR := Color(1.0, 0.42, 0.32, 0.85)
const RIM_POWER := 2.5
const CIRCLE_SEGMENTS := 48
const RING_SEGMENTS := 24
const RING_WIDTH := 0.12

## Shape parameters that are not weapon, skill, enemy, or storm data. Keeping
## them here makes the written combat table the single source of truth.
const CHEST_HEIGHT := 1.0
const AIR_SLASH_HEIGHT := 1.1
const SLAM_HEIGHT := 3.0
const ENEMY_REACH_PADDING := 0.45
## The light and finisher sectors come from the same dot thresholds as the
## written table.
const LIGHT_MIN_DOT := 0.1
const FINISHER_MIN_DOT := -0.1
const FULL_ARC_DEGREES := 360.0
const HALF_ARC_DEGREES := 180.0

const PLAYER_LAYER := 2
const WORLD_LAYER := 1
const ENEMY_LAYER := 4
const TARGET_MASK := PLAYER_LAYER | ENEMY_LAYER
const PATH_HIT_MARGIN := 0.05
const MAX_PATH_STEPS := 12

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

## True for the arrow's query-only instance: it records the swept path in the
## shape description because the arrow mesh is its visual. Set before add_child
## to skip the unused red material.
var query_only := false

## The current shape description, or {"kind": ShapeKind.NONE} while hidden.
## Callers can inspect this without a display; it is the seam for tests and a
## later debug overlay.
var _shape: Dictionary = {"kind": ShapeKind.NONE}
var _mesh_key := ""


func _ready() -> void:
	cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	if query_only:
		visible = false
		return
	var material := ShaderMaterial.new()
	var shader := Shader.new()
	shader.code = SHADER_CODE
	material.shader = shader
	material.set_shader_parameter("fill_color", FILL_COLOR)
	material.set_shader_parameter("rim_color", RIM_COLOR)
	material.set_shader_parameter("rim_power", RIM_POWER)
	material_override = material
	visible = false


## Hides the volume and clears the current shape description.
func hide_zone() -> void:
	_shape = {"kind": ShapeKind.NONE}
	visible = false


## Read-only snapshot of the current shape. The returned dictionary is a copy,
## so callers cannot mutate the cached shape.
func get_shape_description() -> Dictionary:
	return _shape.duplicate(true)


# ---------------------------------------------------------------------------
# Draw verbs
# ---------------------------------------------------------------------------


## Draws a weapon's melee volume. The bow never draws one here; its arrows carry
## the swept-path query instead.
func show_weapon_attack(
	weapon: WeaponDef, attack: WeaponAttack, direction: Vector3
) -> void:
	_draw(_weapon_attack_shape(weapon, attack, direction))


## Draws the skill's melee volume. Projectile and storm skills hide the zone and
## leave their damage path to the arrow or storm.
func show_skill(skill: SkillDef, direction: Vector3) -> void:
	var shape := _skill_shape(skill, direction)
	if int(shape.get("kind", ShapeKind.NONE)) == ShapeKind.NONE:
		hide_zone()
		return
	_draw(shape)


## Draws the enemy's swing volume, reading vertical_hit_band from the enemy that
## owns this zone. `range_override` lets an archetype draw a shorter strike than
## its normal attack range; negative keeps the host's attack range.
func show_enemy_swing(direction: Vector3, range_override: float = -1.0) -> void:
	_draw(_enemy_swing_shape(direction, range_override))


## Draws the storm's ring and height-band cylinder from its SkillDef.
func show_storm(skill: SkillDef) -> void:
	var shape := _storm_shape(skill)
	if int(shape.get("kind", ShapeKind.NONE)) == ShapeKind.NONE:
		hide_zone()
		return
	_draw(shape)


# ---------------------------------------------------------------------------
# Query verbs
# ---------------------------------------------------------------------------


## Ordered report for a melee weapon attack. Each entry is a dictionary with
## "collider", "position", and "is_world_stop". The caller still applies line of
## sight and damage.
func query_weapon_attack(
	weapon: WeaponDef,
	attack: WeaponAttack,
	direction: Vector3,
	targets: Array
) -> Array[Dictionary]:
	return _query_shape(_weapon_attack_shape(weapon, attack, direction), targets)


## Ordered report for a skill shape. Projectile and storm skills return an empty
## report because their damage path lives on the arrow or storm.
func query_skill(
	skill: SkillDef, direction: Vector3, targets: Array
) -> Array[Dictionary]:
	var shape := _skill_shape(skill, direction)
	if int(shape.get("kind", ShapeKind.NONE)) == ShapeKind.NONE:
		return []
	return _query_shape(shape, targets, _skill_uses_root_reach(skill))


## Ordered report for the enemy swing, reading vertical_hit_band from the enemy
## that owns this zone. `range_override` must match the drawn shape; negative
## keeps the host's attack range.
func query_enemy_swing(
	direction: Vector3, targets: Array, range_override: float = -1.0
) -> Array[Dictionary]:
	return _query_shape(_enemy_swing_shape(direction, range_override), targets)


## Ordered report for the storm cylinder.
func query_storm(skill: SkillDef, targets: Array) -> Array[Dictionary]:
	return _query_shape(_storm_shape(skill), targets)


## Zero-width swept path for a projectile, in travel order. Target hits appear
## first and the first world stop ends the report. A query-only instance records
## the path in its shape description; a drawing host keeps its drawn shape.
## The arrow keeps its lifetime, pierce decision, and damage application; this
## query walks the full movement step so the arrow cannot tunnel.
func query_path(
	from: Vector3, to: Vector3, targets: Array, attacker: Node = null
) -> Array[Dictionary]:
	var shape := _path_shape(from, to)
	if query_only:
		_shape = shape.duplicate(true)
	return _query_path(shape, targets, attacker)


# ---------------------------------------------------------------------------
# Shape derivation
# ---------------------------------------------------------------------------


func _weapon_attack_shape(
	weapon: WeaponDef, attack: WeaponAttack, direction: Vector3
) -> Dictionary:
	if weapon == null:
		return {"kind": ShapeKind.NONE}
	var forward := _flat_direction(direction)
	var pitched := _is_pitched(direction)
	match attack:
		WeaponAttack.LIGHT:
			if pitched:
				return _aimed_sector_shape(
					weapon.light_range,
					rad_to_deg(acos(LIGHT_MIN_DOT)) * 2.0,
					direction
				)
			return {
				"kind": ShapeKind.SPHERE_SECTOR,
				"radius": weapon.light_range,
				"center_height": CHEST_HEIGHT,
				"arc_degrees": rad_to_deg(acos(LIGHT_MIN_DOT)) * 2.0,
				"band": _host_vertical_band(),
				"direction": forward,
			}
		WeaponAttack.FINISHER:
			if pitched:
				return _aimed_sector_shape(
					weapon.finisher_range,
					rad_to_deg(acos(FINISHER_MIN_DOT)) * 2.0,
					direction
				)
			return {
				"kind": ShapeKind.SPHERE_SECTOR,
				"radius": weapon.finisher_range,
				"center_height": CHEST_HEIGHT,
				"arc_degrees": rad_to_deg(acos(FINISHER_MIN_DOT)) * 2.0,
				"band": _host_vertical_band(),
				"direction": forward,
			}
		WeaponAttack.AIR_SLASH:
			return {
				"kind": ShapeKind.CONE,
				"radius": weapon.air_slash_range,
				"center_height": AIR_SLASH_HEIGHT,
				"arc_degrees": weapon.air_slash_arc_degrees,
				"direction": _normalized(direction),
			}
	return {"kind": ShapeKind.NONE}


func _skill_shape(skill: SkillDef, direction: Vector3) -> Dictionary:
	if skill == null:
		return {"kind": ShapeKind.NONE}
	var forward := _flat_direction(direction)
	var band := _host_vertical_band()
	var pitched := _is_pitched(direction)
	match skill.behavior:
		SkillDef.Behavior.DASH:
			if pitched:
				return _aimed_sector_shape(
					skill.dash_hit_radius, FULL_ARC_DEGREES, direction
				)
			return {
				"kind": ShapeKind.SPHERE_SECTOR,
				"radius": skill.dash_hit_radius,
				"center_height": CHEST_HEIGHT,
				"arc_degrees": HALF_ARC_DEGREES,
				"band": band,
				"direction": forward,
			}
		SkillDef.Behavior.RADIAL:
			if pitched:
				return _aimed_sector_shape(
					skill.radius, FULL_ARC_DEGREES, direction
				)
			return _sphere_skill_shape(
				skill.radius, FULL_ARC_DEGREES, forward, band
			)
		SkillDef.Behavior.OVERHEAD:
			if pitched:
				return _aimed_sector_shape(
					skill.range, FULL_ARC_DEGREES, direction
				)
			return _sphere_skill_shape(
				skill.range, FULL_ARC_DEGREES, forward, band
			)
		SkillDef.Behavior.CHARGED_ARC:
			if pitched:
				return _aimed_sector_shape(
					skill.range, skill.arc_degrees, direction
				)
			return _sphere_skill_shape(
				skill.range, skill.arc_degrees, forward, band
			)
		SkillDef.Behavior.JUMP_SLAM:
			return {
				"kind": ShapeKind.BOX,
				"width": skill.line_width,
				"height": SLAM_HEIGHT,
				"length": skill.line_length,
				"offset": skill.line_offset,
				"center_height": CHEST_HEIGHT,
				"band": band,
				"direction": forward,
			}
	return {"kind": ShapeKind.NONE}


func _sphere_skill_shape(
	radius: float, arc_degrees: float, direction: Vector3, vertical_band: float
) -> Dictionary:
	return {
		"kind": ShapeKind.SPHERE_SECTOR,
		"radius": radius,
		"center_height": CHEST_HEIGHT,
		"arc_degrees": arc_degrees,
		"band": vertical_band,
		"direction": direction,
	}


## True 3D sector used when the player aims above or below the horizon. The
## cone shares the horizontal arc/range but rotates with camera pitch, so a
## rooftop player can strike an enemy below without turning every attack into a
## free radial sweep.
func _aimed_sector_shape(
	radius: float, arc_degrees: float, direction: Vector3,
	center_height: float = CHEST_HEIGHT
) -> Dictionary:
	return {
		"kind": ShapeKind.CONE,
		"radius": radius,
		"center_height": center_height,
		"arc_degrees": arc_degrees,
		"direction": _normalized(direction),
	}


## Level aim keeps the original band-clipped sphere sector; only an actually
## pitched camera swaps to the true 3D sector.
func _is_pitched(direction: Vector3) -> bool:
	return absf(_normalized(direction).y) > 0.001


## The old radial, overhead, and charged-arc hit tests required the target root
## to be inside the listed radius, not merely touching the query sphere. The
## dash and basic lights keep their original body-touch reach.
func _skill_uses_root_reach(skill: SkillDef) -> bool:
	if skill == null:
		return false
	match skill.behavior:
		SkillDef.Behavior.RADIAL, SkillDef.Behavior.OVERHEAD, \
		SkillDef.Behavior.CHARGED_ARC:
			return true
	return false


func _enemy_swing_shape(
	direction: Vector3, range_override: float = -1.0
) -> Dictionary:
	var reach := _host_attack_range() if range_override < 0.0 else range_override
	return {
		"kind": ShapeKind.HALF_CYLINDER,
		"radius": maxf(reach, 0.0) + ENEMY_REACH_PADDING,
		"band": _host_vertical_band(),
		"arc_degrees": HALF_ARC_DEGREES,
		"direction": _flat_direction(direction),
	}


func _storm_shape(skill: SkillDef) -> Dictionary:
	if skill == null:
		return {"kind": ShapeKind.NONE}
	return {
		"kind": ShapeKind.CYLINDER,
		"radius": skill.storm_radius,
		"height_band": skill.storm_height_band,
	}


func _path_shape(from: Vector3, to: Vector3) -> Dictionary:
	var delta := to - from
	return {
		"kind": ShapeKind.PATH,
		"from": from,
		"to": to,
		"direction": _normalized(delta),
		"length": delta.length(),
	}


# ---------------------------------------------------------------------------
# Drawing and the full-shape cache
# ---------------------------------------------------------------------------


func _draw(shape: Dictionary) -> void:
	if int(shape.get("kind", ShapeKind.NONE)) == ShapeKind.NONE:
		hide_zone()
		return
	_shape = shape.duplicate(true)
	var key := _shape_key(shape)
	if key == _mesh_key:
		visible = mesh != null
		return
	_mesh_key = key
	var built := _build_mesh(shape)
	mesh = built
	visible = built != null


func _shape_key(shape: Dictionary) -> String:
	return var_to_str(shape)


func _build_mesh(shape: Dictionary) -> ArrayMesh:
	match int(shape.get("kind", ShapeKind.NONE)):
		ShapeKind.SPHERE_SECTOR:
			var center_height: float = shape.get("center_height", CHEST_HEIGHT)
			var band: float = shape.get("band", 0.0)
			var radius: float = shape.get("radius", 0.0)
			_place_flat(center_height, shape.get("direction", Vector3.FORWARD))
			return _sphere_patch(
				radius,
				_half_arc(shape),
				-band - center_height,
				band - center_height
			)
		ShapeKind.CONE:
			var center_height: float = shape.get("center_height", AIR_SLASH_HEIGHT)
			_place_aimed(center_height, shape.get("direction", Vector3.FORWARD))
			return _cone_patch(float(shape.get("radius", 0.0)), _half_arc(shape))
		ShapeKind.BOX:
			return _box_shape_mesh(shape)
		ShapeKind.HALF_CYLINDER:
			_place_flat(0.0, shape.get("direction", Vector3.FORWARD))
			return _half_cylinder_mesh(
				float(shape.get("radius", 0.0)),
				-float(shape.get("band", 0.0)),
				float(shape.get("band", 0.0))
			)
		ShapeKind.CYLINDER:
			position = Vector3.ZERO
			basis = Basis()
			return _cylinder_volume_mesh(
				float(shape.get("radius", 0.0)),
				float(shape.get("height_band", 0.0))
			)
	return null


func _half_arc(shape: Dictionary) -> float:
	return deg_to_rad(
		clampf(float(shape.get("arc_degrees", 0.0)), 0.0, 360.0)
	) * 0.5


func _box_shape_mesh(shape: Dictionary) -> ArrayMesh:
	var direction: Vector3 = shape.get("direction", Vector3.FORWARD)
	var geometry := _clipped_box(
		shape, _owner_position(), _flat_direction(direction)
	)
	if geometry.is_empty():
		return null
	_place_flat(float(shape.get("center_height", CHEST_HEIGHT)), direction)
	return _box_mesh(geometry.size, geometry.local_center)


## The single clipping rule for the slam's drawing and query. The box height is
## clipped to the host's vertical band, and both uses take the same size and
## centers from this result.
func _clipped_box(
	shape: Dictionary, owner_position: Vector3, forward: Vector3
) -> Dictionary:
	var center_height: float = shape.get("center_height", CHEST_HEIGHT)
	var band: float = shape.get("band", 0.0)
	var height: float = shape.get("height", SLAM_HEIGHT)
	var bottom := maxf(-height * 0.5, -band - center_height)
	var top := minf(height * 0.5, band - center_height)
	if top <= bottom:
		return {}
	var length: float = shape.get("length", 0.0)
	var offset: float = shape.get("offset", 0.0)
	var center_y := (top + bottom) * 0.5
	return {
		"size": Vector3(
			float(shape.get("width", 0.0)), top - bottom, length
		),
		"local_center": Vector3(0.0, center_y, -(offset + length * 0.5)),
		"world_center": (
			owner_position
			+ forward * (offset + length * 0.5)
			+ Vector3.UP * (center_height + center_y)
		),
		"yaw": atan2(-forward.x, -forward.z),
	}


# ---------------------------------------------------------------------------
# Shape queries
# ---------------------------------------------------------------------------


func _query_shape(
	shape: Dictionary, targets: Array, root_reach: bool = false
) -> Array[Dictionary]:
	if int(shape.get("kind", ShapeKind.NONE)) == ShapeKind.NONE:
		return []
	var target_ids := _target_ids(targets)
	match int(shape.kind):
		ShapeKind.SPHERE_SECTOR:
			return _query_sphere_sector(shape, target_ids, root_reach)
		ShapeKind.CONE:
			return _query_cone(shape, target_ids, root_reach)
		ShapeKind.BOX:
			return _query_box(shape, target_ids)
		ShapeKind.HALF_CYLINDER:
			return _query_half_cylinder(shape, target_ids)
		ShapeKind.CYLINDER:
			return _query_cylinder(shape, target_ids)
	return []


func _query_sphere_sector(
	shape: Dictionary, target_ids: Dictionary, root_reach: bool
) -> Array[Dictionary]:
	var owner_position := _owner_position()
	var center := owner_position + Vector3.UP * float(shape.get("center_height", CHEST_HEIGHT))
	var radius: float = shape.get("radius", 0.0)
	var band: float = shape.get("band", 0.0)
	var sphere := SphereShape3D.new()
	sphere.radius = radius
	var intersections := _intersect_shape(sphere, Transform3D(Basis(), center))
	var min_dot := cos(_half_arc(shape))
	var forward := _flat_direction(shape.get("direction", Vector3.FORWARD))
	var report: Array[Dictionary] = []
	for intersection in intersections:
		var collider = intersection.get("collider")
		if not _is_valid_target(collider, target_ids):
			continue
		var offset: Vector3 = (collider as Node3D).global_position - owner_position
		if absf(offset.y) > band:
			continue
		var flat := Vector3(offset.x, 0.0, offset.z)
		if root_reach and offset.length() > radius + 0.0001:
			continue
		if flat.length_squared() > 0.0001 and forward.dot(flat.normalized()) < min_dot:
			continue
		report.append(_target_entry(collider))
	report.sort_custom(_sort_hits.bind(owner_position))
	return report


func _query_cone(
	shape: Dictionary, target_ids: Dictionary, root_reach: bool = false
) -> Array[Dictionary]:
	var owner_position := _owner_position()
	var center := owner_position + Vector3.UP * float(shape.get("center_height", AIR_SLASH_HEIGHT))
	var radius: float = shape.get("radius", 0.0)
	var sphere := SphereShape3D.new()
	sphere.radius = radius
	var intersections := _intersect_shape(sphere, Transform3D(Basis(), center))
	var min_dot := cos(_half_arc(shape))
	var aim := _normalized(shape.get("direction", Vector3.FORWARD))
	var report: Array[Dictionary] = []
	for intersection in intersections:
		var collider = intersection.get("collider")
		if not _is_valid_target(collider, target_ids):
			continue
		if root_reach and (collider as Node3D).global_position.distance_to(owner_position) > radius + 0.0001:
			continue
		var point := _hit_point(collider)
		var to_target := point - center
		var distance := to_target.length()
		if distance > radius + 0.0001 or distance < 0.001:
			continue
		if aim.dot(to_target / distance) < min_dot:
			continue
		report.append(_target_entry(collider))
	report.sort_custom(_sort_hits.bind(center))
	return report


func _query_box(shape: Dictionary, target_ids: Dictionary) -> Array[Dictionary]:
	var forward := _flat_direction(shape.get("direction", Vector3.FORWARD))
	var geometry := _clipped_box(shape, _owner_position(), forward)
	if geometry.is_empty():
		return []
	var box := BoxShape3D.new()
	box.size = geometry.size
	var center: Vector3 = geometry.world_center
	var intersections := _intersect_shape(
		box,
		Transform3D(Basis(Vector3.UP, float(geometry.yaw)), center)
	)
	var report: Array[Dictionary] = []
	for intersection in intersections:
		var collider = intersection.get("collider")
		if not _is_valid_target(collider, target_ids):
			continue
		report.append(_target_entry(collider))
	report.sort_custom(_sort_hits.bind(center))
	return report


func _query_half_cylinder(
	shape: Dictionary, target_ids: Dictionary
) -> Array[Dictionary]:
	var owner_position := _owner_position()
	var radius: float = shape.get("radius", 0.0)
	var band: float = shape.get("band", 0.0)
	var cylinder := CylinderShape3D.new()
	cylinder.radius = radius
	cylinder.height = maxf(band * 2.0, 0.01)
	var intersections := _intersect_shape(
		cylinder, Transform3D(Basis(), owner_position)
	)
	var forward := _flat_direction(shape.get("direction", Vector3.FORWARD))
	var report: Array[Dictionary] = []
	for intersection in intersections:
		var collider = intersection.get("collider")
		if not _is_valid_target(collider, target_ids):
			continue
		var offset: Vector3 = (collider as Node3D).global_position - owner_position
		if absf(offset.y) > band:
			continue
		var flat := Vector3(offset.x, 0.0, offset.z)
		if flat.length() > radius + 0.0001:
			continue
		if flat.length_squared() > 0.0001 and forward.dot(flat.normalized()) < 0.0:
			continue
		report.append(_target_entry(collider))
	report.sort_custom(_sort_hits.bind(owner_position))
	return report


func _query_cylinder(
	shape: Dictionary, target_ids: Dictionary
) -> Array[Dictionary]:
	var owner_position := _owner_position()
	var radius: float = shape.get("radius", 0.0)
	var height_band: float = shape.get("height_band", 0.0)
	var cylinder := CylinderShape3D.new()
	cylinder.radius = radius
	cylinder.height = maxf(height_band * 2.0, 0.01)
	var intersections := _intersect_shape(
		cylinder, Transform3D(Basis(), owner_position)
	)
	var report: Array[Dictionary] = []
	for intersection in intersections:
		var collider = intersection.get("collider")
		if not _is_valid_target(collider, target_ids):
			continue
		var offset: Vector3 = (collider as Node3D).global_position - owner_position
		if Vector2(offset.x, offset.z).length() > radius + 0.0001:
			continue
		if absf(offset.y) > height_band:
			continue
		report.append(_target_entry(collider))
	report.sort_custom(_sort_hits.bind(owner_position))
	return report


func _query_path(
	shape: Dictionary, targets: Array, attacker: Node
) -> Array[Dictionary]:
	var report: Array[Dictionary] = []
	var from: Vector3 = shape.get("from", Vector3.ZERO)
	var to: Vector3 = shape.get("to", Vector3.ZERO)
	var delta := to - from
	if delta.length_squared() < 0.000001:
		return report
	var direction := delta.normalized()
	var target_ids := _target_ids(targets)
	var seen_targets := {}
	var cursor := from
	var space := get_world_3d().direct_space_state

	for _i in range(MAX_PATH_STEPS):
		var query := PhysicsRayQueryParameters3D.create(
			cursor, to, WORLD_LAYER | TARGET_MASK
		)
		query.collide_with_bodies = true
		query.collide_with_areas = false
		var excludes := _excluded_rids(attacker)
		if not excludes.is_empty():
			query.exclude = excludes
		var hit := space.intersect_ray(query)
		if hit.is_empty():
			break

		var collider = hit.get("collider")
		var point: Vector3 = hit.get("position", to)
		if _is_valid_target(collider, target_ids):
			var id: int = collider.get_instance_id()
			if not seen_targets.has(id):
				seen_targets[id] = true
				report.append(_target_entry_at(collider, point))
			cursor = point + direction * PATH_HIT_MARGIN
			continue

		if _is_world(collider):
			report.append(_world_entry(collider, point))
			break
		cursor = point + direction * PATH_HIT_MARGIN

	return report


# ---------------------------------------------------------------------------
# Query helpers
# ---------------------------------------------------------------------------


func _target_ids(targets: Array) -> Dictionary:
	var ids := {}
	for target in targets:
		if target is Node and is_instance_valid(target):
			ids[target.get_instance_id()] = true
	return ids


func _is_valid_target(collider: Variant, target_ids: Dictionary) -> bool:
	if collider == null or not (collider is Node):
		return false
	if not target_ids.has(collider.get_instance_id()):
		return false
	if collider == get_parent():
		return false
	if collider.has_method("is_alive") and not collider.is_alive():
		return false
	return true


func _is_world(collider: Variant) -> bool:
	if collider == null or not (collider is CollisionObject3D):
		return false
	return (collider.collision_layer & WORLD_LAYER) != 0


func _intersect_shape(shape: Shape3D, transform: Transform3D) -> Array:
	var params := PhysicsShapeQueryParameters3D.new()
	params.shape = shape
	params.transform = transform
	params.collision_mask = TARGET_MASK
	params.collide_with_bodies = true
	params.collide_with_areas = false
	var excludes := _excluded_rids()
	if not excludes.is_empty():
		params.exclude = excludes
	return get_world_3d().direct_space_state.intersect_shape(params, 64)


func _target_entry(collider: Node) -> Dictionary:
	return {
		"collider": collider,
		"position": _hit_point(collider),
		"is_world_stop": false,
	}


func _target_entry_at(collider: Node, position: Vector3) -> Dictionary:
	return {
		"collider": collider,
		"position": position,
		"is_world_stop": false,
	}


func _world_entry(collider: Node, position: Vector3) -> Dictionary:
	return {
		"collider": collider,
		"position": position,
		"is_world_stop": true,
	}


func _hit_point(collider: Node) -> Vector3:
	if collider.has_method("get_aim_point"):
		return collider.get_aim_point()
	if collider is Node3D:
		return (collider as Node3D).global_position
	return Vector3.ZERO


func _sort_hits(a: Dictionary, b: Dictionary, origin: Vector3) -> bool:
	var a_position: Vector3 = a.get("position", origin)
	var b_position: Vector3 = b.get("position", origin)
	var a_distance := a_position.distance_squared_to(origin)
	var b_distance := b_position.distance_squared_to(origin)
	if is_equal_approx(a_distance, b_distance):
		var a_collider = a.get("collider")
		var b_collider = b.get("collider")
		var a_id: int = a_collider.get_instance_id() if a_collider is Node else 0
		var b_id: int = b_collider.get_instance_id() if b_collider is Node else 0
		return a_id < b_id
	return a_distance < b_distance


func _excluded_rids(extra: Node = null) -> Array[RID]:
	var rids: Array[RID] = []
	var parent := get_parent()
	if parent is CollisionObject3D:
		rids.append((parent as CollisionObject3D).get_rid())
	if extra != null and is_instance_valid(extra) and extra is CollisionObject3D:
		var rid := (extra as CollisionObject3D).get_rid()
		if not rids.has(rid):
			rids.append(rid)
	return rids


func _owner_position() -> Vector3:
	var parent := get_parent()
	if parent is Node3D:
		return (parent as Node3D).global_position
	return global_position


## Reads the host's hit band through its actor interface. Player and enemy hosts
## expose get_vertical_hit_band; enemies also expose get_attack_range. Keeping
## the read behind methods makes a missing host property fail loudly in tests
## instead of silently shrinking every attack.
func _host_vertical_band() -> float:
	var parent := get_parent()
	if parent != null and parent.has_method("get_vertical_hit_band"):
		return parent.get_vertical_hit_band()
	return 0.0


func _host_attack_range() -> float:
	var parent := get_parent()
	if parent != null and parent.has_method("get_attack_range"):
		return parent.get_attack_range()
	return 0.0


func _normalized(direction: Vector3) -> Vector3:
	if direction.length_squared() < 0.000001:
		return Vector3.FORWARD
	return direction.normalized()


func _flat_direction(direction: Vector3) -> Vector3:
	var flat := Vector3(direction.x, 0.0, direction.z)
	if flat.length_squared() < 0.000001:
		return Vector3.FORWARD
	return flat.normalized()


# ---------------------------------------------------------------------------
# Mesh placement and primitives
# ---------------------------------------------------------------------------


func _place_flat(center_height: float, direction: Vector3) -> void:
	position = Vector3(0.0, center_height, 0.0)
	var local_forward := _to_parent_basis(direction)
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
	if radius <= 0.0:
		return null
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
	if radius <= 0.0 or half_arc <= 0.0:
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
	if size.x <= 0.0 or size.y <= 0.0 or size.z <= 0.0:
		return null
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
	if radius <= 0.0 or y_max <= y_min:
		return null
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


## The storm's ring plus faint side wall, both derived from the same cylinder.
func _cylinder_volume_mesh(radius: float, height_band: float) -> ArrayMesh:
	if radius <= 0.0 or height_band <= 0.0:
		return null
	var surface := SurfaceTool.new()
	surface.begin(Mesh.PRIMITIVE_TRIANGLES)
	var inner := maxf(radius - RING_WIDTH, 0.01)
	var ring_y := 0.06
	var segments := CIRCLE_SEGMENTS

	for j in range(segments):
		var a0 := TAU * float(j) / float(segments)
		var a1 := TAU * float(j + 1) / float(segments)
		var inner0 := Vector3(cos(a0) * inner, ring_y, sin(a0) * inner)
		var inner1 := Vector3(cos(a1) * inner, ring_y, sin(a1) * inner)
		var outer0 := Vector3(cos(a0) * radius, ring_y, sin(a0) * radius)
		var outer1 := Vector3(cos(a1) * radius, ring_y, sin(a1) * radius)
		_add_quad(surface, inner0, inner1, outer1, outer0, Vector3.UP)

		var bottom0 := Vector3(cos(a0) * radius, -height_band, sin(a0) * radius)
		var bottom1 := Vector3(cos(a1) * radius, -height_band, sin(a1) * radius)
		var top0 := Vector3(cos(a0) * radius, height_band, sin(a0) * radius)
		var top1 := Vector3(cos(a1) * radius, height_band, sin(a1) * radius)
		var normal := Vector3(cos((a0 + a1) * 0.5), 0.0, sin((a0 + a1) * 0.5))
		_add_quad(surface, bottom0, bottom1, top1, top0, normal)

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
