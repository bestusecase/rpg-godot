class_name ArrowProjectile
extends Node3D

## A straight-flying projectile shared by every bow attack and the summoner's
## orb. It moves in fixed physics-step ray segments so it cannot tunnel through
## enemies or geometry. The world owns the node, so an arrow keeps flying if the
## player dies or swaps weapons.
##
## `target_group` selects who can be hurt: player shots target `enemies`, while
## enemy arrows and orbs target `player`. World geometry always stops the path,
## so ranged enemies still need line of sight and cover works against them.

## Geometry of the placeholder mesh. Speed, lifetime, damage, and hit kind are
## runtime fields copied from the weapon, skill, or enemy content that fired
## the shot.
const SHAFT_LENGTH := 0.58

var direction := Vector3.FORWARD
var speed: float
var damage := 0.0
var stun_time := 0.0
var knockback_speed := 0.0
var hit_kind := "arrow"
var pierce := false
var attacker: Node
## Stable content ID of the weapon, skill, or archetype that fired this shot.
var content_id: StringName = &""
## Group whose members this projectile may damage. Player shots use "enemies";
## enemy shots and orbs use "player".
var target_group: StringName = &"enemies"
## Draws a slow, visible sphere instead of an arrow. Damage and collision stay
## identical to an arrow's swept-path query.
var orb := false
var lifetime: float
## Server-only ownership tag: the GameServer connection that fired this shot,
## so a disconnect can retire every still-flying projectile it owns. It is
## never serialized; -1 means an enemy shot or an untracked fixture.
var owner_connection_id := -1

var _life: float
var _hit_zone: HitZone


static func build_visual() -> Node3D:
	var root := Node3D.new()
	var material := StandardMaterial3D.new()
	material.albedo_color = Color(0.78, 0.70, 0.52)
	material.metallic = 0.15
	material.roughness = 0.6

	var shaft := MeshInstance3D.new()
	var shaft_mesh := BoxMesh.new()
	shaft_mesh.size = Vector3(0.025, 0.025, SHAFT_LENGTH)
	shaft.mesh = shaft_mesh
	shaft.material_override = material
	root.add_child(shaft)

	var head := MeshInstance3D.new()
	var head_mesh := BoxMesh.new()
	head_mesh.size = Vector3(0.065, 0.065, 0.14)
	head.mesh = head_mesh
	head.position = Vector3(0.0, 0.0, -SHAFT_LENGTH * 0.5 - 0.05)
	var head_mat := StandardMaterial3D.new()
	head_mat.albedo_color = Color(0.55, 0.58, 0.64)
	head_mat.metallic = 0.8
	head_mat.roughness = 0.25
	head.material_override = head_mat
	root.add_child(head)

	var fletch := MeshInstance3D.new()
	var fletch_mesh := BoxMesh.new()
	fletch_mesh.size = Vector3(0.10, 0.10, 0.12)
	fletch.mesh = fletch_mesh
	fletch.position = Vector3(0.0, 0.0, SHAFT_LENGTH * 0.5 - 0.04)
	var fletch_mat := StandardMaterial3D.new()
	fletch_mat.albedo_color = Color(0.72, 0.28, 0.22)
	fletch_mat.roughness = 0.8
	fletch.material_override = fletch_mat
	root.add_child(fletch)

	return root


## A violet emissive sphere for the summoner's orb. The orb is a projectile
## under the existing arrow actor kind, not a new network actor type.
static func build_orb_visual() -> Node3D:
	var root := Node3D.new()
	var orb_mesh := SphereMesh.new()
	orb_mesh.radius = 0.22
	orb_mesh.height = 0.44
	orb_mesh.radial_segments = 16
	orb_mesh.rings = 8
	var material := StandardMaterial3D.new()
	material.albedo_color = Color(0.62, 0.38, 0.95)
	material.emission_enabled = true
	material.emission = Color(0.55, 0.22, 1.0)
	material.emission_energy_multiplier = 2.2
	material.roughness = 0.25
	var mesh := MeshInstance3D.new()
	mesh.name = "Orb"
	mesh.mesh = orb_mesh
	mesh.material_override = material
	mesh.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	root.add_child(mesh)
	return root


func _ready() -> void:
	add_to_group("arrows")
	_life = lifetime
	add_child(build_orb_visual() if orb else build_visual())
	_hit_zone = HitZone.new()
	_hit_zone.name = "HitZone"
	_hit_zone.query_only = true
	add_child(_hit_zone)
	if direction.length_squared() > 0.0001:
		_orient(direction)


func _orient(dir: Vector3) -> void:
	if dir.length_squared() < 0.0001:
		return
	var up := Vector3.UP
	if absf(dir.normalized().dot(up)) > 0.99:
		up = Vector3.RIGHT
	look_at(global_position + dir, up)


func _physics_process(delta: float) -> void:
	_life -= delta
	if _life <= 0.0:
		queue_free()
		return

	var travel := direction.normalized()
	var from := global_position
	var to := from + travel * speed * delta
	var valid_attacker: Node = attacker if is_instance_valid(attacker) else null
	var report := _hit_zone.query_path(
		from, to, get_tree().get_nodes_in_group(String(target_group)), valid_attacker
	)

	# The path report is in travel order: a wall before a target ends the list,
	# while a pierce arrow receives every target hit before the wall.
	for entry in report:
		if entry.get("is_world_stop", false):
			global_position = entry.get("position", to)
			queue_free()
			return

		var collider = entry.get("collider")
		if collider == null or not collider.has_method("apply_hit"):
			continue
		var push := travel * knockback_speed
		collider.apply_hit(damage, stun_time, push, hit_kind, valid_attacker)
		_notify_hit()
		if not pierce:
			global_position = entry.get("position", to)
			queue_free()
			return

	global_position = to


func _notify_hit() -> void:
	if attacker != null and is_instance_valid(attacker) \
		and attacker.has_method("notify_projectile_hit"):
		attacker.notify_projectile_hit(hit_kind)
